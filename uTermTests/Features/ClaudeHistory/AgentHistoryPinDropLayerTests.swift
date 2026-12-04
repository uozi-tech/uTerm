import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// 侧栏拖动置顶松手后，跟着光标的卡片停在原地约 300ms 才和列表一起变（用户录屏，2026-12-04）。
/// 根因是落点用了 SwiftUI 的 `.onDrop`：它收下之后要再过约 300ms 才让系统结束拖动会话，期间主线程是空的、
/// 只是卡片不收、列表不画（独立探针在 macOS 27.2 上真鼠标实测：`.onDrop` 303ms，AppKit 的落点 1ms，
/// 垫在 SwiftUI 内容背后、`hitTest` 返回 nil 的 AppKit 层也是 1ms）。
///
/// 系统的拖动会话在测试宿主里驱动不了（没有发鼠标事件的权限），这里钉两件事：
/// 1. 列表的落点是 AppKit 的 `AgentHistoryPinDropLayerView`，不是 SwiftUI 的 `.onDrop`
///   （`.onDrop` 在视图树里挂一个 `_PlatformDraggingDestinationView`：列表里不能有）；
/// 2. 起一次真的拖动（经容器级拖动层、`startSession` 钩子替掉系统会话），把落点的 AppKit 回调当系统调：
///    拖到顶上进置顶、从置顶拖到下面取消置顶，结果和以前一样。
@MainActor
final class AgentHistoryPinDropLayerTests: XCTestCase {
    private typealias Session = AgentHistoryFakeSource.Session
    private var defaults: UserDefaults!
    private var suite = ""
    private let pinType = NSPasteboard.PasteboardType(UTType.utermAgentHistoryPin.identifier)

    override func setUp() async throws {
        try await super.setUp()
        suite = "pin-drop-layer-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        AgentHistoryListCache.shared.removeAll()
    }

    override func tearDown() async throws {
        AgentHistoryListCache.shared.removeAll()
        defaults?.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    private func sendMouse(_ type: NSEvent.EventType, window: NSWindow, at windowPoint: NSPoint) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: windowPoint, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        NSApp.sendEvent(event)
    }

    /// 系统交给落点的拖动信息：这里只用得到位置和剪贴板。
    private final class FakeDraggingInfo: NSObject, NSDraggingInfo {
        let window: NSWindow
        let location: NSPoint
        let pasteboard: NSPasteboard

        init(window: NSWindow, location: NSPoint, pasteboard: NSPasteboard) {
            self.window = window
            self.location = location
            self.pasteboard = pasteboard
        }

        var draggingDestinationWindow: NSWindow? { window }
        var draggingSourceOperationMask: NSDragOperation { .move }
        var draggingLocation: NSPoint { location }
        var draggedImageLocation: NSPoint { location }
        var draggedImage: NSImage? { nil }
        var draggingPasteboard: NSPasteboard { pasteboard }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                    classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func resetSpringLoading() {}
    }

