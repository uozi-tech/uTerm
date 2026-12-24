import Foundation

/// 窄链路上主流按几分之一的尺寸编码。宽链路一直是 `full`。
///
/// 3G（约 0.75 Mbps）上满屏在变时，1856×1206 每帧哪怕 QP 用到最差也有 37–190 KB，发一帧要 0.4–2.2 s，大帧超过
/// 普通帧 1.5 s 的时限被成批放弃，最长卡顿 6.8 s（弱网矩阵 3G 直连，2026-11-09）。像素少一半多，同样的比特
/// 每像素分到的多一倍多，帧变小、发得完。画面静止后旁路精修仍按全尺寸出，看得清。
nonisolated enum RemoteStreamScale: Int, Comparable, CaseIterable, Sendable {
    case half = 0
    case twoThirds = 1
    case full = 2

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// 宽高各乘的比例。
    var factor: Double {
        switch self {
        case .half: 0.5
        case .twoThirds: 2.0 / 3.0
        case .full: 1
        }
    }

    /// 由编码宽度认出是哪一档（换档途中完成的帧来自旧编码器）。
    init(encodedWidth: Int, of fullWidth: Int) {
        let ratio = Double(encodedWidth) / Double(max(1, fullWidth))
        self = Self.allCases.min { abs($0.factor - ratio) < abs($1.factor - ratio) } ?? .full
    }

    /// 全尺寸 `width`×`height` 按这一档缩后的编码尺寸：宽高同比例缩、取偶数（4:2:0 的色度要成对）。
    func size(width: Int, height: Int) -> (width: Int, height: Int) {
        guard self != .full else { return (width, height) }
        func scaled(_ value: Int) -> Int { max(2, Int((Double(value) * factor / 2).rounded()) * 2) }
        return (scaled(width), scaled(height))
    }
}

/// 该用哪一档。纯函数，测试直接穷举。
nonisolated enum RemoteStreamScalePolicy {
    /// 按这个帧率算每帧的预算。桌面内容动起来大多在 30 fps 上下；按满帧率 60 算会在中等链路上过早降档。
    static let referenceFrameRate = 30.0
    /// 全尺寸下每像素每帧至少分到这么多比特才用全尺寸。1856×1206 时约 2.7 Mbps 的视频份额；
    /// 4608×2592（5K 虚拟屏）约 14 Mbps。
    static let fullFloor = 0.04
    /// 低于它再降到一半。1856×1206 时约 1 Mbps 的视频份额。
    static let twoThirdsFloor = 0.015
    /// 往上升要高出门槛这么多倍：在门槛附近晃时不来回换（每换一次就重建编码器、发一个关键帧）。
    static let upgradeMargin = 1.5
    /// 缩完短边不小于这么多像素：太小的画面缩了也省不了多少，字反倒糊得认不出。
    static let minimumShortSide = 360

    /// 全尺寸下每像素每帧分到的比特数。
    static func bitsPerPixelFrame(videoShare: Double, width: Int, height: Int) -> Double {
        videoShare / (Double(max(1, width * height)) * referenceFrameRate)
    }

    /// 眼下该用哪一档（不含升档的等待，见 `RemoteStreamScaleSelector`）。
    ///
    /// - Parameter limited: 链路估计撞到过上限（排队或大量丢包，见 `RemoteLinkState.limited`）。没撞到过时节奏只是
    ///   还没涨上去（开流时从 8 Mbps 起步、屏幕静止时也不涨），不代表链路窄，一律全尺寸。
    /// - Parameter current: 现在用的档。比它高的档要多给 `upgradeMargin` 的余量才算够格。
    static func wanted(videoShare: Double, limited: Bool, width: Int, height: Int,
                       current: RemoteStreamScale) -> RemoteStreamScale {
        guard limited else { return .full }
        let bits = bitsPerPixelFrame(videoShare: videoShare, width: width, height: height)
        func floor(_ value: Double, for scale: RemoteStreamScale) -> Double {
            scale > current ? value * upgradeMargin : value
        }
        let wanted: RemoteStreamScale
        if bits >= floor(fullFloor, for: .full) {
            wanted = .full
        } else if bits >= floor(twoThirdsFloor, for: .twoThirds) {
            wanted = .twoThirds
        } else {
            wanted = .half
        }
        // 缩得太小就停在还够大的那一档。
        return RemoteStreamScale.allCases.filter { $0 >= wanted }.first {
            let size = $0.size(width: width, height: height)
            return min(size.width, size.height) >= minimumShortSide
        } ?? .full
    }
}

