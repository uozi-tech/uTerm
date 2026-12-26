import Foundation

/// 对端定期发回的接收报告（数据报 `.report`）。都是累计值，报告本身丢了也不影响下一份。
nonisolated struct RemoteLinkReport: Equatable, Sendable {
    /// 收到过的最大序号。
    var highestSequence: UInt64
    /// 累计收到的包数和字节数。
    var packets: UInt64
    var bytes: UInt64
    /// 用来量往返：最新收到的那个包的序号，以及它在对端等了多久才写进这份报告。
    var echoSequence: UInt64
    var echoHeldMicros: UInt32
    /// 累计收到带 IP 头 `ECN-CE`（拥塞经历）标记的数据报个数。为 0 时不编码（兼容 36 字节定长旧格式）；
    /// 老版本解码时忽略末尾多出的 8 字节，新版本解旧包时缺省为 0。
    var ecnCEPackets: UInt64 = 0

    static let encodedSize = 36

    func encoded() -> Data {
        var writer = RemoteByteWriter(capacity: ecnCEPackets > 0 ? Self.encodedSize + 8 : Self.encodedSize)
        writer.u64(highestSequence)
        writer.u64(packets)
        writer.u64(bytes)
        writer.u64(echoSequence)
        writer.u32(echoHeldMicros)
        if ecnCEPackets > 0 { writer.u64(ecnCEPackets) }
        return writer.data
    }

    init(highestSequence: UInt64, packets: UInt64, bytes: UInt64, echoSequence: UInt64, echoHeldMicros: UInt32,
         ecnCEPackets: UInt64 = 0) {
        self.highestSequence = highestSequence
        self.packets = packets
        self.bytes = bytes
        self.echoSequence = echoSequence
        self.echoHeldMicros = echoHeldMicros
        self.ecnCEPackets = ecnCEPackets
    }

    init(decoding payload: Data) throws {
        var reader = RemoteByteReader(payload)
        highestSequence = try reader.u64()
        packets = try reader.u64()
        bytes = try reader.u64()
        echoSequence = try reader.u64()
        echoHeldMicros = try reader.u32()
        ecnCEPackets = (try? reader.u64()) ?? 0
    }
}

/// 这条数据报链路现在的样子。
nonisolated struct RemoteLinkState: Equatable, Sendable {
    /// 平滑后的往返（纳秒）。还没测到时为 nil。
    var roundTripNanos: UInt64?
    /// 最近约 1 秒的丢包率，0–1。
    var lossRate: Double
    /// 对端实际收到的速率（字节 / 秒），最近 2 秒里的最大值。
    var deliveryRate: Double
    /// 发送节奏（字节 / 秒）。
    var pacingRate: Double
    /// 排队造成的额外往返（纳秒），已经扣掉抖动能解释的那部分（见 `RemoteLinkEstimator`）。
    var queueDelayNanos: UInt64
    /// 往返的抖动（纳秒）：相邻两次往返读数之差的平均幅度。
    var jitterNanos: UInt64 = 0
    /// 节奏撞到过链路的上限（排队或大量丢包）：此后节奏才代表链路有多宽。没撞到过时节奏只是还没涨上去
    ///（开流从 8 Mbps 起步，屏幕静止时也不涨），不能据此判断链路窄。
    var limited = false
    /// 最近约 1 秒内收到 `ECN-CE` 标记包占已达包的比例（0–1，L4S / ECN 路由器提前预警）。
    var ecnCERate: Double = 0
    /// 最近因为丢包退避过：瓶颈是限速器或浅缓冲（写日志用，好认出是哪类网络）。
    var shallow = false
}

