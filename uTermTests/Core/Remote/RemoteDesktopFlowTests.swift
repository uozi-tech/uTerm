import CoreGraphics
import AppKit
import XCTest
@testable import uTerm

/// 远程桌面的纯函数：背压与丢帧、码率控制、尺寸与坐标换算、视口、触控板指针、键码映射。
final class RemoteDesktopFlowTests: XCTestCase {
    private let ms: UInt64 = 1_000_000
    private let s: UInt64 = 1_000_000_000

    // MARK: - 背压

    func test_pacer_holds_frames_beyond_two_in_flight_and_keeps_only_the_latest() {
        var pacer = RemoteDesktopPacer<Int>()
        let first = pacer.offer(1, now: 0)
        XCTAssertEqual(first.submit?.0, 1)
        XCTAssertEqual(first.submit?.1, 1)
        XCTAssertEqual(pacer.offer(2, now: 16 * ms).submit?.1, 2)
        // 在途已满两帧：第 3 帧先留着，不编。
        let third = pacer.offer(3, now: 32 * ms)
        XCTAssertNil(third.submit)
        XCTAssertFalse(third.congestionDrop, "第一次留帧不算丢")
        XCTAssertEqual(pacer.pending, 3)
        // 第 4 帧到了链路还没追上：替掉第 3 帧（编码前丢，算拥塞）。
        let fourth = pacer.offer(4, now: 48 * ms)
        XCTAssertNil(fourth.submit)
        XCTAssertTrue(fourth.congestionDrop)
        XCTAssertEqual(pacer.congestionDrops, 1)
        XCTAssertEqual(pacer.pending, 4)
        // 确认回来 = 链路追上：立刻编最新的那帧，而不是等下一次采集（静止画面不会再有下一次）。
        pacer.encoded(1, bytes: 30_000)
        XCTAssertTrue(pacer.acknowledge(1))
        let resumed = pacer.next(now: 50 * ms)
        XCTAssertEqual(resumed?.1, 4)
        XCTAssertEqual(resumed?.0, 3, "序号连续，丢掉的帧不占序号")
        XCTAssertNil(pacer.pending)
        XCTAssertNil(pacer.next(now: 51 * ms), "没有留着的帧就不编")
    }

    func test_pacer_byte_budget_and_bookkeeping() {
        var pacer = RemoteDesktopPacer<String>()
        let (sequence, _) = pacer.offer("big", now: 0).submit!
        pacer.encoded(sequence, bytes: 800 * 1024)
        XCTAssertEqual(pacer.inflightBytes, 800 * 1024)
        // 只有 1 帧在途，但字节超过 768 KB：也要等。
        XCTAssertNil(pacer.offer("next", now: 1).submit)
        XCTAssertFalse(pacer.acknowledge(999), "不认识的序号忽略")
        XCTAssertFalse(pacer.acknowledge(sequence + 5))
        XCTAssertTrue(pacer.acknowledge(sequence))
        XCTAssertFalse(pacer.acknowledge(sequence), "重复确认不再扣")
        XCTAssertEqual(pacer.inflightBytes, 0)
        let (second, frame) = pacer.next(now: 2)!
        XCTAssertEqual(frame, "next")
        // 编码失败：释放名额。
        pacer.abandon(second)
        XCTAssertTrue(pacer.inflight.isEmpty)
        XCTAssertTrue(pacer.hasCapacity)
    }

    func test_pacer_frame_interval_holds_without_counting_congestion() {
        var pacer = RemoteDesktopPacer<Int>()
        pacer.minimumIntervalNanos = 33 * ms
        XCTAssertNotNil(pacer.offer(1, now: 0).submit)
        let early = pacer.offer(2, now: 10 * ms)
        XCTAssertNil(early.submit)
        XCTAssertEqual(pacer.waitNanos(now: 10 * ms), 23 * ms)
        let replaced = pacer.offer(3, now: 20 * ms)
        XCTAssertFalse(replaced.congestionDrop, "帧间隔替掉的帧不算拥塞")
        XCTAssertEqual(pacer.pacingDrops, 1)
        XCTAssertNil(pacer.next(now: 30 * ms))
        XCTAssertEqual(pacer.next(now: 33 * ms)?.1, 3)
        XCTAssertEqual(pacer.waitNanos(now: 40 * ms), 0, "没有留着的帧不用等")
    }

    func test_pacer_direct_submit_respects_capacity() {
        var pacer = RemoteDesktopPacer<Int>()
        XCTAssertNotNil(pacer.submitDirect(1, now: 0))
        XCTAssertNotNil(pacer.submitDirect(1, now: 1))
        XCTAssertNil(pacer.submitDirect(1, now: 2), "精修 / 补关键帧也受在途上限约束")
    }

    func test_pacer_holds_frames_pre_encode_while_transport_queue_is_backlogged() {
        var pacer = RemoteDesktopPacer<Int>()
        pacer.maxInflightFrames = 8
        let first = pacer.offer(10, now: 0)
        XCTAssertEqual(first.submit?.1, 10)
        pacer.encoded(1, bytes: 40_000)

        // 发送端本地令牌桶/链路闸门仍在排空第 1 帧：即使网络在途窗口（8 帧）未满，也不提前把陈旧画面送进编码器。
        pacer.transportBacklogged = true
        XCTAssertNil(pacer.offer(20, now: 16 * ms).submit)
        let replaced = pacer.offer(30, now: 32 * ms)
        XCTAssertNil(replaced.submit)
        XCTAssertTrue(replaced.congestionDrop, "本地队列未排空期间新帧直接在编码前替掉旧帧")
        XCTAssertEqual(pacer.pending, 30)

        // 网卡即将发空上一帧、唤醒 pump：立刻把最新采集的第 30 帧编出去，零陈旧帧排队。
        pacer.transportBacklogged = false
        let drained = pacer.next(now: 34 * ms)
        XCTAssertEqual(drained?.0, 2)
        XCTAssertEqual(drained?.1, 30)
    }

    // MARK: - 码率

    func test_rate_controller_backs_off_on_congestion_with_spacing_then_halves_frame_rate_at_floor() {
        let config = RemoteRateController.Config(minBitrate: 1_000_000, maxBitrate: 20_000_000)
        var rate = RemoteRateController(config: config, initialBitrate: 10_000_000, now: 0)
        XCTAssertTrue(rate.congestion(now: 1_000 * ms))
        XCTAssertEqual(rate.bitrate, 7_000_000)
        XCTAssertFalse(rate.congestion(now: 1_200 * ms), "500 ms 内的连续拥塞只降一次")
        XCTAssertEqual(rate.bitrate, 7_000_000)
        XCTAssertTrue(rate.congestion(now: 1_500 * ms))
        XCTAssertEqual(rate.bitrate, 4_900_000)
        var now = 1_500 * ms
        while rate.bitrate > config.minBitrate {
            now += 600 * ms
            rate.congestion(now: now)
        }
        XCTAssertEqual(rate.bitrate, config.minBitrate)
        XCTAssertEqual(rate.frameRate, 60)
        now += 600 * ms
        XCTAssertTrue(rate.congestion(now: now))
        XCTAssertEqual(rate.frameRate, 30, "码率到底还拥塞：帧率减半")
        now += 600 * ms
        XCTAssertFalse(rate.congestion(now: now), "已经到底，没得再降")
    }