nonisolated extension RemoteStreamScalePolicy {
    /// 看最近多久的采集与送出帧数。
    static let starvationWindowNanos: UInt64 = 2_500_000_000
    /// 至少看了这么久才下结论：骤降那一刻之前发得好好的那段不能把它冲淡，也顺带等过骤降时的积压。
    static let starvationMinimumNanos: UInt64 = 2_000_000_000
    /// 画面在动：采集至少这么多帧 / 秒。
    static let starvedMinCaptureRate = 8.0
    /// 送出去的不到采集的这么多，算挨饿。3G 上局部滚动全尺寸就能送出五成多，降了反倒少（交付 57% → 46–53%）；
    /// 满屏在变时全尺寸只送出 4–7%。
    static let starvedSendShare = 0.35

    /// 主流在挨饿：画面在动，送出去的帧却不到采集的三成多（在途满了被替掉、编码器丢帧、等恢复）。
    static func starved(captured: Int, sent: Int, seconds: Double,
                        minimumNanos: UInt64 = starvationMinimumNanos) -> Bool {
        guard seconds * 1e9 >= Double(minimumNanos) else { return false }
        guard Double(captured) / seconds >= starvedMinCaptureRate else { return false }
        return Double(sent) < Double(captured) * starvedSendShare
    }

    /// 降档还要主流真在挨饿。链路窄、画面却只变一小块（局部滚动、打字）时帧照样发得出去，降了只是白白多发
    /// 几个关键帧：带宽骤降（20 → 1 Mbps）时局部滚动本来 30 fps，降档后在拥挤的链路上补关键帧，最长卡顿
    /// 0.3 → 1.7 s（弱网矩阵 A/B，2026-11-09）。升档不看这个。
    static func gated(_ wanted: RemoteStreamScale, current: RemoteStreamScale, starved: Bool) -> RemoteStreamScale {
        wanted < current && !starved ? current : wanted
    }
}

/// 档位的升降：降档立刻（链路变窄时先保住帧率），升档要连续 `upgradeHoldNanos` 都够格、一次只升一档（换一次
/// 尺寸就要重建编码器、发一个关键帧，不能在两档之间来回切）。与声音档位同一个节奏。
nonisolated struct RemoteStreamScaleSelector: Equatable, Sendable {
    static let upgradeHoldNanos: UInt64 = 5_000_000_000

    private(set) var current: RemoteStreamScale = .full
    private var upgradeSince: UInt64?

    init(current: RemoteStreamScale = .full) {
        self.current = current
    }

    /// 喂一次眼下该用的档。返回 true = 档位变了（调用方按 `current` 重建编码器）。
    mutating func update(_ wanted: RemoteStreamScale, now: UInt64) -> Bool {
        if wanted < current {
            current = wanted
            upgradeSince = nil
            return true
        }
        guard wanted > current else {
            upgradeSince = nil
            return false
        }
        guard let since = upgradeSince else {
            upgradeSince = now
            return false
        }
        guard now &- since >= Self.upgradeHoldNanos,
              let next = RemoteStreamScale(rawValue: current.rawValue + 1) else { return false }
        current = next
        // 升了一档还想再升：重新计时。
        upgradeSince = next < wanted ? now : nil
        return true
    }
}