/// 从接收报告估计链路：往返、丢包率、实际速率，并决定发送节奏。
///
/// **丢包不等于拥塞。** 手机网络和跨省链路上随机丢 1–5% 很常见，这时降速不会少丢一个包，只会白白损失带宽，
/// TCP 就栽在这里（往返 100 ms、丢 1% 时只剩约 1.4 Mbps）。所以这里只把这几件事当拥塞：
/// - 排队：最近 `queueWindow` 里最快的往返也比基线慢了 `queueThreshold`。瓶颈的缓冲在变满，再发只会更慢。
///   **抖动不算排队**：每个包各自晚到一点（Wi-Fi 争用、蜂窝调度）时，`queueWindow` 里只有两三份报告，最快的那份
///   也常比基线慢上百毫秒。以前照样当排队，±150 ms 抖动的 10 Mbps 链路上节奏一路退到下限（0.2 Mbps），首个
///   关键帧永远发不完（弱网矩阵「高延迟抖动」直连 0 fps，2026-11-09）。所以门槛加上 `jitterAllowance` 倍抖动。
///   抖动只从往返**变短**的那一步量：排队涨起来时往返一路变长，不会把门槛跟着抬高。
/// - 发多了直接丢：丢包明显超出链路自带的那部分（`Config.excessLoss`）。限速器和浅缓冲不排队，只有这个信号。
/// - 到得比发得慢：一秒里到达花的时间比发出长（`Config.stretchLimit`）。抖动大的链路上排队被抖动余量盖住时靠它。
/// - 大量丢包：`heavyLoss` 以上持续超过 `heavyLossHold`。多半撞上了限速器，排队信号看不出来。
///
/// - **自己几乎没在发时不算排队**：最近 1 秒发出的不到 `minRate`，队列不可能是自己排出来的（链路真窄到这个份上，
///   节奏也早在下限了）。空闲的连接上只有心跳，手机 Wi-Fi 省电让往返在几十到几百毫秒之间乱跳；以前照样当排队，
///   退到「送达速率 × 0.85」，而空闲时送达速率几乎为 0，节奏一路掉到下限。同一条连接上再开屏，首个关键帧要一秒多
///   才发完（2026-11-16 mini：空闲 11 分钟后开流「链路 0.93 Mbps」，51 KB 关键帧到手机 1.17 s；新连接上 40–100 ms）。
///
/// 其余丢包交给重传和纠错。节奏只在确实有东西排队等发时才往上涨：没东西发的时候量不出带宽。
/// 涨也分两段：头一次撞到排队前涨得快，好尽快找到上限；撞过之后只慢慢探，否则每隔几个往返就冲过头一次，
/// 瓶颈把多出来的包全丢掉，重传反而占掉带宽。发出去的也不能比实际送达的快太多，送不到的再发也没用。
nonisolated struct RemoteLinkEstimator {
    struct Config: Equatable {
        /// 250 kbps。以前 1 Mbps：带宽掉到 1 Mbps（3G 只有 750 kbps）时节奏退不到链路以下，媒体加纠错加重传一直
        /// 超载，瓶颈把控制消息一起丢掉。
        var minRate: Double = 31_250
        var maxRate: Double = 125_000_000
        var initialRate: Double = 1_000_000
        var growth: Double = 1.25
        /// 撞过一次排队之后每个往返涨多少。
        var probeGrowth: Double = 1.05
        /// 节奏最多比最近实际送达的速率高多少。
        var deliveryHeadroom: Double = 1.25
        var backoff: Double = 0.85
        var queueThreshold: UInt64 = 40_000_000
        var queueWindow: UInt64 = 150_000_000
        var minRoundTripWindow: UInt64 = 10_000_000_000
        var heavyLoss: Double = 0.20
        var heavyLossHold: UInt64 = 1_000_000_000
        var deliveryWindow: UInt64 = 2_000_000_000
        var lossWindow: UInt64 = 1_000_000_000
        /// 排队门槛额外加几倍抖动。±150 ms 抖动下最快往返超过「门槛 + 3 倍抖动」的概率约万分之三。
        var jitterAllowance: Double = 3
        /// 至少量到这么多次往返才判排队（每 50 ms 一份报告，约半秒）。
        var minTripSamples = 10
        /// 判定「自己把队列排满」所需的最低在发比例（占当前 `pacingRate`）：
        /// 局域网或公网 Wi-Fi/蜂窝在空闲/打字微流量（0.1–0.5 Mbps）下遇到信道争抢/省电 DTIM 导致的往返尖峰
        /// 不是发送节奏过快排出来的队；要求实际发送至少达到节奏的一定比例（或 `wasBacklogged`）才退避，避免把宽链路误杀到底。
        var activeSendFraction: Double = 0.20

        // MARK: 不同瓶颈各看各的信号
        //
        // 只看「往返变长」认不出两类瓶颈：限速器和浅缓冲超了直接丢、从不排队；抖动大的链路上排队被抖动余量盖住。
        // 2026-12-23 公网直连实测可达 50 多 Mbps，节奏停在 284 Mbps 下不来，画面一动就成批丢帧。
        // 取舍是在 `RemoteLinkSimulation` 的十几种网络上逐项对照出来的，整套换成 BBR 式模型在 3G 上几乎没画面。

        /// 丢包比链路自带的（最近 20 秒里最少的那一秒）多出这么多，才算自己发多了。`.infinity` = 不看。
        var excessLoss = 0.05
        /// 同一批包到得比发得慢这么多倍，就是队列在变长，跟单个包的抖动无关。`.infinity` = 不看。
        var stretchLimit = 1.15
        /// 慢到这么多倍是带宽塌了：一秒的平均里还算着塌之前的，要按最近这一小段退，不然退得太慢（20 → 1 Mbps 时
        /// 最长卡顿多 0.7 s）。再低会把抖动也当成塌了。
        var collapseStretch = 1.8
        /// 实际发送不到节奏的一半超过这么久，节奏就没有依据了：慢慢收回到最近实测过的速率附近。
        var unprovenHold: UInt64 = 3_000_000_000
        /// 送达速率按发送、到达两头里慢的那头算。报告在回程上攒成一堆到时，只看到达间隔会虚高好几倍。
        var boundsDeliveryBySending = true
        /// 平时一次最多连发多久的量；认出瓶颈缓冲浅之后收到 `shallowBurst`，免得一帧开头就把缓冲冲满。
        var burst = 0.012
        var shallowBurst = 0.002

        /// 局域网伴随 UDP 配置：Wi-Fi / 千兆有线起步给 200 Mbps（25 MB/s），地板 20 Mbps（2.5 MB/s），
        /// 忽略空闲微流量下的 Wi-Fi 省电抖动；真发满带宽遇到排队或 ECN-CE 时照常退避。
        static let lan = Config(minRate: 2_500_000, maxRate: 250_000_000, initialRate: 25_000_000,
                                queueThreshold: 60_000_000, activeSendFraction: 0.25)
    }

    private struct Sent {
        var sequence: UInt64
        var nanos: UInt64
    }

    private struct ReportPoint {
        var nanos: UInt64
        /// `highest` 到对端、再按当时回程传过来的时刻（扣掉了在对端等报告定时器的那段 `echoHeldMicros`）。
        var highestArrivedNanos: UInt64
        var highest: UInt64
        var packets: UInt64
        var bytes: UInt64
        var ecnCE: UInt64 = 0
        /// 这份报告里最大那个序号的包是什么时候发的；早被环形表覆盖了为 nil。
        var sentAt: UInt64?
    }

    private struct TimedLoss {
        var nanos: UInt64
        var loss: Double
    }

    private struct TimedValue {
        var nanos: UInt64
        var value: UInt64
    }

    private struct RateSample {
        var nanos: UInt64
        var rate: Double
    }

    let config: Config
    private var sent: [Sent]
    private var reports: [ReportPoint] = []
    private var trips: [TimedValue] = []
    private var minTrips: [TimedValue] = []
    private var rates: [RateSample] = []
    private var smoothedTrip: Double?
    private var lastTrip: UInt64?
    /// 量到过多少次往返。抖动要几份样本才估得准，在那之前不判排队（开头只有两三份，抖动还当 0）。
    private var tripSamples = 0
    /// 往返变短那一步的平均幅度（RFC 3550 的平滑系数 1/16）。对称的抖动里它是平均变化幅度的一半。
    private var tripDrop: Double = 0
    private var lastAdjustment: UInt64
    private var heavyLossSince: UInt64?
    private var backlogged = false
    /// 最近 1 秒每 100 ms 发出的字节（环形，`sentSlot` 是最新一格的绝对编号）。
    private var sentBuckets = [UInt64](repeating: 0, count: Self.sentBucketCount)
    private var sentSlot: UInt64 = 0
    private var foundCeiling = false
    /// 撞顶之后连续多少个往返周期在有积压发送且零排队：持续稳定说明链路带宽回升（如 Wi-Fi 隔墙拥塞消退或蜂窝切回好基站），
    /// 越过试探保守期后加速爬坡，避免被 `probeGrowth = 1.05` 拖十几秒回不去。
    private var cleanProbeSteps = 0
    private(set) var lossRate = 0.0
    private(set) var ecnCERate = 0.0
    /// 已经为之退避过的 `ECN-CE` 累计数：`ecnCERate` 是一秒窗口里的比例，一次标记会在窗口里留一整秒，
    /// 只有出现新的标记才再退一次，不然每份报告都按同一批标记再收一截。
    private var ecnCEHandled: UInt64 = 0
    private(set) var pacingRate: Double
    /// 最近约 1 秒的送达速率，发送、到达两头取慢的那头。
    private var steadyDelivery = 0.0
    /// 同一段里到达比发出多花了多少倍时间。
    private var stretch = 1.0
    /// 同一段的丢包率；包太少时为 nil。
    private var steadyLoss: Double?
    /// 最近 20 秒的丢包低点（单调，第一个最小）。
    private var lossFloor: [TimedLoss] = []
    /// 最近 10 秒的送达高点（单调，第一个最大）。
    private var provenRates: [RateSample] = []
    private var lastProven: UInt64
    private var strainedSince: UInt64?
    /// 上次因为丢包（而不是排队）退避的时刻：瓶颈缓冲浅。过了 `shallowMemory` 清掉，换了网络不一直背着。
    private var shallowSince: UInt64?

    private static let shallowMemory: UInt64 = 60_000_000_000
    /// 报告留多久：发得少时要往回看这么久才凑得够包量丢包。
    private static let reportMemory: UInt64 = 8_000_000_000
    private static let sentCapacity = 8192
    private static let sentBucketCount = 10
    private static let sentBucketNanos: UInt64 = 100_000_000
    /// 调用方不给包长时按一个满的数据报算（`RemoteP2PTransport.datagramBytes`）。
    static let assumedDatagramBytes = 1200

    init(config: Config = Config(), now: UInt64) {
        self.config = config
        pacingRate = config.initialRate
        lastAdjustment = now
        lastProven = now
        sent = Array(repeating: Sent(sequence: 0, nanos: 0), count: Self.sentCapacity)
    }

    var state: RemoteLinkState {
        RemoteLinkState(roundTripNanos: smoothedTrip.map { UInt64($0) }, lossRate: lossRate, deliveryRate: deliveryRate,
                        pacingRate: pacingRate, queueDelayNanos: queueDelay, jitterNanos: UInt64(jitter),
                        limited: foundCeiling, ecnCERate: ecnCERate, shallow: shallowSince != nil)
    }

    /// 一次最多连发多久的量（秒）。
    var burstSeconds: Double { shallowSince == nil ? config.burst : config.shallowBurst }

    private var deliveryRate: Double {
        rates.lazy.map(\.rate).max() ?? 0
    }

    private var minTrip: UInt64? {
        minTrips.lazy.map(\.value).min()
    }

    /// 最近 `minRoundTripWindow` 里量到的最短往返：路径本身的往返，不含排队。
    var minimumRoundTripNanos: UInt64? { minTrip }

    /// 相邻往返读数之差的平均幅度（纳秒）。
    private var jitter: Double { tripDrop * 2 }

    /// 最近最快的往返比基线慢了多少，扣掉抖动能解释的部分。
    private var queueDelay: UInt64 {
        guard tripSamples >= config.minTripSamples, let base = minTrip,
              let fastest = trips.lazy.map(\.value).min() else { return 0 }
        let allowance = UInt64(jitter * config.jitterAllowance)
        let floor = base &+ allowance
        return fastest > floor ? fastest - floor : 0
    }

    mutating func recordSent(sequence: UInt64, now: UInt64, bytes: Int = RemoteLinkEstimator.assumedDatagramBytes) {
        sent[Int(sequence % UInt64(Self.sentCapacity))] = Sent(sequence: sequence, nanos: now)
        advanceSentBuckets(to: now)
        sentBuckets[Int(sentSlot % UInt64(Self.sentBucketCount))] &+= UInt64(max(0, bytes))
    }

    /// 最近 1 秒发出的字节 / 秒。
    private mutating func recentSentRate(now: UInt64) -> Double {
        advanceSentBuckets(to: now)
        let window = Double(Self.sentBucketCount) * Double(Self.sentBucketNanos) / 1e9
        return Double(sentBuckets.reduce(0, &+)) / window
    }

    private mutating func advanceSentBuckets(to now: UInt64) {
        let slot = now / Self.sentBucketNanos
        guard slot > sentSlot else { return }
        let steps = min(UInt64(Self.sentBucketCount), slot - sentSlot)
        for step in 1...steps { sentBuckets[Int((sentSlot + step) % UInt64(Self.sentBucketCount))] = 0 }
        sentSlot = slot
    }

    /// 发送队列里有东西在等令牌：说明节奏卡住了发送。
    mutating func noteBacklog() {
        backlogged = true
    }

    /// 一份接收报告。返回节奏有没有变。
    @discardableResult
    mutating func record(_ report: RemoteLinkReport, now: UInt64) -> Bool {
        recordRoundTrip(report, now: now)
        recordDelivery(report, now: now)
        return adjust(now: now)
    }

    private mutating func recordRoundTrip(_ report: RemoteLinkReport, now: UInt64) {
        let slot = sent[Int(report.echoSequence % UInt64(Self.sentCapacity))]
        guard slot.sequence == report.echoSequence, slot.sequence != 0, now > slot.nanos else { return }
        let held = UInt64(report.echoHeldMicros) * 1000
        let elapsed = now - slot.nanos
        let trip = elapsed > held ? elapsed - held : 0
        guard trip > 0 else { return }
        smoothedTrip = smoothedTrip.map { $0 * 0.875 + Double(trip) * 0.125 } ?? Double(trip)
        if let lastTrip {
            let drop = lastTrip > trip ? Double(lastTrip - trip) : 0
            // 头几份按平均算，好尽快有个数；之后按 1/16 平滑。
            tripDrop += (drop - tripDrop) / Double(min(tripSamples, 16))
        }
        lastTrip = trip
        tripSamples += 1
        trips.removeAll { now &- $0.nanos > config.queueWindow }
        trips.append(TimedValue(nanos: now, value: trip))
        minTrips.removeAll { now &- $0.nanos > config.minRoundTripWindow }
        if let last = minTrips.last, last.value <= trip { return }
        // 单调栈：比新样本大的旧样本再也不会成为最小值。
        minTrips.removeAll { $0.value >= trip }
        minTrips.append(TimedValue(nanos: now, value: trip))
    }

    private mutating func recordDelivery(_ report: RemoteLinkReport, now: UInt64) {
        let slot = sent[Int(report.highestSequence % UInt64(Self.sentCapacity))]
        let held = report.echoSequence == report.highestSequence ? min(now, UInt64(report.echoHeldMicros) * 1000) : 0
        let point = ReportPoint(nanos: now, highestArrivedNanos: now &- held,
                                highest: report.highestSequence, packets: report.packets,
                                bytes: report.bytes, ecnCE: report.ecnCEPackets,
                                sentAt: slot.sequence == report.highestSequence && slot.sequence != 0 ? slot.nanos : nil)
        if point.highest > (reports.last?.highest ?? 0) {
            recordSteady(point, now: now)
        }
        defer {
            reports.append(point)
            reports.removeAll { now &- $0.nanos > Self.reportMemory }
        }
        guard let oldest = reports.first(where: { now &- $0.nanos <= config.lossWindow }) ?? reports.last else { return }
        let expected = point.highest > oldest.highest ? point.highest - oldest.highest : 0
        let received = point.packets > oldest.packets ? point.packets - oldest.packets : 0
        // 只有一小段就下结论，一个包就是几十个百分点。
        if expected >= 20 {
            lossRate = expected > received ? Double(expected - received) / Double(expected) : 0
        } else if expected == 0, now &- oldest.nanos >= config.lossWindow / 2 {
            lossRate = 0
        } else if let base = reports.last(where: { point.highest >= $0.highest + 20 }) {
            // 发得少：往回多看几秒凑够包。以前就此不更新，超发那一刻的「丢 25%」在屏幕静止时一直挂着，
            // 每秒当成大量丢包再退一档、目标码率压到底（2026-12-23）。
            let sent = point.highest - base.highest
            let arrived = point.packets > base.packets ? point.packets - base.packets : 0
            lossRate = sent > arrived ? Double(sent - arrived) / Double(sent) : 0
        } else if let first = reports.first, now &- first.nanos >= Self.reportMemory * 3 / 4 {
            lossRate = 0
        }
        if received >= 4, point.ecnCE >= oldest.ecnCE {
            let marked = point.ecnCE - oldest.ecnCE
            ecnCERate = min(1, Double(marked) / Double(received))
        } else if received == 0, now &- oldest.nanos >= config.lossWindow / 2 {
            ecnCERate = 0
        }
        // 速率按相隔至少 100 ms 的两份报告算，太近的话一次突发就是个大得离谱的数。
        guard let base = reports.last(where: { now &- $0.nanos >= 100_000_000 }), now > base.nanos,
              point.bytes >= base.bytes else { return }
        var elapsed = now - base.nanos
        if config.boundsDeliveryBySending, let to = point.sentAt, let from = base.sentAt, to > from {
            elapsed = max(elapsed, to - from)
        }
        let rate = Double(point.bytes - base.bytes) / (Double(elapsed) / 1e9)
        rates.removeAll { now &- $0.nanos > config.deliveryWindow }
        rates.append(RateSample(nanos: now, rate: rate))
    }

    private mutating func recordSteady(_ point: ReportPoint, now: UInt64) {
        guard let base = reports.first(where: { now &- $0.nanos <= 1_000_000_000 }),
              let to = point.sentAt, let from = base.sentAt, to > from,
              point.highestArrivedNanos > base.highestArrivedNanos,
              point.highestArrivedNanos &- base.highestArrivedNanos >= 400_000_000,
              point.bytes >= base.bytes else { return }
        let arriving = Double(point.highestArrivedNanos - base.highestArrivedNanos), sending = Double(to - from)
        steadyDelivery = Double(point.bytes - base.bytes) / (max(arriving, sending) / 1e9)
        stretch = arriving / sending
        if steadyDelivery >= pacingRate * 0.5 { lastProven = now }
        provenRates.removeAll { now &- $0.nanos > 10_000_000_000 || $0.rate <= steadyDelivery }
        provenRates.append(RateSample(nanos: now, rate: steadyDelivery))

        let expected = point.highest > base.highest ? point.highest - base.highest : 0
        let received = point.packets > base.packets ? point.packets - base.packets : 0
        guard expected >= 50 else {
            steadyLoss = nil
            return
        }
        let loss = expected > received ? Double(expected - received) / Double(expected) : 0
        steadyLoss = loss
        lossFloor.removeAll { now &- $0.nanos > 20_000_000_000 || $0.loss >= loss }
        lossFloor.append(TimedLoss(nanos: now, loss: loss))
    }

    /// 发多了的证据，以及该退到多少。随机丢包的链路上丢得再多也不算：那是链路自带的，退了不会少丢。
    private func strain() -> (rate: Double, shallow: Bool)? {
        guard steadyDelivery > 0, let steadyLoss else { return nil }
        let ambient = min(0.5, lossFloor.first?.loss ?? 0)
        // 正在往上涨时一秒的平均偏低，拿最近这一小段比一比，别退过头。
        let latest = rates.last?.rate ?? steadyDelivery
        let carried = (stretch > config.collapseStretch ? min(steadyDelivery, latest) : max(steadyDelivery, latest)) / (1 - ambient)
        if steadyLoss > ambient * 1.5 + config.excessLoss { return (carried * 0.95, true) }
        if stretch > config.stretchLimit { return (carried * 0.9, false) }
        return nil
    }

    private mutating func adjust(now: UInt64) -> Bool {
        let wasBacklogged = backlogged
        backlogged = false
        let spacing = max(50_000_000, UInt64(smoothedTrip ?? 0))
        guard now &- lastAdjustment >= spacing else {
            backlogged = wasBacklogged
            return false
        }
        if lossRate >= config.heavyLoss {
            heavyLossSince = heavyLossSince ?? now
        } else {
            heavyLossSince = nil
        }
        let old = pacingRate
        let sentRate = recentSentRate(now: now)
        let activelySending = sentRate >= config.minRate
            && (wasBacklogged || config.activeSendFraction <= 0 || sentRate >= pacingRate * config.activeSendFraction)
        if let since = shallowSince, now &- since >= Self.shallowMemory { shallowSince = nil }
        let filling = sentRate >= config.minRate && (wasBacklogged || sentRate >= pacingRate * 0.5)
        let strained = filling ? strain() : nil
        strainedSince = strained == nil ? nil : (strainedSince ?? now)
        if let strained, let since = strainedSince, now &- since >= min(300_000_000, spacing * 2),
           strained.rate < pacingRate {
            pacingRate = strained.rate
            foundCeiling = true
            cleanProbeSteps = 0
            if strained.shallow { shallowSince = now }
            // 这一轮的样本都是超发时量的，留着会接着误判。
            strainedSince = nil
            reports.removeAll()
            rates.removeAll()
            trips.removeAll()
        } else if queueDelay > config.queueThreshold, activelySending {
            // 瓶颈在排队：退到略低于实际送达的速率，把队列放空。
            // 未积压且尚无满载送达依据时，deliveryRate 只是刚连上或微运动时的稀疏流量，单个 Wi-Fi 往返尖峰单步最多折半，
            // 避免一把从 8 Mbps 砍到 0.25 Mbps 地板造成数秒 0.5 fps 卡顿；真窄链路处于积压态照旧一步退到位。
            let delivered = deliveryRate
            let target = delivered > 0 ? min(pacingRate, delivered * config.backoff) : pacingRate * config.backoff
            let stepFloor = (wasBacklogged || steadyDelivery >= pacingRate * 0.5) ? config.minRate : pacingRate * 0.5
            pacingRate = max(stepFloor, target)
            foundCeiling = true
            cleanProbeSteps = 0
            // 这一轮的样本都是排着队量的，留着会连续误判。
            trips.removeAll()
            rates.removeAll()
        } else if ecnCERate > 0, sentRate >= 31_250, let markedCE = reports.last?.ecnCE, markedCE > ecnCEHandled {
            // L4S / ECN 比例退避：路由器或 AP 提前打上 CE 标记时按标记比例小幅收节奏，不等队列积高 40 ms。
            ecnCEHandled = markedCE
            let factor = max(config.backoff, 1.0 - 0.5 * ecnCERate)
            let delivered = deliveryRate
            pacingRate = delivered > 0 ? min(pacingRate * factor, delivered * max(factor, config.backoff)) : pacingRate * factor
            foundCeiling = true
            cleanProbeSteps = 0
        } else if let since = heavyLossSince, now &- since >= config.heavyLossHold {
            pacingRate *= config.backoff
            heavyLossSince = now
            foundCeiling = true
            cleanProbeSteps = 0
        } else if wasBacklogged {
            if foundCeiling { cleanProbeSteps += 1 }
            let stepGrowth: Double
            if !foundCeiling {
                stepGrowth = config.growth
            } else if cleanProbeSteps > 8 {
                stepGrowth = max(config.probeGrowth, 1.12)
            } else {
                stepGrowth = config.probeGrowth
            }
            let grown = pacingRate * stepGrowth
            // 还没有送达样本（刚开始）时不设限，有了就不能甩开它太多。
            let delivered = deliveryRate
            let limit = delivered > 0 ? delivered * config.deliveryHeadroom : grown
            pacingRate = max(pacingRate, min(grown, limit))
        }
        if !wasBacklogged, now &- lastProven > config.unprovenHold {
            let lowRTTBase: Double = (shallowSince == nil && lossRate < 0.01 && (minTrip ?? .max) < 20_000_000)
                ? min(config.maxRate, max(config.initialRate, 2_000_000))
                : config.initialRate
            let floor = max(lowRTTBase, (provenRates.first?.rate ?? 0) * config.deliveryHeadroom)
            if pacingRate > floor { pacingRate = max(floor, pacingRate * 0.9) }
        }
        pacingRate = min(config.maxRate, max(config.minRate, pacingRate))
        lastAdjustment = now
        return pacingRate != old
    }
}