    func test_rate_controller_recovers_frame_rate_first_then_bitrate_after_stable_period() {
        let config = RemoteRateController.Config(minBitrate: 1_000_000, maxBitrate: 3_000_000)
        var rate = RemoteRateController(config: config, initialBitrate: 1_000_000, now: 0)
        rate.congestion(now: 0)
        XCTAssertEqual(rate.frameRate, 30)
        XCTAssertFalse(rate.tick(now: 900 * ms), "不到 1 s 不升")
        XCTAssertTrue(rate.tick(now: 1_000 * ms))
        XCTAssertEqual(rate.frameRate, 60)
        XCTAssertEqual(rate.bitrate, 1_000_000)
        XCTAssertFalse(rate.tick(now: 1_300 * ms), "两次上调也要隔开")
        XCTAssertTrue(rate.tick(now: 1_500 * ms))
        XCTAssertEqual(rate.bitrate, 1_250_000)
        var now = 2_000 * ms
        for _ in 0..<20 {
            now += 1_000 * ms
            rate.tick(now: now)
        }
        XCTAssertEqual(rate.bitrate, config.maxBitrate, "不超过上限")
    }

    func test_rate_ceiling_has_an_absolute_cap_for_huge_screens() {
        XCTAssertEqual(RemoteRateController.config(width: 1856, height: 1206).maxBitrate, 1856 * 1206 * 24, "常见尺寸照旧")
        XCTAssertEqual(RemoteRateController.config(width: 5120, height: 2880).maxBitrate,
                       RemoteRateController.absoluteMaxBitrate, "5K 虚拟屏按像素是 353.9 Mbps")
    }

    func test_link_pacing_caps_the_target_without_counting_as_congestion() {
        let config = RemoteRateController.Config(minBitrate: 2_000_000, maxBitrate: 300_000_000)
        var rate = RemoteRateController(config: config, initialBitrate: 6_000_000, now: 0)
        rate.capToLink(videoShare: 40_000_000)
        var now: UInt64 = 0
        for _ in 0..<40 {
            now += 1_000 * ms
            rate.tick(now: now)
        }
        XCTAssertEqual(rate.bitrate, 50_000_000, "最多涨到视频份额的 1.25 倍，不是 300 Mbps")
        XCTAssertTrue(rate.capToLink(videoShare: 8_000_000), "链路变窄：目标跟着往下拉")
        XCTAssertEqual(rate.bitrate, 10_000_000)
        XCTAssertEqual(rate.frameRate, 60, "跟着链路走不是拥塞，不减帧率")
        XCTAssertTrue(rate.capToLink(videoShare: 400_000))
        XCTAssertEqual(rate.bitrate, config.minBitrate, "不低于下限")
        XCTAssertFalse(rate.capToLink(videoShare: 80_000_000), "链路变宽不直接抬目标，由 tick 慢慢涨")
        XCTAssertEqual(rate.bitrate, config.minBitrate)
        now += 1_000 * ms
        XCTAssertTrue(rate.tick(now: now))
        XCTAssertEqual(rate.bitrate, 2_500_000)
    }

    func test_rate_floor_scales_with_pixels_between_2_and_8_mbps() {
        XCTAssertEqual(RemoteRateController.config(width: 64, height: 64).minBitrate, 2_000_000)
        XCTAssertEqual(RemoteRateController.config(width: 1920, height: 1080).minBitrate, 1920 * 1080)
        XCTAssertEqual(RemoteRateController.config(width: 2600, height: 1462).minBitrate, 2600 * 1462)
        XCTAssertEqual(RemoteRateController.config(width: 3840, height: 2160).minBitrate, 8_000_000,
                       "3840×2160 以前压到 1.2 Mbps、QP 顶在 51")
    }

    func test_rate_floor_stays_low_without_link_pacing() {
        XCTAssertEqual(RemoteRateController.config(width: 3840, height: 2160, path: .direct, paced: true).minBitrate,
                       8_000_000)
        XCTAssertEqual(RemoteRateController.config(width: 3840, height: 2160, path: .relay, paced: false).minBitrate,
                       RemoteRateController.unpacedMinimumBitrate, "中继转发没有链路节奏兜底：下限不抬")
        XCTAssertEqual(RemoteRateController.config(width: 3840, height: 2160, path: .localNetwork).minBitrate, 8_000_000)
        let relay = RemoteRateController(width: 3840, height: 2160, path: .relay, now: 0)
        XCTAssertEqual(relay.bitrate, RemoteRateController.internetInitialBitrate)
        let direct = RemoteRateController(width: 3840, height: 2160, path: .direct, paced: true, now: 0)
        XCTAssertEqual(direct.bitrate, 8_000_000, "起步不低于下限")
    }

    /// 按真机日志（3840×2160 公网直连）喂：链路层说网络没排队时，帧往返一直 1 s 多也不降码率，照常往上试。
    /// 同样的读数、没有链路层估计时仍按老规则当拥塞（看前 3 秒：再久基线会跟着抬上来）。
    func test_frame_latency_spikes_do_not_lower_bitrate_when_link_has_no_queue() {
        var paced = RemoteRateController(width: 3840, height: 2160, path: .direct, paced: true, now: 0)
        var unknown = RemoteRateController(config: paced.config, initialBitrate: 20_000_000, now: 0)
        let start = paced.bitrate
        var now: UInt64 = 0
        for latency: UInt64 in [45, 50, 47] {
            now += 100 * ms
            paced.observe(latencyNanos: latency * ms, now: now, linkQueueing: false)
            unknown.observe(latencyNanos: latency * ms, now: now)
        }
        var lowered = false
        for step in 0..<30 {
            now += 100 * ms
            let latency: UInt64 = step.isMultiple(of: 3) ? 1_100 : 1_250
            paced.observe(latencyNanos: latency * ms, now: now, linkQueueing: false)
            lowered = paced.bitrate < start || lowered
            unknown.observe(latencyNanos: latency * ms, now: now)
        }
        XCTAssertFalse(lowered)
        XCTAssertGreaterThan(paced.bitrate, start, "网络没排队：码率照常往上试")
        XCTAssertEqual(paced.frameRate, 60)
        XCTAssertLessThan(unknown.bitrate, 20_000_000, "没有链路层估计时仍按帧耗时降")
    }

    func test_frame_latency_still_lowers_bitrate_when_link_is_queueing() {
        var rate = RemoteRateController(config: RemoteRateController.config(width: 3840, height: 2160, path: .direct, paced: true),
                                        initialBitrate: 20_000_000, now: 0)
        rate.observe(latencyNanos: 45 * ms, now: 100 * ms, linkQueueing: false)
        var now = 100 * ms
        var lowered = false
        for _ in 0..<5 {
            now += 100 * ms
            lowered = rate.observe(latencyNanos: 400 * ms, now: now, linkQueueing: true) || lowered
        }
        XCTAssertTrue(lowered, "链路层也量到排队：照旧降")
        XCTAssertLessThan(rate.bitrate, 20_000_000)
        XCTAssertGreaterThanOrEqual(rate.bitrate, rate.config.minBitrate)
    }

    func test_rate_controller_treats_sustained_high_latency_as_congestion() {
        var rate = RemoteRateController(config: .init(minBitrate: 1_000_000, maxBitrate: 20_000_000),
                                        initialBitrate: 10_000_000, now: 0)
        XCTAssertFalse(rate.observe(latencyNanos: 20 * ms, now: 100 * ms))
        XCTAssertFalse(rate.observe(latencyNanos: 75 * ms, now: 450 * ms), "比基线多 55 ms，还在阈值内")
        XCTAssertFalse(rate.observe(latencyNanos: 100 * ms, now: 800 * ms))
        XCTAssertFalse(rate.observe(latencyNanos: 100 * ms, now: 816 * ms))
        XCTAssertTrue(rate.observe(latencyNanos: 100 * ms, now: 832 * ms), "窗口里 3 帧、最快的也排队超过 60 ms 才算拥塞")
        XCTAssertEqual(rate.bitrate, 7_000_000)
        // 拥塞之后要重新稳定满 1 s 才升。
        XCTAssertFalse(rate.observe(latencyNanos: 10 * ms, now: 1_800 * ms))
        XCTAssertTrue(rate.observe(latencyNanos: 10 * ms, now: 1_840 * ms))
    }

