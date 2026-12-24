import UIKit
import XCTest
@testable import uTermMobile

/// 触控板模式下手指每动一次，Mac 就该在同一帧收到指针位置，中间不隔帧。
///
/// 远端画面静止、没有视频帧帮忙撑着节拍器，正是「只在移动光标」的情形。
@MainActor
final class RemoteTrackpadPacingTests: XCTestCase {
    private var window: RecordingWindow?
    private var driver: EarlyTicker?

    override func tearDown() async throws {
        driver?.stop()
        driver = nil
        window?.isHidden = true
        window = nil
    }

    /// 合成手指，每个显示帧一次。驱动的节拍器先于画布的那个注册，所以每一帧都是先来触摸、再轮到画布发送，和真手指一样。
    func testEveryFingerFrameReachesTheMacWhileThePictureIsStill() async throws {
        let frames = 90
        let driver = EarlyTicker()
        self.driver = driver
        driver.start()
        let source = RecordingSource()
        let canvas = try mountedCanvas(source: source)
        try await Task.sleep(for: .milliseconds(500))
        let window = try XCTUnwrap(window)
        let finger = try SyntheticFinger(window: window)
        let start = CGPoint(x: window.bounds.midX - 60, y: window.bounds.midY)
        var step = 0
        var failure: Error?
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            driver.step = { _ in
                do {
                    switch step {
                    case 0: try finger.down(at: start)
                    case 1...(frames + 10):
                        // 来回走，始终在画面中间：碰到边指针不动，就没有东西可发。光标最多走手指的
                        // `RemoteTrackpad.maximumGain` 倍，来回 40 点离边还远。
                        let phase = step % 20
                        let offset = CGFloat(phase < 10 ? phase : 20 - phase) * 4
                        try finger.move(to: CGPoint(x: start.x + offset, y: start.y))
                    default:
                        try finger.up()
                        driver.step = nil
                        done.resume()
                    }
                } catch {
                    failure = error
                    driver.step = nil
                    done.resume()
                }
                step += 1
            }
        }
        if let failure { throw failure }
        let run = Run(touches: window.touchMoves, sends: source.moves)
        print("[trackpad-pacing] 合成手指：\(run.summary)")
        canvas.teardown()
        XCTAssertGreaterThanOrEqual(run.touches, 80, "驱动没跑满，读数不算")
        XCTAssertGreaterThanOrEqual(run.sentShare, 0.95, "手指动了，指针却没在下一次触摸之前发出去：\(run.summary)")
    }

    /// 双击：两下都是点击，Mac 收到的要是双击。单指长按：画面静止时也要到点就按下左键，松手才抬起。
    func testTwoTapsAreADoubleClickAndAHoldPressesWhileFingerIsStillDown() async throws {
        let source = RecordingSource()
        let canvas = try mountedCanvas(source: source)
        let window = try XCTUnwrap(window)
        let finger = try SyntheticFinger(window: window)
        let point = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        for _ in 0..<2 {
            try finger.down(at: point)
            try await Task.sleep(for: .milliseconds(60))
            try finger.up()
        }
        XCTAssertEqual(source.buttons, ["按下 1", "抬起 1", "按下 2", "抬起 2"])
        try await Task.sleep(for: .milliseconds(600))
        try finger.down(at: point)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(source.buttons, ["按下 1", "抬起 1", "按下 2", "抬起 2", "按下 1"],
                       "手指还按着就该按下左键")
        try finger.up()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(source.buttons, ["按下 1", "抬起 1", "按下 2", "抬起 2", "按下 1", "抬起 1"])
        canvas.teardown()
    }

    /// 两指按住：画面静止、没有别的触摸时也要到点就按下右键，松手才抬起；很快抬起的是点一下右键。
    /// 2026-12-22 user：远程桌面里两指长按没反应。
    func testTwoFingerHoldPressesRightWhileTheFingersAreStillDown() async throws {
        let source = RecordingSource()
        let canvas = try mountedCanvas(source: source)
        let window = try XCTUnwrap(window)
        let first = try SyntheticFinger(window: window), second = try SyntheticFinger(window: window)
        first.companion = second
        second.companion = first
        let x = window.bounds.midX, y = window.bounds.midY
        try first.down(at: CGPoint(x: x - 40, y: y))
        try second.down(at: CGPoint(x: x + 40, y: y))
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(source.rightButtons, ["按下"], "手指还按着就该弹菜单")
        try first.up()
        try second.up()
        XCTAssertEqual(source.rightButtons, ["按下", "抬起"])

        try await Task.sleep(for: .milliseconds(400))
        try first.down(at: CGPoint(x: x - 40, y: y))
        try second.down(at: CGPoint(x: x + 40, y: y))
        try await Task.sleep(for: .milliseconds(80))
        try first.up()
        try second.up()
        XCTAssertEqual(source.rightButtons, ["按下", "抬起", "按下", "抬起"])
        XCTAssertEqual(source.buttons.count, 4, "只有右键，没有顺带点左键")
        canvas.teardown()
    }

    /// 滚动的每一步都带本机时刻、只增不减，Mac 才能还原真实间隔（同 Mac 主控端）。
    func testScrollStepsCarryIncreasingTimestamps() async throws {
        let source = RecordingSource()
        let canvas = try mountedCanvas(source: source)
        canvas.setTouchMode(true)
        let window = try XCTUnwrap(window)
        let finger = try SyntheticFinger(window: window)
        let x = window.bounds.midX, y = window.bounds.midY
        try finger.down(at: CGPoint(x: x, y: y))
        for step in 1...12 {
            try finger.move(to: CGPoint(x: x, y: y - CGFloat(step) * 12))
            try await Task.sleep(for: .milliseconds(16))
        }
        try finger.up()
        try await Task.sleep(for: .milliseconds(150))
        canvas.teardown()
        let stamps = source.scrollNanos.compactMap { $0 }
        XCTAssertGreaterThan(stamps.count, 10)
        XCTAssertEqual(stamps.count, source.scrollNanos.count, "有的滚动没带时刻")
        XCTAssertEqual(stamps, stamps.sorted(), "时刻倒退会被 Mac 当成新的一次滚动")
    }

    /// 真触摸（模拟器里用外面的滑动，真机上用手指）。默认跳过：`TEST_RUNNER_UTERM_TRACKPAD_LISTEN=<秒>`。
    func testListenToRealTouches() async throws {
        guard let seconds = ProcessInfo.processInfo.environment["UTERM_TRACKPAD_LISTEN"].flatMap(Double.init) else {
            throw XCTSkip("只在量真触摸时跑")
        }
        let source = RecordingSource()
        let canvas = try mountedCanvas(source: source)
        let window = try XCTUnwrap(window)
        print("[trackpad-pacing] 开始听触摸 \(seconds) 秒，屏幕 \(window.screen.maximumFramesPerSecond) Hz")
        try await Task.sleep(for: .seconds(seconds))
        print("[trackpad-pacing] 真触摸：\(Run(touches: window.touchMoves, sends: source.moves).summary)")
        canvas.teardown()
    }

    // MARK: - 读数

    private struct Run {
        let touches: Int
        /// 这次触摸之后、下一次触摸之前发出了指针的占比。
        let sentShare: Double
        let summary: String

        init(touches times: [CFTimeInterval], sends: [CFTimeInterval]) {
            var answered = 0, delays: [Double] = [], next = 0
            for (index, touch) in times.enumerated() {
                let end = index + 1 < times.count ? times[index + 1] : touch + 0.1
                while next < sends.count, sends[next] < touch { next += 1 }
                guard next < sends.count, sends[next] < end else { continue }
                answered += 1
                delays.append(sends[next] - touch)
            }
            func spread(_ values: [Double]) -> String {
                guard !values.isEmpty else { return "—" }
                let s = values.sorted()
                return String(format: "p50 %.1f / p95 %.1f ms", s[s.count / 2] * 1000, s[min(s.count - 1, s.count * 95 / 100)] * 1000)
            }
            // 隔 100 ms 以上的是两次滑动之间，不算。
            func gaps(_ t: [CFTimeInterval]) -> [Double] { zip(t.dropFirst(), t).map { $0 - $1 }.filter { $0 < 0.1 } }
            touches = times.count
            sentShare = times.isEmpty ? 0 : Double(answered) / Double(times.count)
            summary = "触摸 \(times.count) 次（间隔 \(spread(gaps(times)))），\(answered) 次当帧发出（\(Int(sentShare * 100))%，"
                + "触摸→发出 \(spread(delays))），共发 \(sends.count) 次（间隔 \(spread(gaps(sends)))）"
        }
    }

    // MARK: - 夹具

    /// 记下每次带移动的触摸派发的时刻。
    private final class RecordingWindow: UIWindow {
        private(set) var touchMoves: [CFTimeInterval] = []

        override func sendEvent(_ event: UIEvent) {
            if event.type == .touches, event.allTouches?.contains(where: { $0.phase == .moved }) == true {
                touchMoves.append(CACurrentMediaTime())
            }
            super.sendEvent(event)
        }
    }

    @MainActor
    private final class EarlyTicker: NSObject {
        private var link: CADisplayLink?
        var step: (@MainActor (CADisplayLink) -> Void)?

        func start() {
            let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() {
            link?.invalidate()
            link = nil
        }

        @objc private func frame(_ link: CADisplayLink) { step?(link) }
    }

    private func mountedCanvas(source: RecordingSource) throws -> RemoteDesktopCanvasView {
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let session = RemoteDesktopSession(client: client, maxWidth: 1280, maxHeight: 800, source: source)
        session.externalConfigured(displaySize: CGSize(width: 1280, height: 800), streamWidth: 1280, streamHeight: 800,
                                   canControl: true, controlNote: nil)
        let canvas = RemoteDesktopCanvasView(session: session, keys: RemoteDesktopKeyState())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = RecordingWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.isHidden = false
        window.makeKey()
        self.window = window
        canvas.frame = window.bounds
        window.addSubview(canvas)
        canvas.updateContentSize(CGSize(width: 1280, height: 800))
        canvas.setTouchMode(false)
        canvas.layoutIfNeeded()
        return canvas
    }

    /// 记下发出的输入：指针移动的时刻、左键、滚动带的时刻。
    private final class RecordingSource: RemoteDesktopExternalSource {
        private(set) var moves: [CFTimeInterval] = []
        private(set) var buttons: [String] = []
        private(set) var rightButtons: [String] = []
        private(set) var scrollNanos: [UInt64?] = []

        func open(_ session: RemoteDesktopSession) {}
        func close() {}
        func send(_ input: RemoteDesktopInput) {
            switch input {
            case .move: moves.append(CACurrentMediaTime())
            case .button(let button, let down, let count, _, _, _):
                buttons.append("\(down ? "按下" : "抬起") \(count)")
                if button == .right { rightButtons.append(down ? "按下" : "抬起") }
            case .scroll(_, _, _, _, let nanos): scrollNanos.append(nanos)
            default: break
            }
        }
        func setPaused(_ paused: Bool) {}
        var prefersDirectTouch: Bool { false }
        var acceptsPaste: Bool { false }
        func paste(_ content: RemoteDesktopPaste) throws {}
        var pictureCarriesPointer: Bool { false }
        var actions: [RemoteDesktopExternalAction] { [] }
        var gestures: [RemoteDesktopExternalAction] { [] }
        func perform(_ action: RemoteDesktopExternalAction) {}
        func follow(landscape: Bool) {}
    }
}
