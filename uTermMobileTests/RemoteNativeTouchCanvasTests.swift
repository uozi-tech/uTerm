import UIKit
import XCTest
@testable import uTermMobile

/// 画布上的手指走原生触摸还是模拟鼠标。
@MainActor
final class RemoteNativeTouchCanvasTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    /// 真机上「还是没反应」（2026-12-26）：Mac 说好了之后，刚用过鼠标的 2.3 秒里仍走模拟鼠标，而每一下模拟鼠标又把这段时间
    /// 重新算起，隔一两秒试一次就永远换不过来。
    func testFingersNeverFallBackToTheMouseOnceNativeTouchIsOn() async throws {
        let source = RecordingSource()
        let (canvas, session) = try mountedCanvas(source: source)
        let finger = try SyntheticFinger(window: XCTUnwrap(window))
        let point = CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
        try await press(finger, at: point, for: .milliseconds(60))
        XCTAssertEqual(source.pointerInputs.filter { $0 == "键" }.count, 2, "还没打开时是一次鼠标点击")

        session.nativeTouchReady = true
        XCTAssertTrue(session.usesNativeTouch)
        canvas.nativeTouch = true
        source.pointerInputs.removeAll()
        for index in 0..<3 {
            try await press(finger, at: CGPoint(x: point.x + CGFloat(index) * 30, y: point.y - 40), for: .milliseconds(700))
            try await Task.sleep(for: .milliseconds(500))
        }
        XCTAssertEqual(source.pointerInputs, [])
        canvas.teardown()
    }

    /// 真机「好像要手动切换一下」（2026-12-27）：刚连上还在登录时按住，好了之后那根手指仍算鼠标，一动就成了拖拽。
    func testAFingerHeldWhileTheMacGetsReadyIsTakenOver() async throws {
        let source = RecordingSource()
        let (canvas, session) = try mountedCanvas(source: source)
        let finger = try SyntheticFinger(window: XCTUnwrap(window))
        let point = CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
        try finger.down(at: point)
        try await Task.sleep(for: .milliseconds(700))
        session.nativeTouchReady = true
        canvas.nativeTouch = true
        try await Task.sleep(for: .milliseconds(100))
        source.pointerInputs.removeAll()
        for step in 1...10 {
            try finger.move(to: CGPoint(x: point.x + CGFloat(step) * 6, y: point.y))
            try await Task.sleep(for: .milliseconds(16))
        }
        try finger.up()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(source.pointerInputs, [])
        canvas.teardown()
    }

    /// 已经在拖拽了就不换：半路抬起左键会把东西丢在中间。
    func testADragAlreadyInProgressStaysAMouseDrag() async throws {
        let source = RecordingSource()
        let (canvas, session) = try mountedCanvas(source: source)
        let finger = try SyntheticFinger(window: XCTUnwrap(window))
        let point = CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
        try finger.down(at: point)
        try await Task.sleep(for: .milliseconds(700))
        try finger.move(to: CGPoint(x: point.x + 40, y: point.y))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(source.pointerInputs.filter { $0 == "键" }.count, 1)
        session.nativeTouchReady = true
        canvas.nativeTouch = true
        try finger.move(to: CGPoint(x: point.x + 80, y: point.y))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(source.pointerInputs.filter { $0 == "键" }.count, 1)
        try finger.up()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(source.pointerInputs.filter { $0 == "键" }.count, 2)
        canvas.teardown()
    }

    private func press(_ finger: SyntheticFinger, at point: CGPoint, for duration: Duration) async throws {
        try finger.down(at: point)
        try await Task.sleep(for: duration)
        try finger.up()
        try await Task.sleep(for: .milliseconds(50))
    }

    private func mountedCanvas(source: RecordingSource) throws -> (RemoteDesktopCanvasView, RemoteDesktopSession) {
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let session = RemoteDesktopSession(client: client, maxWidth: 1280, maxHeight: 800, source: source)
        session.externalConfigured(displaySize: CGSize(width: 1280, height: 800), streamWidth: 1280, streamHeight: 800,
                                   canControl: true, controlNote: nil)
        session.externalStateChanged(.streaming)
        let canvas = RemoteDesktopCanvasView(session: session, keys: RemoteDesktopKeyState())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.isHidden = false
        window.makeKey()
        self.window = window
        canvas.frame = window.bounds
        window.addSubview(canvas)
        canvas.updateContentSize(CGSize(width: 1280, height: 800))
        canvas.setTouchMode(true)
        canvas.layoutIfNeeded()
        return (canvas, session)
    }

    private final class RecordingSource: RemoteDesktopExternalSource {
        var pointerInputs: [String] = []

        func open(_ session: RemoteDesktopSession) {}
        func close() {}
        func send(_ input: RemoteDesktopInput) {
            switch input {
            case .move: pointerInputs.append("移动")
            case .button: pointerInputs.append("键")
            case .scroll: pointerInputs.append("滚动")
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