    func testListDropsThroughAppKitLayer() async throws {
        let previousGrouping = UserDefaults.standard.string(forKey: DefaultsKey.agentHistoryGrouping)
        UserDefaults.standard.set(AgentHistoryGrouping.date.rawValue, forKey: DefaultsKey.agentHistoryGrouping)
        defer {
            if let previousGrouping {
                UserDefaults.standard.set(previousGrouping, forKey: DefaultsKey.agentHistoryGrouping)
            } else {
                UserDefaults.standard.removeObject(forKey: DefaultsKey.agentHistoryGrouping)
            }
        }
        let now = Date()
        let sessions = (0..<4).map { n in
            Session(id: "s\(n)", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "会话 \(n)", modifiedAt: now.addingTimeInterval(-TimeInterval(n * 60)))
        }
        let history = AgentHistoryModel(source: AgentHistoryFakeSource(tool: .claude, sessions: sessions),
                                        preferredDirectory: nil, followsCurrentProject: false)
        let pins = AgentHistoryPins(host: .local, defaults: defaults)
        history.pins = pins
        await history.start()
        for _ in 0..<200 where history.hasMore || history.isListing { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(history.visibleFiles.count, 4)

        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: 300, height: 600),
                                      key: true, placement: .transparentOnScreen)
        let host = NSHostingView(rootView: AgentHistorySessionList(history: history).frame(width: 300, height: 600))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 600)
        window.contentView = host
        defer {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        func settle() async throws {
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(60))
            }
        }
        try await settle()

        func swiftUIDropTargets(in view: NSView) -> Int {
            (String(describing: type(of: view)).contains("DraggingDestinationView") ? 1 : 0)
                + view.subviews.map(swiftUIDropTargets).reduce(0, +)
        }
        XCTAssertEqual(swiftUIDropTargets(in: host), 0,
                       "列表里不能有 SwiftUI 的 `.onDrop`（它挂一个 `_PlatformDraggingDestinationView`）：松手后要多拖 300ms 才结束拖动")
        let drops = views(AgentHistoryPinDropLayerView.self, in: host)
        XCTAssertEqual(drops.count, 1, "整份列表一个 AppKit 落点")
        let drop = try XCTUnwrap(drops.first)
        XCTAssertTrue(drop.registeredDraggedTypes.contains(pinType))
        XCTAssertNil(drop.hitTest(NSPoint(x: 50, y: 50)), "点击照常穿过落点")
        let viewport = try XCTUnwrap(drop.enclosingScrollView?.contentView.bounds.height)
        XCTAssertGreaterThanOrEqual(drop.bounds.height, viewport - 1, "落点铺满列表的可见区域，空白处也认")
        let dragLayer = try XCTUnwrap(views(AgentHistoryRowDragLayerView.self, in: host).first)
        var started: [String] = []
        dragLayer.startSession = { file, _, _ in started.append(file.sessionID) }

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("pin-drop-layer-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects([AgentHistoryPinDragPayload.pasteboardItem()])
        func info(atListY y: CGFloat) -> FakeDraggingInfo {
            FakeDraggingInfo(window: window, location: drop.convert(NSPoint(x: 80, y: y), to: nil), pasteboard: pasteboard)
        }
        /// 在拖动层坐标的 `y` 按下、拖过死区起一次拖动。
        func beginDrag(atRowY y: CGFloat) throws {
            let start = dragLayer.convert(NSPoint(x: 80, y: y), to: nil)
            try sendMouse(.leftMouseDown, window: window, at: start)
            try sendMouse(.leftMouseDragged, window: window, at: NSPoint(x: start.x, y: start.y - 16))
        }

        // ① 拖 s1（还没有置顶：0 高的锚 + 组标题 2..32，s0 34..64，s1 66..96）到顶上那条「拖到这里置顶」，松手进置顶。
        // 那一条在拖动进了列表之后才画出来、记下位置（系统接着一直报位置，这里画完再报一次）。
        try beginDrag(atRowY: 81)
        XCTAssertEqual(started, ["s1"])
        _ = drop.draggingEntered(info(atListY: 12))
        try await settle()
        XCTAssertEqual(drop.draggingUpdated(info(atListY: 12)), .move, "悬在顶上那条落点上：接")
        XCTAssertTrue(drop.performDragOperation(info(atListY: 12)), "松手进置顶")
        XCTAssertEqual(pins.keys, [AgentHistoryPinKey(tool: .claude, sessionID: "s1")])
        try await settle()

        // ② 再从「置顶」里（组标题 0..30，s1 32..62）拖到下面松手：取消置顶。
        try beginDrag(atRowY: 47)
        XCTAssertEqual(started, ["s1", "s1"])
        XCTAssertEqual(drop.draggingUpdated(info(atListY: 400)), .move, "拖出「置顶」：接（取消置顶）")
        XCTAssertTrue(drop.performDragOperation(info(atListY: 400)))
        XCTAssertEqual(pins.keys, [], "拖出去松手取消置顶")
        try await settle()

        // ③ 没置顶的行拖到下面：不接、不改。
        try beginDrag(atRowY: 113)
        XCTAssertEqual(drop.draggingUpdated(info(atListY: 400)), [], "没置顶的行拖到下面：什么都不做")
        XCTAssertFalse(drop.performDragOperation(info(atListY: 400)))
        XCTAssertEqual(pins.keys, [])
    }
}