    func test_rate_controller_ignores_isolated_slow_acks() {
        // Wi-Fi 偶尔一帧慢：不是带宽不够，不该砍码率。
        var rate = RemoteRateController(config: .init(minBitrate: 1_000_000, maxBitrate: 20_000_000),
                                        initialBitrate: 10_000_000, now: 0)
        var now: UInt64 = 0
        for _ in 0..<10 {
            now += 16 * ms
            XCTAssertFalse(rate.observe(latencyNanos: 200 * ms, now: now))
            now += 16 * ms
            XCTAssertFalse(rate.observe(latencyNanos: 200 * ms, now: now))
            now += 16 * ms
            rate.observe(latencyNanos: 10 * ms, now: now)
        }
        XCTAssertEqual(rate.bitrate, 10_000_000, "慢帧被快帧打断就不累计")
    }

    /// 往返本来就慢（Wi-Fi、手机解码慢）但很稳：不是拥塞，码率照样涨到上限。
    /// 以前按绝对耗时判，这种链路上一直「拥塞」，码率压到底再也上不来。
    func test_rate_controller_climbs_on_a_slow_but_steady_link() {
        let config = RemoteRateController.Config(minBitrate: 1_000_000, maxBitrate: 30_000_000)
        var rate = RemoteRateController(config: config, initialBitrate: 1_000_000, now: 0)
        var now: UInt64 = 0
        while now < 30_000 * ms {
            now += 16 * ms
            rate.observe(latencyNanos: 150 * ms + (now / ms % 7) * ms, now: now)
        }
        XCTAssertEqual(rate.bitrate, config.maxBitrate)
        XCTAssertEqual(rate.frameRate, 60)
    }

    /// 真机 Wi-Fi 的抖动（iPhone 经 Wi-Fi、几乎空载时读到的：基线 30 ms、p50 约 50、p95 约 110 ms）
    /// 不是排队：码率要能涨到上限。旧判法「连续 3 帧超阈值」在这上面一直报拥塞，码率钉在 1 Mbps。
    func test_rate_controller_shrugs_off_wifi_jitter() {
        let config = RemoteRateController.Config(minBitrate: 1_000_000, maxBitrate: 30_000_000)
        var rate = RemoteRateController(config: config, initialBitrate: 1_000_000, now: 0)
        let jitter: [UInt64] = [32, 45, 50, 110, 118, 125, 48, 60, 38, 130, 52, 41, 95, 55, 35, 70, 47, 120, 105, 112]
        var now: UInt64 = 0
        var index = 0
        while now < 20_000 * ms {
            now += 25 * ms
            rate.observe(latencyNanos: jitter[index % jitter.count] * ms, now: now)
            index += 1
        }
        XCTAssertEqual(rate.bitrate, config.maxBitrate)
        XCTAssertEqual(rate.frameRate, 60)
    }

    /// 真排队：每一帧都比基线慢一大截，最快的那帧也一样，要降。
    func test_rate_controller_still_backs_off_when_every_frame_queues() {
        let config = RemoteRateController.Config(minBitrate: 1_000_000, maxBitrate: 30_000_000)
        var rate = RemoteRateController(config: config, initialBitrate: 30_000_000, now: 0)
        var now: UInt64 = 0
        for _ in 0..<20 {
            now += 16 * ms
            rate.observe(latencyNanos: 30 * ms, now: now)
        }
        for step in 0..<60 {
            now += 16 * ms
            rate.observe(latencyNanos: (110 + UInt64(step % 5) * 10) * ms, now: now)
        }
        XCTAssertLessThan(rate.bitrate, config.maxBitrate / 2)
    }

    /// 窄链路大帧把实发帧率压到 2 fps（每 500 ms 才回一个确认、300 ms 窗里只有 1 个样本）时，连续 3 帧严重排队仍必须触发退避，不能死锁在高码率。
    func test_rate_controller_backs_off_even_when_choked_below_three_acks_per_300ms() {
        var rate = RemoteRateController(width: 2838, height: 1844, path: .relay, paced: false, now: 0)
        let start = rate.bitrate
        XCTAssertFalse(rate.observe(latencyNanos: 130 * ms, now: 100 * ms))
        XCTAssertFalse(rate.observe(latencyNanos: 680 * ms, now: 600 * ms))
        XCTAssertFalse(rate.observe(latencyNanos: 950 * ms, now: 1_100 * ms))
        XCTAssertTrue(rate.observe(latencyNanos: 1_250 * ms, now: 1_600 * ms),
                      "连续 3 帧耗时 >680ms 即使间隔 500ms 也必须触发拥塞下调")
        XCTAssertLessThan(rate.bitrate, Int(Double(start) * 0.65), "严重排队（>4×阈值）应执行加速退避")

        var cap = RemoteQualityCap(now: 0)
        for step in 1...10 {
            _ = cap.record(encodedBytes: 1_500, keyframe: false, averageQP: 26, change: 0.03,
                           targetBitrate: 10_000_000, frameRate: 60, now: UInt64(step) * RemoteQualityCap.window)
        }
        XCTAssertLessThan(cap.maxQP, 32)
        XCTAssertTrue(cap.releaseForMotion(now: 6_000 * ms))
        XCTAssertEqual(cap.maxQP, RemoteQualityCap.unrestricted, "切入动画首帧前应立即放回 51 不限态")
    }

    /// 4G 弱网中继回归：开流首个 350 KB 关键帧耗时 1.3 s 把 `baselineLatency` 污染到 1.3 s 时，
    /// 结合 `RemoteLinkFlow` 给出的 `baselineHintNanos`（空载 RTT + 45 ms）与实测送达码率，后续 700 ms 排队帧必须立刻退避到链路容量附近。
    func test_rate_controller_uses_baseline_hint_and_delivered_bitrate_to_break_narrow_relay_deadlock() {
        var rate = RemoteRateController(width: 1856, height: 1206, path: .relay, paced: false, now: 0)
        XCTAssertEqual(rate.bitrate, 6_000_000)
        let hint = 180 * ms
        let delivered = 1_400_000
        // 首帧 1.3 s（模拟大关键帧），随后连续 3 帧 750 ms 严重排队。
        XCTAssertFalse(rate.observe(latencyNanos: 1_300 * ms, now: 1_300 * ms, linkQueueing: true,
                                    baselineHintNanos: hint, deliveredBitrate: delivered))
        XCTAssertFalse(rate.observe(latencyNanos: 750 * ms, now: 1_800 * ms, linkQueueing: true,
                                    baselineHintNanos: hint, deliveredBitrate: delivered))
        XCTAssertTrue(rate.observe(latencyNanos: 760 * ms, now: 2_300 * ms, linkQueueing: true,
                                   baselineHintNanos: hint, deliveredBitrate: delivered),
                      "即使首帧 1.3 s 污染了自测基线，借助传输层最小往返提示仍应立刻识别 570 ms 排队并一步退向实测送达速率")
        XCTAssertLessThanOrEqual(rate.bitrate, 2_000_000, "应直接逼近 1.4 Mbps × 1.15 ≈ 1.6 Mbps")
    }