/// 硬件编码器跟不跟得上：跟不上时画面在动就按小一档的尺寸编，停下来由旁路精修补回全尺寸。
///
/// 低延迟码控的编码器是串行的，多排几帧只会多等（2026-12-17 实测，画面在动）：4608×2592 在 M3 Ultra 上一帧
/// 28 ms、M5 Pro 上 22 ms，内网带宽再宽也只有 34 / 40 fps；缩到 2/3 是 13 / 10 ms，跑满 60 fps。
///
/// 公网也会先卡在编码器上：2026-12-23 直连 5120×2880，M3 Ultra 一帧 40 ms、后来 74 ms，链路有 50 多 Mbps 却只剩
/// 13 fps。那次变的多是小块（0.2–0.9%），所以小块变化也要看，只是要求低得多：为一个小动画糊掉整屏不值得。
nonisolated struct RemoteEncoderThroughput: Equatable, Sendable {
    /// 按 60 fps 要求。开到 120 Hz 的流不为了凑 120 去牺牲清晰度。
    static let targetFrameRate = 60
    /// 公网上按这个要求：带宽、延迟都不如内网，25 fps 以上宁可留着清晰度。
    static let internetTargetFrameRate = 30
    /// 只有小块在变时的要求。
    static let smallMotionFrameRate = 20
    /// 一帧的编码时间超过帧间隔这么多倍才算跟不上。
    static let sustainMargin = 1.15
    /// 变化面积到这么多才算画面在动。
    static let minimumChange = 0.02
    /// 到这么多算小块在变；再小的（光标、时钟）不管。
    static let smallChange = 0.002
    static let motionWindowNanos: UInt64 = 400_000_000
    static let motionMinimumFrames = 10
    private static let sampleLimit = 15
    private static let minimumSamples = 5

    /// 折算成全尺寸的单帧编码时间（纳秒）。小块变化的帧在有的机器上编得快得多，分开记，互不带偏。
    private var samples: [Double] = []
    private var smallSamples: [Double] = []
    private var lastFinish: UInt64 = 0
    private var captures: [(nanos: UInt64, large: Bool)] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.samples == rhs.samples && lhs.smallSamples == rhs.smallSamples && lhs.lastFinish == rhs.lastFinish
            && lhs.captures.elementsEqual(rhs.captures, by: ==)
    }

    /// 主流编完一帧。排队等前一帧的时间不算在内；关键帧比普通 P 帧慢几倍，不计入常态吞吐。
    mutating func record(submitted: UInt64, finished: UInt64, change: Double?, scale: RemoteStreamScale,
                         keyframe: Bool = false) {
        let start = max(submitted, lastFinish)
        lastFinish = max(finished, lastFinish)
        guard !keyframe else { return }
        let change = change ?? 1
        guard change >= Self.smallChange, finished > start else { return }
        let nanos = Double(finished - start) / (scale.factor * scale.factor)
        if change >= Self.minimumChange {
            samples = (samples + [nanos]).suffix(Self.sampleLimit)
        } else {
            smallSamples = (smallSamples + [nanos]).suffix(Self.sampleLimit)
        }
    }

    mutating func resetForRebuild() {
        lastFinish = 0
    }

    mutating func noteCapture(now: UInt64, change: Double?) {
        let change = change ?? 1
        if change >= Self.smallChange { captures.append((now, change >= Self.minimumChange)) }
        captures.removeAll { now &- $0.nanos > Self.motionWindowNanos }
    }

    /// 折算成全尺寸后一帧要编多久；样本不够时 nil。
    var fullSizeNanos: Double? { Self.median(samples) }

    private static func median(_ samples: [Double]) -> Double? {
        samples.count >= minimumSamples ? samples.sorted()[samples.count / 2] : nil
    }

    /// 眼下该用哪一档。没在动、还不知道编得多快时用全尺寸。
    func wanted(frameRateLimit: Int, target: Int = targetFrameRate) -> RemoteStreamScale {
        guard captures.count >= Self.motionMinimumFrames else { return .full }
        let moving = captures.count(where: \.large) >= Self.motionMinimumFrames
        guard let fullSizeNanos = Self.median(moving ? samples : smallSamples) else { return .full }
        let frameRate = min(moving ? target : Self.smallMotionFrameRate, frameRateLimit)
        let budget = 1e9 / Double(max(1, frameRate)) * Self.sustainMargin
        return RemoteStreamScale.allCases.reversed().first { scale in
            fullSizeNanos * scale.factor * scale.factor <= budget
        } ?? .half
    }
}
