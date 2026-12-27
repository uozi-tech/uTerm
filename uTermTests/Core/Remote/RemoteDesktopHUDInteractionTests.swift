import AppKit
import XCTest
@testable import uTerm

/// 性能 HUD 的点击与拖动：真的鼠标事件送进窗口。
@MainActor
final class RemoteDesktopHUDInteractionTests: XCTestCase {
    @Observable final class Model {
        var mode = RemoteDesktopHUDMode.simple
        @ObservationIgnored var clicksBelow = 0
    }

    /// 垫在下面的画面，数点到了几下。
    private final class Picture: NSView {
        let model: Model
        init(_ model: Model) {
            self.model = model
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func mouseUp(with event: NSEvent) { model.clicksBelow += 1 }
    }

    private let size = CGSize(width: 900, height: 600)

    func test_click_switches_detail_and_drag_leaves_it_where_dropped() async throws {
        // 测试宿主和正式版共用一份偏好，拖到的位置写进一次性的存储。
        let suite = "RemoteDesktopHUDInteractionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = RemoteMacClient(macName: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let session = RemoteDesktopSession(client: client, maxWidth: 1920, maxHeight: 1080)
        let model = Model()
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 100, y: 100), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let picture = Picture(model), content = session.hudContent
        let hud = RemoteDesktopHUDView(content: { content }, store: defaults, insets: NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12),
                                       mode: { model.mode }, setMode: { model.mode = $0 })
        picture.fill(with: hud)
        window.contentView = picture
        window.orderFrontRegardless()
        defer { window.close() }
        try await settle()

        // 默认在右上角。
        let topRight = CGPoint(x: size.width - 40, y: 24)
        try await click(topRight, in: window)
        XCTAssertEqual(model.mode, .full)
        try await click(topRight, in: window)
        XCTAssertEqual(model.mode, .simple)

        try await click(CGPoint(x: size.width / 2, y: size.height / 2), in: window)
        XCTAssertEqual(model.clicksBelow, 1, "HUD 之外照样点得到下面的画面")

        // 拖到画面中间偏左：停在那里，不吸到边上。
        let middle = CGPoint(x: 330, y: 380)
        try await drag(from: topRight, to: middle, in: window)
        XCTAssertEqual(model.mode, .simple, "拖动不算点击")
        let saved = try XCTUnwrap(defaults.string(forKey: DefaultsKey.remoteDesktopHUDPosition)
            .flatMap(RemoteDesktopHUDPosition.init(rawValue:)))
        XCTAssertTrue((0.1..<0.5).contains(saved.x), "\(saved)")
        XCTAssertTrue((0.5..<0.75).contains(saved.y), "\(saved)")
        try await click(middle, in: window)
        XCTAssertEqual(model.mode, .full, "鼠标底下还是它")
        try await click(middle, in: window)
        XCTAssertEqual(model.mode, .simple)

        // 接着从那里再拖一次，拖出左下角的收回边上。
        try await drag(from: middle, to: CGPoint(x: -300, y: size.height + 200), in: window)
        XCTAssertEqual(defaults.string(forKey: DefaultsKey.remoteDesktopHUDPosition), "0.0,1.0")
        try await click(CGPoint(x: 30, y: size.height - 18), in: window)
        XCTAssertEqual(model.mode, .full)
        XCTAssertEqual(model.clicksBelow, 1)
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(450)) }

    private func send(_ type: NSEvent.EventType, _ point: CGPoint, to window: NSWindow) throws {
        // 用例按左上角为原点写，窗口坐标的原点在左下角。
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: CGPoint(x: point.x, y: size.height - point.y), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        window.sendEvent(event)
    }

    private func click(_ point: CGPoint, in window: NSWindow) async throws {
        try send(.leftMouseDown, point, to: window)
        try await Task.sleep(for: .milliseconds(30))
        try send(.leftMouseUp, point, to: window)
        try await settle()
    }

    private func drag(from start: CGPoint, to end: CGPoint, in window: NSWindow) async throws {
        try send(.leftMouseDown, start, to: window)
        for step in 1...12 {
            let t = CGFloat(step) / 12
            try await Task.sleep(for: .milliseconds(16))
            try send(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * t,
                                                y: start.y + (end.y - start.y) * t), to: window)
        }
        try await Task.sleep(for: .milliseconds(120))
        try send(.leftMouseUp, end, to: window)
        try await settle()
    }
}
