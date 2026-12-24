import XCTest
@testable import uTerm

/// 发送节奏在各类瓶颈后面的表现，和不看那几个信号时（以前）对照。网络模型见 `RemoteLinkSimulation`。
final class RemoteLinkSimulationTests: XCTestCase {
    /// 只看往返和大量丢包：2026-12-23 之前的判法。
    private static let before: RemoteLinkEstimator.Config = {
        var config = RemoteLinkEstimator.Config()
        config.excessLoss = .infinity
        config.stretchLimit = .infinity
        config.unprovenHold = .max
        config.boundsDeliveryBySending = false
        return config
    }()

    private func link(_ mbps: Double, buffer: Double = 256_000, policerBurst: Double? = nil, delay: Double,
                      jitter: Double = 0, loss: Double = 0, then: (at: Double, mbps: Double)? = nil) -> RemoteSimulatedLink {
        RemoteSimulatedLink(name: "", capacity: [(0, mbps * 1e6)] + (then.map { [($0.at, $0.mbps * 1e6)] } ?? []),
                            bufferBytes: buffer, policerBurst: policerBurst, delay: delay, jitter: jitter, loss: loss)
    }

    /// 先静止 2 秒，再动 `seconds` 秒，只统计动的那段。
    private func motion(_ link: RemoteSimulatedLink, bytes: Int = 100_000, seconds: Double = 8, seed: UInt64 = 7)
        -> (before: RemoteSimulationResult, now: RemoteSimulationResult) {
        func run(_ config: RemoteLinkEstimator.Config) -> RemoteSimulationResult {
            var simulation = RemoteLinkSimulation(link: link, phases: [(2, .idle), (seconds, .motion(bytes: bytes))], seed: seed)
            return simulation.run(config: config, measureFrom: 1)
        }
        return (run(Self.before), run(.init()))
    }

    /// 路由器缓冲只有 30 KB：发多了直接丢，往返看不出来。
    func test_shallow_buffer_stops_overshooting() {
        let result = motion(link(30, buffer: 30_000, delay: 0.02))
        XCTAssertGreaterThan(result.before.wireLoss, 0.10, "对照：以前一直超发")
        XCTAssertLessThan(result.now.wireLoss, 0.03)
        XCTAssertLessThan(result.now.percentile(0.95), 0.15)
    }

    /// 跑着跑着被限到 3 Mbps（运营商对 UDP 限速的样子）：以前节奏停在几十 Mbps，画面成批丢。
    func test_policer_clamping_down_mid_stream_loses_few_frames() {
        let result = motion(link(100, policerBurst: 300_000, delay: 0.03, then: (4, 3)), seconds: 10)
        XCTAssertGreaterThan(result.before.lost, 100, "对照")
        XCTAssertLessThan(result.now.lost, result.before.lost / 2)
        XCTAssertLessThan(result.now.finalPace, 6)
    }

    /// 带宽一下子塌到二十分之一：不能拿塌之前的平均慢慢退（弱网矩阵「带宽骤降」一度从 1.0 s 卡到 1.6 s）。
    func test_bandwidth_collapse_is_not_answered_slower_than_before() {
        var before = 0.0, now = 0.0
        for seed: UInt64 in [7, 21, 99] {
            let result = motion(link(20, buffer: 625_000, delay: 0.03, jitter: 0.002, then: (6, 1)), bytes: 16_000,
                                seconds: 12, seed: seed)
            before += result.before.longestStall / 3
            now += result.now.longestStall / 3
        }
        XCTAssertLessThan(now, before * 1.1)
    }

    /// 往返 300 ± 150 ms：排队被抖动余量盖住，靠「到得比发得慢」认出来。
    func test_queue_hidden_under_jitter_is_noticed() {
        let result = motion(link(10, buffer: 2_000_000, delay: 0.075, jitter: 0.15), bytes: 60_000, seconds: 12)
        XCTAssertLessThan(result.now.percentile(0.5), result.before.percentile(0.5) * 0.8)
        XCTAssertLessThanOrEqual(result.now.lost, 5)
    }

    /// 链路自带的丢包不是自己发多了：5% 随机丢包、宽带、随机丢包 15%，拉文件都不能因此变慢。
    func test_ambient_loss_and_wide_links_keep_their_throughput() {
        for (name, link) in [("5%", link(100, buffer: 1_000_000, delay: 0.05, loss: 0.05)),
                             ("15%", link(40, buffer: 1_000_000, delay: 0.03, loss: 0.15)),
                             ("宽带", link(200, buffer: 1_000_000, delay: 0.01))] {
            func bulk(_ config: RemoteLinkEstimator.Config) -> Double {
                var simulation = RemoteLinkSimulation(link: link, phases: [(6, .bulk)], seed: 7)
                return simulation.run(config: config).bulkBytes
            }
            XCTAssertGreaterThan(bulk(.init()), bulk(Self.before) * 0.9, name)
        }
    }

    /// 2026-12-23 实测：拉完文件节奏停在 284 Mbps，之后屏幕静止几分钟都没降，画面一动就冲垮链路。
    func test_unproven_rate_decays_while_idle() {
        let burst = link(55, policerBurst: 8_000_000, delay: 0.028)
        func pace(_ config: RemoteLinkEstimator.Config) -> Double {
            var simulation = RemoteLinkSimulation(link: burst, phases: [(2, .bulk), (20, .idle)], seed: 7)
            return simulation.run(config: config).finalPace
        }
        XCTAssertGreaterThan(pace(Self.before), 80, "对照")
        XCTAssertLessThan(pace(.init()), 20, "没有依据的节奏该收回来，下次动起来再涨")
    }