/// 视频的丢包策略：每一步该花多少换恢复能力。全是纯函数，测试直接穷举。
nonisolated enum RemoteLossPolicy {
    /// 多少个数据分片配一个纠错分片（XOR）。0 = 不纠错。
    ///
    /// 重传便宜（往返短）时不值得常驻开销，丢得多了再开；往返长时重传赶不上这一帧，宁可多花一点。
    static func fecGroupSize(lossRate: Double, roundTripNanos: UInt64?) -> Int {
        let roundTrip = roundTripNanos ?? 50_000_000
        if roundTrip < 20_000_000, lossRate < 0.05 { return 0 }
        switch lossRate {
        case ..<0.005: return 0
        case ..<0.02: return 16
        case ..<0.05: return 8
        case ..<0.10: return 5
        default: return 3
        }
    }

    /// 编码器该用目标码率的多少：纠错分片也要占带宽。
    static func mediaBudgetFactor(fecGroupSize: Int) -> Double {
        fecGroupSize > 0 ? Double(fecGroupSize) / Double(fecGroupSize + 1) : 1
    }

    /// 一帧在参考链里的位置，决定接收端最多等它多久（见 `frameDeadlineMillis`）。
    enum FrameKind: Sendable {
        /// 普通帧：过时了不如等下一帧。
        case normal
        /// LTR 刷新帧：手机手上有确认过的参考帧，在等它接上。
        case refresh
        /// 主流关键帧：手机手上没有能用的参考帧（刚开流、要了关键帧、解坏了、换了尺寸）。放弃它也只能再要一个
        /// 一样大的，所以只要分片还在一片片到就一直等。
        case keyframe
    }

    /// 一帧最多等这么久（大帧在窄链路上要这么久才发得完，见 `frameWaitCap`）。
    static let maxFrameWaitNanos: UInt64 = 5_000_000_000
    /// 关键帧最多等这么久。以前跟刷新帧一样 5 s：±150 ms 抖动、节奏被压在 0.2 Mbps 时 184 KB 的首个关键帧要
    /// 约 6 s，每次都在拼齐前被放弃，画面永远出不来（弱网矩阵「高延迟抖动」直连，2026-11-09）。分片停了照样按
    /// 「最后一片后两轮重传」放弃，这里只是不拦腰截断。
    static let keyframeMaxWaitNanos: UInt64 = 30_000_000_000
    /// 普通帧的等待上限：发得完的帧都在这之内。
    static let baseFrameWaitNanos: UInt64 = 1_500_000_000

    /// 接收端为一帧最多等多久：计划时长的 1.5 倍，夹在 `baseFrameWaitNanos` 与 `maxFrameWaitNanos` 之间。
    ///
    /// 以前一律 1.5 s：4K 的恢复帧（关键帧 / LTR 刷新帧）在 2–5 Mbps 上光发就要 1–3 s，永远拼不齐，放弃了再要、
    /// 又拼不齐，看的那端一直停在旧画面（2026-11-08 mini）。分片停了照样按「最后一片后两轮重传」放弃，这里只是
    /// 不再把还在一片片到的大帧拦腰截断。
    ///
    /// 时限超过 `maxFrameWaitNanos` 的只能是关键帧（见 `frameDeadlineMillis`），封顶换成 `keyframeMaxWaitNanos`。
    /// 包头不用另加标记，旧版接收端照旧封顶 5 s。
    static func frameWaitCap(deadlineMillis: Int) -> UInt64 {
        let planned = UInt64(max(0, deadlineMillis)) * 1_500_000
        let limit = UInt64(max(0, deadlineMillis)) * 1_000_000 > maxFrameWaitNanos ? keyframeMaxWaitNanos : maxFrameWaitNanos
        return min(limit, max(baseFrameWaitNanos, planned))
    }
    /// 编码码率最多占发送节奏的多少。留点余量给重传和终端，否则发送队列只涨不跌，延迟越排越长。
    static let linkShare = 0.9
    /// 声音在窄链路上的固定开销（比特 / 秒）：最低一档 Opus 加上每包的包头、冗余，约 60 kbps，跟链路宽窄无关。
    static let audioReserve = 64_000.0

    /// 视频（含纠错前）最多用多少比特 / 秒：节奏的 `linkShare`，再扣掉声音的固定开销。
    ///
    /// 宽链路上 64 kbps 不到 1%，没有区别；3G（0.7 Mbps）上声音占了快一成，`linkShare` 留的余量全被它吃掉，
    /// 重传挤不进去，普通帧排到时限边上成批放弃（2026-11-09）。
    static func videoShare(pacingRate: Double) -> Double {
        max(pacingRate * 8 * linkShare / 2, pacingRate * 8 * linkShare - audioReserve)
    }

    /// 接收端等一帧等多久（毫秒）：够它发完，再够两轮重传。等太久画面卡，太短动不动要恢复。
    ///
    /// 普通帧封顶 1.5 s：过时了不如等下一帧（一开始对所有帧都放宽到 5 s，1% 丢包下的声音+视频用例 3/7 次
    /// 收包只剩四成）。刷新帧封顶跟着 `maxFrameWaitNanos`：看的那端在等它，发得完要多久就等多久（以前一律
    /// 1.5 s，窄链路上的 4K 恢复帧永远拼不齐）。关键帧至少给到 `maxFrameWaitNanos` 再多一点（这样接收端认得出是
    /// 关键帧），封顶 `keyframeMaxWaitNanos`：节奏估计偏低或者链路比估计的慢时，按计划算的时长会偏短。
    static func frameDeadlineMillis(frameBytes: Int, roundTripNanos: UInt64?, pacingRate: Double,
                                    kind: FrameKind = .normal) -> Int {
        let roundTrip = Double(roundTripNanos ?? 100_000_000) / 1e6
        let planned = Int(Double(frameBytes) / max(1, pacingRate) * 1000 + roundTrip * 2 + 40)
        switch kind {
        case .normal: return min(Int(baseFrameWaitNanos / 1_000_000), planned)
        case .refresh: return min(Int(maxFrameWaitNanos / 1_000_000), planned)
        case .keyframe:
            return min(Int(keyframeMaxWaitNanos / 1_000_000), max(Int(maxFrameWaitNanos / 1_000_000) + 1, planned))
        }
    }

    /// 视频连续判丢多少帧算拥塞（一秒内）。零星丢一帧是突发丢包，恢复一下就好。
    static let lostFramesForCongestion = 3

    /// 有链路节奏时，在途（编好、还没确认）最多攒多少字节：链路 `inflightLinkSeconds` 发得完的量，往返更长时按
    /// 往返加 80 ms。普通帧连往返在内只等 1.5 s，排在前面的不能超过这个量的一大半。
    ///
    /// 码控自己的在途上限按目标码率和「采集 → 解码完」基线算，直连上目标码率有每像素 1 bit/s 的下限（1856×1206
    /// 就是 2.2 Mbps），基线一排队又被拉长到好几秒，再加 768 KB 的保底：3G（0.75 Mbps）上能攒下十来秒的帧，
    /// 排在后面的普通帧个个过了 1.5 s 时限，丢了要恢复、恢复帧又排进去（弱网矩阵 3G 直连 0 fps，2026-11-09）。
    /// 宽链路上这个量远大于码控的上限，不起作用；一帧总能发（在途空着时不看上限）。
    static let inflightLinkSeconds = 0.6

    static func inflightByteCap(pacingRate: Double, roundTripNanos: UInt64?) -> Int {
        let window = max(inflightLinkSeconds, Double(roundTripNanos ?? 0) / 1e9 + 0.08)
        return max(1, Int(pacingRate * window))
    }
}