    /// 退避到底之后链路好了：先回 60 帧，再一路涨回上限，越过上次出事的码率也不停。
    func test_rate_controller_recovers_fully_after_backing_off_to_the_floor() {
        let config = RemoteRateController.Config(minBitrate: 1_000_000, maxBitrate: 30_000_000)
        var rate = RemoteRateController(config: config, initialBitrate: 30_000_000, now: 0)
        var now: UInt64 = 0
        // 先确认基线 20 ms，再让排队延迟一直很高：一路降到底、帧率减半。
        rate.observe(latencyNanos: 20 * ms, now: now)
        while rate.frameRate > 30 {
            now += 16 * ms
            rate.observe(latencyNanos: 300 * ms, now: now)
        }
        XCTAssertEqual(rate.bitrate, config.minBitrate)

        var recovered: UInt64?
        let start = now
        while now < start + 30_000 * ms {
            now += 16 * ms
            rate.observe(latencyNanos: 22 * ms, now: now)
            if recovered == nil, rate.bitrate == config.maxBitrate { recovered = now - start }
        }
        XCTAssertEqual(rate.frameRate, 60)
        let elapsed = try? XCTUnwrap(recovered, "要涨回上限，不能停在退避到的那一档")
        XCTAssertLessThan(elapsed ?? .max, 25_000 * ms, "1 → 30 Mbps 不能拖太久")
    }

    /// 接近上次出事的码率时改小步试探；越过去以后照样往上走。
    func test_rate_controller_probes_gently_near_the_bitrate_that_congested() {
        let config = RemoteRateController.Config(minBitrate: 1_000_000, maxBitrate: 40_000_000)
        var rate = RemoteRateController(config: config, initialBitrate: 20_000_000, now: 0)
        rate.congestion(now: 0)
        XCTAssertEqual(rate.bitrate, 14_000_000)
        rate.tick(now: 1_000 * ms)
        XCTAssertEqual(rate.bitrate, 17_500_000, "离 20 Mbps 还远：快涨")
        rate.tick(now: 1_500 * ms)
        XCTAssertEqual(rate.bitrate, 18_900_000, "到了 20 Mbps 的 85% 以上：小步")
        var now = 1_500 * ms
        for _ in 0..<40 {
            now += 500 * ms
            rate.tick(now: now)
        }
        XCTAssertEqual(rate.bitrate, config.maxBitrate)
    }

    /// 链路整体变慢（比如换到远一点的 Wi-Fi）：基线跟着抬，一个窗口后不再把新常态当拥塞。
    func test_rate_controller_baseline_follows_a_link_that_got_slower() {
        let config = RemoteRateController.Config(minBitrate: 1_000_000, maxBitrate: 30_000_000)
        var rate = RemoteRateController(config: config, initialBitrate: 30_000_000, now: 0)
        var now: UInt64 = 0
        for _ in 0..<100 {
            now += 16 * ms
            rate.observe(latencyNanos: 20 * ms, now: now)
        }
        for _ in 0..<1_500 {
            now += 16 * ms
            rate.observe(latencyNanos: 120 * ms, now: now)
        }
        XCTAssertEqual(rate.baselineLatency, 120 * ms)
        XCTAssertEqual(rate.bitrate, config.maxBitrate, "新常态下又涨回上限")
    }

    func test_inflight_frame_limit_follows_the_round_trip() {
        var rate = RemoteRateController(config: .init(minBitrate: 1_000_000, maxBitrate: 20_000_000),
                                        initialBitrate: 10_000_000, now: 0)
        XCTAssertEqual(rate.inflightFrameLimit, 2, "还没有确认：保守")
        rate.observe(latencyNanos: 2 * ms, now: 10 * ms)
        XCTAssertEqual(rate.inflightFrameLimit, 6, "2 ms + 80 ms 抖动余量：60 帧要送 5 帧，再留 1 帧")
        var slow = RemoteRateController(config: .init(minBitrate: 1_000_000, maxBitrate: 20_000_000),
                                        initialBitrate: 10_000_000, now: 0)
        slow.observe(latencyNanos: 30 * ms, now: 10 * ms)
        XCTAssertEqual(slow.inflightFrameLimit, 8, "真机 Wi-Fi 的基线 30 ms：按 110 ms 算要送 7 帧，再留 1 帧")
        slow.observe(latencyNanos: 200 * ms, now: 20 * ms)
        XCTAssertEqual(slow.inflightFrameLimit, 8, "基线取最小值")
        var crawl = RemoteRateController(config: .init(minBitrate: 1_000_000, maxBitrate: 20_000_000),
                                         initialBitrate: 10_000_000, now: 0)
        crawl.observe(latencyNanos: 300 * ms, now: 10 * ms)
        XCTAssertEqual(crawl.inflightFrameLimit, 8, "封顶 8 帧")
    }

    func test_inflight_byte_limit_covers_the_bitrate_over_a_round_trip() {
        var rate = RemoteRateController(config: .init(minBitrate: 1_000_000, maxBitrate: 100_000_000),
                                        initialBitrate: 90_000_000, now: 0)
        XCTAssertEqual(rate.inflightByteLimit, 768 * 1024, "还没有确认：默认")
        rate.observe(latencyNanos: 30 * ms, now: 10 * ms)
        XCTAssertEqual(rate.inflightByteLimit, 90_000_000 / 8 * 110 / 1000, "90 Mbps × 110 ms")
        var slow = RemoteRateController(config: .init(minBitrate: 1_000_000, maxBitrate: 100_000_000),
                                        initialBitrate: 1_000_000, now: 0)
        slow.observe(latencyNanos: 30 * ms, now: 10 * ms)
        XCTAssertEqual(slow.inflightByteLimit, 768 * 1024, "码率低时不低于默认值，关键帧要放得下")
    }

    func test_pacer_frame_window_is_adjustable() {
        var pacer = RemoteDesktopPacer<Int>()
        pacer.maxInflightFrames = 3
        XCTAssertNotNil(pacer.offer(1, now: 0).submit)
        XCTAssertNotNil(pacer.offer(2, now: 16 * ms).submit)
        XCTAssertNotNil(pacer.offer(3, now: 32 * ms).submit)
        XCTAssertNil(pacer.offer(4, now: 48 * ms).submit)
    }

    func test_pacer_interactive_echo_bypasses_soft_byte_cap_and_pacing_interval() {
        var pacer = RemoteDesktopPacer<Int>()
        pacer.maxInflightFrames = 6
        pacer.maxInflightBytes = 28 * 1024
        pacer.minimumIntervalNanos = 33 * ms

        // 第 1 帧编码出 32 KB：超过 28 KB 软上限但低于 2x（56 KB），且底层传输未阻塞。
        let first = pacer.offer(1, now: 0).submit
        XCTAssertNotNil(first)
        pacer.encoded(first!.0, bytes: 32 * 1024)

        // 普通帧受 28 KB 软上限和 33 ms 帧间隔约束，必须等 ACK。
        XCTAssertNil(pacer.offer(2, now: 10 * ms).submit)

        // 打字微变回显帧在底层未阻塞时绕过软上限与帧间隔，立刻送编。
        let echo = pacer.offer(3, now: 12 * ms, interactiveEcho: true).submit
        XCTAssertNotNil(echo)
        XCTAssertEqual(echo?.1, 3)
        pacer.encoded(echo!.0, bytes: 4 * 1024)

        // 第 3 帧（总在途 36 KB < 56 KB，在途数 2 < 3）仍允许放行。
        let echo2 = pacer.offer(4, now: 20 * ms, interactiveEcho: true).submit
        XCTAssertNotNil(echo2)
        pacer.encoded(echo2!.0, bytes: 4 * 1024)

        // 达到 3 帧硬上限后，回显帧也必须受背压约束，避免把中继排队拖爆。
        XCTAssertNil(pacer.offer(5, now: 25 * ms, interactiveEcho: true).submit)

        // 释放 2 帧后，如果底层传输已背压（transportBacklogged）或总字节 >= 2x 软上限，回显帧也不得绕过。
        pacer.acknowledge(echo!.0)
        pacer.acknowledge(echo2!.0)
        pacer.transportBacklogged = true
        XCTAssertNil(pacer.offer(6, now: 40 * ms, interactiveEcho: true).submit)

        pacer.transportBacklogged = false
        let big = pacer.offer(7, now: 45 * ms, interactiveEcho: true).submit
        XCTAssertNotNil(big)
        pacer.encoded(big!.0, bytes: 24 * 1024) // 32 + 24 = 56 KB == 2x 软上限
        XCTAssertNil(pacer.offer(8, now: 50 * ms, interactiveEcho: true).submit)
    }