    /// 报告在回程上卡住、一小段时间里连着到：送达速率不能算成好几倍。
    func test_reports_arriving_in_a_clump_do_not_inflate_the_delivery_rate() {
        func peak(bounded: Bool) -> Double {
            var config = RemoteLinkEstimator.Config()
            config.boundsDeliveryBySending = bounded
            var estimator = RemoteLinkEstimator(config: config, now: 0)
            var peak = 0.0, sequence: UInt64 = 0
            var reports: [(at: UInt64, sequence: UInt64)] = []
            for step in 1...40 {
                let now = UInt64(step) * 50_000_000
                for _ in 0..<50 { sequence += 1; estimator.recordSent(sequence: sequence, now: now) }
                // 第 1 秒里的报告都卡到 1 秒之后，每 12 ms 到一份。
                let arrival = step <= 20 ? 1_000_000_000 + UInt64(step) * 12_000_000 : now + 300_000_000
                reports.append((arrival, sequence))
            }
            for report in reports.sorted(by: { $0.at < $1.at }) {
                estimator.record(RemoteLinkReport(highestSequence: report.sequence, packets: report.sequence,
                                                  bytes: report.sequence * 1200, echoSequence: report.sequence,
                                                  echoHeldMicros: 0), now: report.at)
                peak = max(peak, estimator.state.deliveryRate)
            }
            return peak
        }
        let real = 50.0 * 1200 / 0.05
        XCTAssertGreaterThan(peak(bounded: false), real * 2, "对照：只看到达间隔")
        XCTAssertLessThan(peak(bounded: true), real * 1.2)
    }

    /// 超发那一刻量到的丢包不能在停发之后一直挂着：发得少时往回多看几秒，凑够包照样更新。
    func test_loss_is_still_measured_while_little_is_sent() {
        var estimator = RemoteLinkEstimator(now: 0)
        var sequence: UInt64 = 0, received: UInt64 = 0, now: UInt64 = 0
        func report(sending count: UInt64, losing lost: UInt64) {
            for _ in 0..<count { sequence += 1; estimator.recordSent(sequence: sequence, now: now) }
            received += count - lost
            now += 50_000_000
            estimator.record(RemoteLinkReport(highestSequence: sequence, packets: received, bytes: received * 1200,
                                              echoSequence: sequence, echoHeldMicros: 0), now: now)
        }
        for _ in 0..<20 { report(sending: 40, losing: 12) }
        XCTAssertGreaterThan(estimator.state.lossRate, 0.25)
        // 每秒 6 个包：一秒里凑不够 20 个。
        for step in 0..<140 { report(sending: step % 10 == 0 ? 3 : 0, losing: 0) }
        XCTAssertLessThan(estimator.state.lossRate, 0.05)
    }

    /// 2026-12-23 深夜实测（Mac Studio 有线 → 公网 UDP 打洞 → MacBook Pro Wi-Fi）：111 Mbps 令牌桶（桶深 1.83 MB、超额直丢不排队）
    /// + 接收端 Wi-Fi 每 524 ms 离信道停 60 ms。大画面超上限时以前线上丢近四成、掉到 37 fps，现在退回限速器以内；
    /// 拉完大文件静止几秒再动屏幕时，以前虚高节奏冲垮限速器（丢 ~8%），现在接近零丢包。
    func test_measured_hole_punched_links_avoid_policer_cliff_despite_periodic_wifi_stalls() {
        for (link, lossCap, minDelivered) in [(RemoteSimulatedLink.measuredNight, 0.10, 400),
                                              (RemoteSimulatedLink.measuredPeak, 0.16, 370)] {
            let heavy = motion(link, bytes: 300_000)
            XCTAssertGreaterThan(heavy.before.wireLoss, 0.30, "\(link.name) 对照：以前撞上限速器仍不降节奏")
            XCTAssertLessThan(heavy.now.wireLoss, lossCap, link.name)
            XCTAssertGreaterThan(heavy.now.delivered, minDelivered, link.name)
            XCTAssertGreaterThan(heavy.now.delivered, heavy.before.delivered + 50, link.name)
        }
        func afterBulk(_ config: RemoteLinkEstimator.Config) -> RemoteSimulationResult {
            var sim = RemoteLinkSimulation(link: .measuredNight,
                                           phases: [(2, .bulk), (10, .idle), (8, .motion(bytes: 100_000))], seed: 7)
            return sim.run(config: config, measureFrom: 2)
        }
        let beforeBulk = afterBulk(Self.before), nowBulk = afterBulk(.init())
        XCTAssertGreaterThan(beforeBulk.wireLoss, 0.07)
        XCTAssertLessThan(nowBulk.wireLoss, min(0.045, beforeBulk.wireLoss * 0.55))
    }

    func test_burst_shrinks_only_after_a_shallow_bottleneck_is_found() {
        XCTAssertEqual(RemoteLinkEstimator(now: 0).burstSeconds, RemoteDatagramPacer.defaultBurstSeconds)
        XCTAssertLessThan(RemoteDatagramPacer.burst(5_000_000, seconds: 0.002), RemoteDatagramPacer.burst(5_000_000) / 4)
    }
}