    func test_initial_bitrate_scales_down_only_on_high_rtt_unpaced_internet_relay() {
        XCTAssertEqual(RemoteRateController.initialBitrate(width: 1920, height: 1080, path: .relay, paced: false, initialRTTNanos: 45 * ms),
                       6_000_000, "5G/低 RTT 中继保持 6 Mbps 起步")
        XCTAssertEqual(RemoteRateController.initialBitrate(width: 1920, height: 1080, path: .relay, paced: false, initialRTTNanos: 120 * ms),
                       3_000_000, "4G 中高 RTT 中继降为 3 Mbps 压低首帧关键帧体积")
        XCTAssertEqual(RemoteRateController.initialBitrate(width: 1920, height: 1080, path: .relay, paced: false, initialRTTNanos: 180 * ms),
                       2_500_000, "超高 RTT 弱中继降为 2.5 Mbps 起步")
        XCTAssertEqual(RemoteRateController.initialBitrate(width: 1920, height: 1080, path: .direct, paced: true, initialRTTNanos: 150 * ms),
                       6_000_000, "直连 UDP 有链路节奏器，保持 6 Mbps")
    }

    func test_rate_controller_growth_ceiling_prevents_idle_overshoot_without_cutting_existing_rate() {
        let config = RemoteRateController.config(width: 1920, height: 1080, path: .relay, paced: false, fullFrameRate: 30)
        var rate = RemoteRateController(config: config, initialBitrate: 2_800_000, now: 0)

        // 2.8 Mbps × 1.25 = 3.5 Mbps，受 growthCeiling = 3.0 Mbps 封顶时应精确落在 3.0 Mbps，不越界膨胀。
        XCTAssertTrue(rate.tick(now: 2 * s, canGrowBitrate: true, growthCeiling: 3_000_000))
        XCTAssertEqual(rate.bitrate, 3_000_000)
        XCTAssertFalse(rate.tick(now: 3 * s, canGrowBitrate: true, growthCeiling: 3_000_000))

        // 已有码率高于更低天花板时，只停涨、不削减（避免对已验证高带宽的链路误降画质）。
        XCTAssertFalse(rate.tick(now: 4 * s, canGrowBitrate: true, growthCeiling: 2_000_000))
        XCTAssertEqual(rate.bitrate, 3_000_000)
    }

    func test_unpaced_relay_ceiling_slowly_decays_on_high_rtt_and_probes_under_active_load() {
        var ceiling = RemoteUnpacedRelayCeiling()

        // 1. 按 RTT 分档的基础空载天花板
        XCTAssertEqual(RemoteUnpacedRelayCeiling.baseIdleCeiling(rttNanos: nil), 6_000_000)
        XCTAssertEqual(RemoteUnpacedRelayCeiling.baseIdleCeiling(rttNanos: 45 * ms), 6_000_000)
        XCTAssertEqual(RemoteUnpacedRelayCeiling.baseIdleCeiling(rttNanos: 104 * ms), 3_000_000)
        XCTAssertEqual(RemoteUnpacedRelayCeiling.baseIdleCeiling(rttNanos: 160 * ms), 2_500_000)

        // 2. 4G 高 RTT（104 ms）发生真实拥塞压到 1.5 Mbps：记下 1.8 Mbps 保护水位，保持 6 s 后在 24 s 内慢衰减回 3.0 Mbps。
        ceiling.recordCongestion(bitrate: 1_500_000, now: 10 * s)
        XCTAssertEqual(ceiling.idleCeiling(now: 13 * s, rttNanos: 104 * ms), 1_800_000, "停顿 3 秒仍锁在拥塞天花板")
        XCTAssertEqual(ceiling.idleCeiling(now: 16 * s, rttNanos: 104 * ms), 1_800_000, "保持期 6 秒末仍不跳升")
        XCTAssertEqual(ceiling.idleCeiling(now: 28 * s, rttNanos: 104 * ms), 2_400_000, "衰减过半（18 s）平滑回升到中间值")
        XCTAssertEqual(ceiling.idleCeiling(now: 40 * s, rttNanos: 104 * ms), 3_000_000, "30 s 后最多回到 4G 基础天花板 3.0 Mbps")
        XCTAssertNil(ceiling.congestedCeiling, "完全衰减后清除旧拥塞记录")

        // 3. 持续运动且实发吃满（>= 65%）且稳定过 4 s 后放开主动上探；空载微帧始终受天花板约束。
        ceiling.recordCongestion(bitrate: 1_500_000, now: 50 * s)
        XCTAssertEqual(ceiling.growthCeiling(currentBitrate: 1_800_000, recentSentBitrate: 1_400_000,
                                             hasRecentMotion: true, rttNanos: 104 * ms, now: 53 * s),
                       1_800_000, "拥塞后 3 s 保护期内即便满载也不急着越界")
        XCTAssertNil(ceiling.growthCeiling(currentBitrate: 1_800_000, recentSentBitrate: 1_400_000,
                                           hasRecentMotion: true, rttNanos: 104 * ms, now: 54 * s),
                     "连续 4 s 无拥塞且真实满载运动时放开上探，适应链路好转")
        XCTAssertEqual(ceiling.growthCeiling(currentBitrate: 1_800_000, recentSentBitrate: 600_000,
                                             hasRecentMotion: false, rttNanos: 104 * ms, now: 55 * s),
                       1_800_000, "停下来阅读/微帧空载时绝不盲目涨回 6 Mbps")

        // 4. 低 RTT（40 ms）Wi-Fi/5G 中继拥塞后 3 s 保持 + 12 s 衰减回 6 Mbps。
        var wifiCeiling = RemoteUnpacedRelayCeiling()
        wifiCeiling.recordCongestion(bitrate: 2_000_000, now: 10 * s)
        XCTAssertEqual(wifiCeiling.idleCeiling(now: 13 * s, rttNanos: 40 * ms), 2_300_000)
        XCTAssertEqual(wifiCeiling.idleCeiling(now: 19 * s, rttNanos: 40 * ms), 4_150_000)
        XCTAssertEqual(wifiCeiling.idleCeiling(now: 25 * s, rttNanos: 40 * ms), 6_000_000)
    }

    func test_unpaced_relay_effective_frame_rate_limit_and_calm_scale_recovery() {
        // 常规弱网保持 30 fps 小帧高帧率；仅当 VT 真触发连续码控丢帧回退期时临时降到 15 fps 把单帧预算翻倍还清漏桶赤字。
        XCTAssertEqual(RemoteUnpacedRelayCeiling.effectiveFrameRateLimit(bitrate: 1_000_000, baseLimit: 30, dropBackoffActive: false), 30)
        XCTAssertEqual(RemoteUnpacedRelayCeiling.effectiveFrameRateLimit(bitrate: 3_000_000, baseLimit: 60, dropBackoffActive: false), 30)
        XCTAssertEqual(RemoteUnpacedRelayCeiling.effectiveFrameRateLimit(bitrate: 8_000_000, baseLimit: 60, dropBackoffActive: false), 60)
        XCTAssertEqual(RemoteUnpacedRelayCeiling.effectiveFrameRateLimit(bitrate: 1_000_000, baseLimit: 30, dropBackoffActive: true), 15)

        // 4G 静止恢复：拥塞后不足 8 s 不允许升档；满 8 s 且码率回升到 >= 2.4 Mbps（3.0 Mbps 的 80%）后放行升档恢复清晰度。
        var ceiling = RemoteUnpacedRelayCeiling()
        ceiling.recordCongestion(bitrate: 1_500_000, now: 10 * s)
        XCTAssertFalse(ceiling.isCalmForScaleRecovery(now: 17 * s, currentBitrate: 3_000_000, rttNanos: 104 * ms))
        XCTAssertFalse(ceiling.isCalmForScaleRecovery(now: 20 * s, currentBitrate: 2_000_000, rttNanos: 104 * ms))
        XCTAssertTrue(ceiling.isCalmForScaleRecovery(now: 20 * s, currentBitrate: 2_400_000, rttNanos: 104 * ms))
        XCTAssertTrue(ceiling.isCalmForScaleRecovery(now: 20 * s, currentBitrate: 2_000_000, rttNanos: 170 * ms),
                      "超高 RTT 2.5 Mbps 天花板下达到 2.0 Mbps（80%）即允许静止恢复清晰度")
    }

    // MARK: - QP 上限

    /// 喂半秒钟的帧（60 fps）：每帧 `bytes`，前 `drops` 帧被码控丢掉。
    private func feedWindow(_ cap: inout RemoteQualityCap, from start: UInt64, frames: Int = 30, bytes: Int,
                            drops: Int = 0, target: Int = 90_000_000) -> UInt64 {
        var now = start
        for index in 0..<frames {
            now = start + UInt64(index + 1) * 500 * ms / UInt64(frames)
            cap.record(encodedBytes: index < drops ? nil : bytes, targetBitrate: target, frameRate: 60, now: now)
        }
        return now
    }

    func test_quality_cap_starts_unrestricted_and_tightens_while_the_budget_is_unused() {
        var cap = RemoteQualityCap(now: 0)
        XCTAssertEqual(cap.maxQP, RemoteQualityCap.unrestricted, "起步不限：不先压后退")
        var now = feedWindow(&cap, from: 0, bytes: 4_000)
        XCTAssertEqual(cap.maxQP, 40)
        for _ in 0..<20 { now = feedWindow(&cap, from: now, bytes: 4_000) }
        XCTAssertEqual(cap.maxQP, RemoteQualityCap.floor, "每帧 4 KB、预算 90 Mbps：一路收紧到下限")
    }

    /// 画面一下变复杂：第一帧超预算就退，不等丢帧（等到丢帧时码率已经透支，要连丢好几秒还）。
    func test_quality_cap_backs_off_on_the_first_oversized_frame() {
        var cap = RemoteQualityCap(now: 0)
        var now: UInt64 = 0
        for _ in 0..<12 { now = feedWindow(&cap, from: now, bytes: 4_000) }
        XCTAssertEqual(cap.maxQP, 29)
        // 90 Mbps / 60 fps ≈ 187 KB 一帧；300 KB 超了 1.5 倍。
        XCTAssertTrue(cap.record(encodedBytes: 300_000, targetBitrate: 90_000_000, frameRate: 60, now: now + 16 * ms))
        XCTAssertEqual(cap.maxQP, 32)
        XCTAssertFalse(cap.record(encodedBytes: 300_000, keyframe: true, targetBitrate: 90_000_000, frameRate: 60,
                                  now: now + 32 * ms), "关键帧本来就大，不算")
        for step in 0..<3 {
            cap.record(encodedBytes: 300_000, targetBitrate: 90_000_000, frameRate: 60, now: now + UInt64(48 + step * 16) * ms)
        }
        XCTAssertEqual(cap.maxQP, RemoteQualityCap.unrestricted, "连着超：35 → 38 → 到 40 以上就不限")
    }

    func test_quality_cap_backs_off_when_the_encoder_drops() {
        var cap = RemoteQualityCap(now: 0)
        var now: UInt64 = 0
        for _ in 0..<12 { now = feedWindow(&cap, from: now, bytes: 4_000) }
        now = feedWindow(&cap, from: now, bytes: 4_000, drops: 2)
        XCTAssertEqual(cap.maxQP, 29, "零星丢帧不收也不放")
        for drop in 1...3 {
            cap.record(encodedBytes: nil, targetBitrate: 90_000_000, frameRate: 60, now: now + UInt64(drop) * 16 * ms)
        }
        XCTAssertEqual(cap.maxQP, 32, "一个窗口里丢到 3 帧当场放宽")
    }

    func test_quality_cap_holds_when_the_budget_is_already_used() {
        var cap = RemoteQualityCap(now: 0)
        // 30 帧 × 100 KB / 0.5 s ≈ 49 Mbps，超过 90 Mbps 的一半：不再逼编码器多出。
        _ = feedWindow(&cap, from: 0, bytes: 100_000)
        XCTAssertEqual(cap.maxQP, RemoteQualityCap.unrestricted)
    }

    func test_quality_cap_relaxes_on_congestion() {
        var cap = RemoteQualityCap(now: 0)
        XCTAssertFalse(cap.congestion(), "不限时没得放")
        var now: UInt64 = 0
        for _ in 0..<4 { now = feedWindow(&cap, from: now, bytes: 4_000) }
        XCTAssertEqual(cap.maxQP, 37)
        XCTAssertTrue(cap.congestion())
        XCTAssertEqual(cap.maxQP, 40)
    }

    /// 屏幕上只有光标闪、时钟走：每秒几帧也要收紧，否则静止的字一直糊（真机 4K 上限卡在 37）。
    func test_quality_cap_tightens_at_a_low_frame_rate() {
        var cap = RemoteQualityCap(now: 0)
        var now = feedWindow(&cap, from: 0, frames: 2, bytes: 4_000)
        XCTAssertEqual(cap.maxQP, 40, "半秒只有 2 帧、预算没用上：照样收")
        for _ in 0..<20 { now = feedWindow(&cap, from: now, frames: 2, bytes: 4_000) }
        XCTAssertEqual(cap.maxQP, RemoteQualityCap.floor)
        // 收到底后画面一动、单帧超预算：当场放宽。
        XCTAssertTrue(cap.record(encodedBytes: 400_000, targetBitrate: 90_000_000, frameRate: 60, now: now + 16 * ms))
        XCTAssertEqual(cap.maxQP, RemoteQualityCap.floor + RemoteQualityCap.raiseStep)
    }

    func test_initial_bitrate_scales_with_pixels() {
        XCTAssertEqual(RemoteRateController.initialBitrate(width: 1920, height: 1080), 1920 * 1080 * 12)
        XCTAssertEqual(RemoteRateController.initialBitrate(width: 2144, height: 1206), 2144 * 1206 * 12,
                       "约 31 Mbps：低延迟编码器在桌面上用得到的量，起步就给")
        XCTAssertEqual(RemoteRateController.initialBitrate(width: 64, height: 64), RemoteRateController.minMinimumBitrate,
                       "下限")
        let config = RemoteRateController.config(width: 2464, height: 1600)
        XCTAssertEqual(config.maxBitrate, 2464 * 1600 * 24)
    }

    // MARK: - 几何

    func test_stream_size_fits_display_into_box_by_orientation_and_never_upscales() {
        // 3024×1964 的 Retina 屏塞进手机 2622×1206 的框：按高度受限。
        let fit = RemoteDesktopGeometry.streamSize(displayPixels: CGSize(width: 3024, height: 1964), maxWidth: 1206, maxHeight: 2622)
        XCTAssertEqual(fit.height, 1206)
        XCTAssertEqual(fit.width, 1856)
        XCTAssertEqual(fit.width % 2, 0)
        // 小屏不放大，奇数取偶。
        let small = RemoteDesktopGeometry.streamSize(displayPixels: CGSize(width: 1367, height: 769), maxWidth: 4000, maxHeight: 3000)
        XCTAssertEqual(small.width, 1366)
        XCTAssertEqual(small.height, 768)
        // 竖屏显示器：框也竖过来。
        let portrait = RemoteDesktopGeometry.streamSize(displayPixels: CGSize(width: 1080, height: 1920), maxWidth: 1920, maxHeight: 1080)
        XCTAssertEqual(portrait.width, 1080)
        XCTAssertEqual(portrait.height, 1920)
    }

    func test_global_point_maps_and_clamps_on_offset_display() {
        let bounds = CGRect(x: -1440, y: -900, width: 1440, height: 900)
        XCTAssertEqual(RemoteDesktopGeometry.globalPoint(x: 0, y: 0, displayBounds: bounds), CGPoint(x: -1440, y: -900))
        XCTAssertEqual(RemoteDesktopGeometry.globalPoint(x: 0.5, y: 0.5, displayBounds: bounds), CGPoint(x: -720, y: -450))
        // 贴边：停在最后一个点上，不跑到相邻的屏幕上去。
        XCTAssertEqual(RemoteDesktopGeometry.globalPoint(x: 1, y: 1.3, displayBounds: bounds), CGPoint(x: -1, y: -1))
        XCTAssertEqual(RemoteDesktopGeometry.globalPoint(x: -0.2, y: .nan, displayBounds: bounds), CGPoint(x: -1440, y: -900))
        let back = RemoteDesktopGeometry.normalized(CGPoint(x: -360, y: -225), displayBounds: bounds)
        XCTAssertEqual(back.x, 0.75, accuracy: 1e-6)
        XCTAssertEqual(back.y, 0.75, accuracy: 1e-6)
    }

    func test_viewport_fit_zoom_pan_and_mapping() {
        var viewport = RemoteDesktopViewport(contentSize: CGSize(width: 1512, height: 982), viewSize: CGSize(width: 874, height: 402))
        // 适配：纵向受限（402/982 < 874/1512）→ 上下贴满、左右留黑边。
        XCTAssertEqual(viewport.fitScale, 402.0 / 982.0, accuracy: 1e-9)
        let frame = viewport.contentFrame
        XCTAssertEqual(frame.height, 402, accuracy: 1e-6)
        XCTAssertEqual(frame.midX, 437, accuracy: 1e-6)
        let center = viewport.normalized(viewPoint: CGPoint(x: 437, y: 201))
        XCTAssertEqual(center.x, 0.5, accuracy: 1e-9)
        XCTAssertEqual(center.y, 0.5, accuracy: 1e-9)
        // 适配时拖不动。
        viewport.pan(by: CGSize(width: 100, height: 100))
        XCTAssertEqual(viewport.center, CGPoint(x: 0.5, y: 0.5))

        // 以某点为不动点放大：手指下的那块内容不动。
        let anchor = CGPoint(x: 300, y: 100)
        let before = viewport.normalized(viewPoint: anchor)
        viewport.zoom(by: 3, anchor: anchor)
        XCTAssertEqual(viewport.zoom, 3)
        let after = viewport.viewPoint(normalized: before)
        XCTAssertEqual(after.x, anchor.x, accuracy: 1e-6)
        XCTAssertEqual(after.y, anchor.y, accuracy: 1e-6)
        // 往右拖到底：可见区左边贴住显示器左边，不露黑边。
        viewport.pan(by: CGSize(width: 10_000, height: 0))
        XCTAssertEqual(viewport.contentFrame.minX, 0, accuracy: 1e-6)
        viewport.pan(by: CGSize(width: -10_000, height: -10_000))
        XCTAssertEqual(viewport.contentFrame.maxX, 874, accuracy: 1e-6)
        XCTAssertEqual(viewport.contentFrame.maxY, 402, accuracy: 1e-6)
        // 缩放有上下限。
        viewport.zoom(by: 100, anchor: anchor)
        XCTAssertEqual(viewport.zoom, RemoteDesktopViewport.maxZoom)
        viewport.zoom(by: 0.0001, anchor: anchor)
        XCTAssertEqual(viewport.zoom, RemoteDesktopViewport.minZoom)
        // 缩不到适配以下：停在适配，受限方向正好贴满视图，居中。
        XCTAssertEqual(viewport.zoom, 1)
        XCTAssertEqual(viewport.center, CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(viewport.contentFrame.height, viewport.viewSize.height, accuracy: 1e-6)
        XCTAssertEqual(viewport.contentFrame.midX, viewport.viewSize.width / 2, accuracy: 1e-6)
        viewport.setZoom(0.3)
        XCTAssertEqual(viewport.zoom, 1, "setZoom 也夹在适配")
    }

    func test_viewport_follows_pointer_when_zoomed() {
        var viewport = RemoteDesktopViewport(contentSize: CGSize(width: 1512, height: 982), viewSize: CGSize(width: 874, height: 402))
        viewport.setZoom(4)
        viewport.ensureVisible(CGPoint(x: 0.95, y: 0.1), margin: 40)
        let point = viewport.viewPoint(normalized: CGPoint(x: 0.95, y: 0.1))
        XCTAssertLessThanOrEqual(point.x, 874 - 40 + 1e-6)
        XCTAssertGreaterThanOrEqual(point.y, 40 - 1e-6)
        // 已经在可见区内：不动。
        let center = viewport.center
        viewport.ensureVisible(viewport.normalized(viewPoint: CGPoint(x: 437, y: 201)), margin: 40)
        XCTAssertEqual(viewport.center, center)
    }

    /// 在角落放大后光标落到画面外：要把光标留在画面里，下一次移动才不会把画面拽回光标那边。
    func test_pointer_kept_in_view_after_zoom_so_the_next_move_does_not_yank_the_viewport() {
        var viewport = RemoteDesktopViewport(contentSize: CGSize(width: 1600, height: 1000),
                                             viewSize: CGSize(width: 800, height: 500))
        viewport.zoom(by: 4, anchor: CGPoint(x: 780, y: 480))
        let center = CGPoint(x: 0.5, y: 0.5)
        let hidden = viewport.viewPoint(normalized: center)
        XCTAssertLessThan(hidden.x, 0, "前提：放大后光标在画面外")

        let kept = viewport.keepingVisible(center, margin: 48)
        let shown = viewport.viewPoint(normalized: kept)
        XCTAssertEqual(shown.x, 48, accuracy: 0.001)
        XCTAssertEqual(shown.y, 48, accuracy: 0.001)

        let before = viewport
        viewport.ensureVisible(kept, margin: 48)
        XCTAssertEqual(viewport, before, "留在画面里之后，移动光标不会让画面跳走")
    }

    func test_pointer_kept_in_view_stays_put_when_it_is_already_reachable() {
        var viewport = RemoteDesktopViewport(contentSize: CGSize(width: 1600, height: 1000),
                                             viewSize: CGSize(width: 800, height: 500))
        // 适配时整块显示器都在画面里：贴着显示器边的光标不该被往里推。
        let corner = CGPoint(x: 0.001, y: 0.999)
        XCTAssertEqual(viewport.keepingVisible(corner, margin: 48), corner)

        // 放大后停在显示器左上角：那两条边是显示器真实的边，光标可以贴着。
        viewport.zoom(by: 4, anchor: .zero)
        let topLeft = CGPoint(x: 0.001, y: 0.001)
        XCTAssertEqual(viewport.keepingVisible(topLeft, margin: 48), topLeft)
        let before = viewport
        viewport.ensureVisible(topLeft, margin: 48)
        XCTAssertEqual(viewport, before)
    }

    func test_trackpad_moves_finer_when_zoomed_accelerates_and_clamps() {
        var viewport = RemoteDesktopViewport(contentSize: CGSize(width: 1000, height: 500), viewSize: CGSize(width: 500, height: 250))
        let start = CGPoint(x: 0.5, y: 0.5)
        let slow = RemoteTrackpad.advance(start, by: CGSize(width: 10, height: 0), gain: 1, viewport: viewport)
        // 适配比例 0.5：10 视图点 = 20 显示器点 = 0.02。
        XCTAssertEqual(slow.x, 0.52, accuracy: 1e-9)
        viewport.setZoom(4)
        let zoomed = RemoteTrackpad.advance(start, by: CGSize(width: 10, height: 0), gain: 1, viewport: viewport)
        XCTAssertEqual(zoomed.x, 0.505, accuracy: 1e-9, "放大 4 倍后同样的手指位移只走 1/4")
        let fast = RemoteTrackpad.advance(start, by: CGSize(width: 10, height: 0), gain: 2, viewport: viewport)
        XCTAssertGreaterThan(fast.x - 0.5, zoomed.x - 0.5, "增益大走得远")
        let clamped = RemoteTrackpad.advance(CGPoint(x: 0.99, y: 0.01), by: CGSize(width: 900, height: -900), gain: 1,
                                             viewport: viewport)
        XCTAssertEqual(clamped, CGPoint(x: 1, y: 0))
    }

    /// 慢慢对准时光标不能明显落后于手指，否则手指一慢就像速度在衰减。
    func test_trackpad_keeps_up_with_a_slow_finger() {
        XCTAssertGreaterThanOrEqual(RemoteTrackpad.acceleration(speed: 0), 0.8)
        XCTAssertGreaterThan(RemoteTrackpad.acceleration(speed: 80), 0.9)
    }

    /// 快停下的那一段（300 点/秒以下）不能比手指快太多，否则收不住、冲过目标；快甩仍要走得远。
    func test_trackpad_does_not_overshoot_while_slowing_down() {
        XCTAssertLessThan(RemoteTrackpad.acceleration(speed: 150), 1.15)
        XCTAssertLessThan(RemoteTrackpad.acceleration(speed: 300), 1.45)
        XCTAssertEqual(RemoteTrackpad.acceleration(speed: 10_000), RemoteTrackpad.maximumGain)
        XCTAssertEqual(RemoteTrackpad.acceleration(speed: .nan), 0.8)
        let gains = stride(from: 0, through: 1200, by: 20).map { RemoteTrackpad.acceleration(speed: CGFloat($0)) }
        XCTAssertEqual(gains, gains.sorted(), "越快倍数越大，没有回头")
    }

    func test_edge_velocity_points_to_the_nearest_edge_and_grows_toward_it() {
        let size = CGSize(width: 400, height: 800)
        XCTAssertEqual(RemoteTrackpad.edgeVelocity(at: CGPoint(x: 200, y: 400), in: size), .zero)
        let left = RemoteTrackpad.edgeVelocity(at: CGPoint(x: 16, y: 400), in: size)
        XCTAssertEqual(left, CGSize(width: -200, height: 0))
        let corner = RemoteTrackpad.edgeVelocity(at: CGPoint(x: 400, y: 800), in: size)
        XCTAssertEqual(corner, CGSize(width: 400, height: 400))
    }

    /// 只造事件读回来，不投递：app 看到的阶段必须和手机发的一致。
    func test_injected_scroll_phases_read_back_as_sent() throws {
        let cases: [(RemoteScrollPhase, NSEvent.Phase, NSEvent.Phase)] = [
            (.began, .began, []),
            (.changed, .changed, []),
            (.ended, .ended, []),
            (.momentumBegan, [], .began),
            (.momentum, [], .changed),
            (.momentumEnded, [], .ended),
        ]
        for (phase, expectedPhase, expectedMomentum) in cases {
            let (scrollPhase, momentumPhase) = RemoteEventInjector.phases(phase)
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                              wheel1: 5, wheel2: 0, wheel3: 0))
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrollPhase)
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
            let read = try XCTUnwrap(NSEvent(cgEvent: event))
            XCTAssertEqual(read.phase, expectedPhase, "\(phase)")
            XCTAssertEqual(read.momentumPhase, expectedMomentum, "\(phase)")
            XCTAssertEqual(read.scrollingDeltaY, 5, "像素位移不缩放")
        }
    }

    // MARK: - 键码

    func test_key_map_hid_and_characters() {
        XCTAssertEqual(RemoteKeyMap.keyCode(hidUsage: 0x04), 0x00, "a")
        XCTAssertEqual(RemoteKeyMap.keyCode(hidUsage: 0x1D), 0x06, "z")
        XCTAssertEqual(RemoteKeyMap.keyCode(hidUsage: 0x1E), 0x12, "1")
        XCTAssertEqual(RemoteKeyMap.keyCode(hidUsage: 0x27), 0x1D, "0")
        XCTAssertEqual(RemoteKeyMap.keyCode(hidUsage: 0x28), RemoteKeyMap.Key.returnKey)
        XCTAssertEqual(RemoteKeyMap.keyCode(hidUsage: 0x2A), RemoteKeyMap.Key.delete)
        XCTAssertEqual(RemoteKeyMap.keyCode(hidUsage: 0x3A), 0x7A, "F1")
        XCTAssertEqual(RemoteKeyMap.keyCode(hidUsage: 0x45), 0x6F, "F12")
        XCTAssertEqual(RemoteKeyMap.keyCode(hidUsage: 0x50), RemoteKeyMap.Key.left)
        XCTAssertEqual(RemoteKeyMap.keyCode(hidUsage: 0x52), RemoteKeyMap.Key.up)
        XCTAssertNil(RemoteKeyMap.keyCode(hidUsage: 0xE3), "修饰键本身不发")

        XCTAssertEqual(RemoteKeyMap.keyCode(for: "c")?.code, 0x08)
        XCTAssertEqual(RemoteKeyMap.keyCode(for: "c")?.shift, false)
        XCTAssertEqual(RemoteKeyMap.keyCode(for: "C")?.code, 0x08)
        XCTAssertEqual(RemoteKeyMap.keyCode(for: "C")?.shift, true)
        XCTAssertEqual(RemoteKeyMap.keyCode(for: "?")?.code, 0x2C)
        XCTAssertEqual(RemoteKeyMap.keyCode(for: "?")?.shift, true)
        XCTAssertEqual(RemoteKeyMap.keyCode(for: "\n")?.code, RemoteKeyMap.Key.returnKey)
        XCTAssertNil(RemoteKeyMap.keyCode(for: "你"))
        // 每个字母都有键码且互不相同。
        let codes = "abcdefghijklmnopqrstuvwxyz".compactMap { RemoteKeyMap.keyCode(for: $0)?.code }
        XCTAssertEqual(Set(codes).count, 26)
    }
}
