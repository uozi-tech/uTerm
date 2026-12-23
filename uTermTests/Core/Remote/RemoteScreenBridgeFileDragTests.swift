import AppKit
@preconcurrency import Network
import XCTest
@testable import uTerm

/// 拖着文件推过屏幕边缘。两台 Mac 都是完整的生产代码（被控端、协调器、窗口代理中心、互传），经本机回环互相连着；
/// 系统的拖放、指针、键鼠都是假的，不动这台 Mac 上的任何东西。
@MainActor
final class RemoteScreenBridgeFileDragTests: XCTestCase {
    private typealias Event = RemoteScreenBridgePointerEvent
    private static let fileTypes = [NSPasteboard.PasteboardType.fileURL.rawValue]
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("file-drag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func makePair(prefetchLimit: Int64 = RemoteShareController.prefetchLimit, bKnowsFiles: Bool = true,
                          dropDeadline: Duration = .seconds(5)) async throws -> (a: Mac, b: Mac) {
        // B 在 A 右边。
        let a = try await Mac("A", peerEdge: .right, folder, prefetchLimit: prefetchLimit, dropDeadline: dropDeadline)
        let b = try await Mac("B", peerEdge: .left, folder, prefetchLimit: prefetchLimit, knowsFiles: bKnowsFiles)
        addTeardownBlock { @MainActor in [a, b].forEach { $0.stop() } }
        try a.meet(b)
        try b.meet(a)
        a.start()
        b.start()
        let ready = await until(8) { a.isReady(with: b) && b.isReady(with: a) }
        XCTAssertTrue(ready, "两台互相连上并同步过")
        return (a, b)
    }

    private func makeFile(_ name: String, _ text: String = "正文") throws -> URL {
        let file = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        return file
    }

    /// A 上拖着东西顶到右边、推过去，到系统认了接东西的面板为止。
    private func carry(from a: Mac, to b: Mac, types: [String] = fileTypes) async throws -> FakeDropCatcher {
        a.dragToEdge(types)
        let asked = await until { a.system.catchers.count == 1 }
        XCTAssertTrue(asked, "B 答应了，A 放好面板")
        return try XCTUnwrap(a.system.catchers.last)
    }

    // MARK: - 过去

    func test_files_pushed_past_the_edge_continue_on_the_other_mac_and_land_where_released() async throws {
        let (a, b) = try await makePair()
        let file = try makeFile("报告.txt")
        let catcher = try await carry(from: a, to: b)
        XCTAssertNil(a.system.tap, "系统认了面板之前，键鼠还是本机的")
        XCTAssertEqual(b.stages.count, 1)
        XCTAssertTrue(a.injections.types.isEmpty)

        catcher.send(.entered)
        XCTAssertTrue(catcher.isArmed)
        XCTAssertEqual(a.injections.types, [.leftMouseUp], "替用户在本机松一下，拖放于是落进面板")
        let tap = try XCTUnwrap(a.system.tap)
        XCTAssertTrue(tap.isCapturing && tap.holdsLeft)
        let pressed = await until { b.injections.types == [.leftMouseDown] }
        XCTAssertTrue(pressed, "左键在 B 上接着按住")
        let stage = b.stages[0]
        XCTAssertEqual(stage.point.map { b.injections.events[0].location.distance(to: $0) < 1 }, true, "按在 B 准备好的那块上")
        stage.send(.pressed)
        catcher.drop(.files([file], failed: 0))
        XCTAssertTrue(a.system.isCursorHidden)
        let began = await until { stage.items != nil }
        XCTAssertTrue(began)
        // 小文件趁拖着就取好了：给的是真的文件，哪个 App 都认。
        let landed = try XCTUnwrap(stage.fileURLs.first)
        XCTAssertEqual(landed.lastPathComponent, "报告.txt")
        XCTAssertEqual(try String(contentsOf: landed, encoding: .utf8), "正文")

        // 指针接着走；松手由 B 放下，之后键鼠照旧在 B 上。
        for _ in 0..<50 { tap.emit(Event(kind: .move, deltaX: 4)) }
        tap.emit(Event(kind: .button, down: false))
        let released = await until { b.injections.types.last == .leftMouseUp }
        XCTAssertTrue(released)
        XCTAssertEqual(b.injections.events.last!.location.x - b.injections.events[0].location.x, 200, accuracy: 1)
        XCTAssertFalse(b.injections.keyCodes.contains(0x35))
        stage.ended?(true)
        XCTAssertTrue(tap.isCapturing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: landed.path), "放下之后 App 才来读，不能删")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    /// 大的来不及先取：给「放下时才取」的，放下后带进度地传。
    func test_big_files_are_promised_and_fetched_after_the_drop() async throws {
        let (a, b) = try await makePair(prefetchLimit: 1_000)
        let big = try makeFile("大.bin", String(repeating: "x", count: 2_000_000))
        let catcher = try await carry(from: a, to: b)
        catcher.send(.entered)
        _ = await until { b.injections.types == [.leftMouseDown] }
        b.stages[0].send(.pressed)
        catcher.drop(.files([big], failed: 0))
        let began = await until { b.stages[0].items != nil }
        XCTAssertTrue(began)
        let promise = try XCTUnwrap(b.stages[0].items?.first?.writer as? RemoteSharePromiseProvider)
        XCTAssertTrue(promise.writableTypes(for: NSPasteboard(name: .drag)).contains(SharePasteboard.marker))
        b.stages[0].ended?(true)
        // 正开着的远程桌面窗口这时关了：和这次拖放没关系。
        let connection = try XCTUnwrap(a.server.connections.values.first)
        connection.endShare(keepsIncoming: true)
        let target = folder.appendingPathComponent("落地.bin")
        let error: Error? = await withCheckedContinuation { done in
            promise.filePromiseProvider(promise, writePromiseTo: target) { done.resume(returning: $0) }
        }
        XCTAssertNil(error)
        XCTAssertEqual(try Data(contentsOf: target).count, 2_000_000)
    }

    func test_images_dragged_without_a_file_cross_as_a_file() async throws {
        let (a, b) = try await makePair()
        a.allowsFiles = false
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        let catcher = try await carry(from: a, to: b, types: ["public.png"])
        catcher.send(.entered)
        _ = await until { b.injections.types == [.leftMouseDown] }
        b.stages[0].send(.pressed)
        catcher.drop(.image(type: "public.png", data: png))
        let began = await until { b.stages[0].items != nil }
        XCTAssertTrue(began, "图不受文件访问的开关管")
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(b.stages[0].fileURLs.first)), png)
    }

    // MARK: - 认得出是不是在拖文件

    func test_only_a_file_drag_pushed_hard_enough_starts_anything() async throws {
        let (a, b) = try await makePair()
        // 框选、按着空白拖：拖放剪贴板没换。
        a.dragToEdge([], startsDrag: false)
        // 拖着选中的文字、从 B 拖过来还没放的。
        a.dragToEdge(["public.utf8-plain-text"])
        a.dragToEdge(Self.fileTypes + [SharePasteboard.marker.rawValue])
        // 在屏幕边上放东西时蹭到了边。
        a.dragToEdge(Self.fileTypes, push: 8)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(a.system.catchers.isEmpty)
        XCTAssertTrue(b.stages.isEmpty)
        XCTAssertNil(a.system.tap)

        // 拖窗口照旧走它自己的路。
        a.system.addWindow(9)
        a.system.drag(9, on: a.server.screenBridge)
        let parked = await until { a.system.parked == [9] }
        XCTAssertTrue(parked)
        XCTAssertTrue(a.system.catchers.isEmpty)
    }

    func test_a_mac_that_does_not_know_about_files_is_left_alone() async throws {
        let (a, b) = try await makePair(bKnowsFiles: false)
        a.dragToEdge(Self.fileTypes)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(a.system.catchers.isEmpty)
        XCTAssertTrue(b.injections.warps.isEmpty)
    }

    func test_the_file_switch_of_this_mac_is_respected_and_explained_once() async throws {
        let (a, b) = try await makePair()
        a.allowsFiles = false
        a.dragToEdge(Self.fileTypes)
        a.dragToEdge(Self.fileTypes)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(a.system.catchers.isEmpty)
        XCTAssertTrue(b.stages.isEmpty)
        XCTAssertEqual(a.system.notices, ["文件关着"])
    }

    // MARK: - 半路变卦

    /// 没确认系统认了面板就松手，东西会掉在屏幕边上随便什么地方（桌面、别的窗口）：宁可不过去。
    func test_without_the_panel_becoming_the_target_nothing_is_released_or_captured() async throws {
        let (a, b) = try await makePair(dropDeadline: .milliseconds(150))
        let catcher = try await carry(from: a, to: b)
        let gaveUp = await until { catcher.isCancelled }
        XCTAssertTrue(gaveUp)
        XCTAssertTrue(a.injections.types.isEmpty)
        XCTAssertNil(a.system.tap)
        let cleaned = await until { b.stages[0].isDismissed }
        XCTAssertTrue(cleaned)
        catcher.send(.entered)
        XCTAssertTrue(a.injections.types.isEmpty, "晚到的不算")
    }

    func test_letting_go_before_it_crosses_drops_on_this_mac_as_usual() async throws {
        let (a, b) = try await makePair()
        let catcher = try await carry(from: a, to: b)
        a.release()
        XCTAssertTrue(catcher.isCancelled)
        XCTAssertFalse(catcher.isArmed)
        XCTAssertTrue(a.injections.types.isEmpty)
        let cleaned = await until { b.stages[0].isDismissed }
        XCTAssertTrue(cleaned)
    }

    func test_pushing_back_cancels_both_sides_and_releases_everything() async throws {
        let (a, b) = try await makePair()
        let (stage, tap, landed) = try await crossed(a, b)
        tap.emit(Event(kind: .move, deltaX: -60))
        let back = await until { !tap.isCapturing && a.system.followsMouse && !a.system.isCursorHidden && b.injections.types.last == .leftMouseUp }
        XCTAssertTrue(back)
        try assertCancelled(b, stage)
        let deleted = await until { !FileManager.default.fileExists(atPath: landed.path) }
        XCTAssertTrue(deleted, "没放下的不留着")
        XCTAssertGreaterThan(try XCTUnwrap(a.system.warps.last).x, 1400)
    }

    func test_lock_link_loss_and_local_takeover_cancel_instead_of_dropping() async throws {
        for cause in ["断线", "锁屏", "本机有人动了键鼠"] {
            let (a, b) = try await makePair()
            let (stage, tap, _) = try await crossed(a, b)
            switch cause {
            case "断线": a.server.stop()
            case "锁屏": b.system.goAway()
            default: b.hub.endPointerDrive()
            }
            let released = await until { b.injections.types.last == .leftMouseUp && !tap.isCapturing }
            XCTAssertTrue(released, cause)
            try assertCancelled(b, stage, cause)
            let free = await until { a.system.followsMouse && !a.system.isCursorHidden }
            XCTAssertTrue(free, cause)
            [a, b].forEach { $0.stop() }
        }
    }

    /// 用户在对面按 Esc：B 上的拖放自己取消，键鼠还在 B 上，内容不留。
    func test_escape_on_the_other_side_ends_only_the_drag() async throws {
        let (a, b) = try await makePair()
        let (stage, tap, landed) = try await crossed(a, b)
        tap.emit(Event(kind: .key, down: true, keyCode: 0x35))
        let arrived = await until { b.injections.keyCodes == [0x35] }
        XCTAssertTrue(arrived)
        stage.ended?(false)
        let deleted = await until { !FileManager.default.fileExists(atPath: landed.path) }
        XCTAssertTrue(deleted)
        XCTAssertTrue(tap.isCapturing)
    }

    func test_letting_go_before_the_contents_arrive_says_so() async throws {
        let (a, b) = try await makePair()
        let catcher = try await carry(from: a, to: b)
        catcher.send(.entered)
        _ = await until { b.injections.types == [.leftMouseDown] }
        b.stages[0].send(.pressed)
        catcher.send(.taken)
        b.stages[0].send(.released)
        XCTAssertEqual(b.status.rows.last?.title, "内容还没准备好就松手了，没有放下，请再拖一次")
        catcher.send(.content(.files([try makeFile("晚.txt")], failed: 0)))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(b.stages[0].items)
    }

    func test_contents_that_cannot_be_read_bring_the_pointer_back() async throws {
        let (a, b) = try await makePair()
        let catcher = try await carry(from: a, to: b)
        catcher.send(.entered)
        let tap = try XCTUnwrap(a.system.tap)
        catcher.drop(.files([folder.appendingPathComponent("没有了.txt")], failed: 0))
        let back = await until { !tap.isCapturing && b.stages[0].isDismissed }
        XCTAssertTrue(back)
        XCTAssertEqual(a.system.notices.count, 1)
    }

    // MARK: - 拖回来

    /// A 的键鼠在 B 上，抓起 B 的文件推回 A：键鼠回到 A，左键一直按着，内容从 B 取。
    func test_files_of_the_other_mac_can_be_dragged_back_with_the_same_mouse() async throws {
        let (a, b) = try await makePair()
        a.system.pointer = CGPoint(x: 1511.5, y: 400)
        a.server.screenBridge.pointerMoved(to: a.system.pointer, delta: CGPoint(x: 6, y: 0))
        let relaying = await until { a.system.tap?.isCapturing == true }
        XCTAssertTrue(relaying)
        let tap = try XCTUnwrap(a.system.tap)
        tap.emit(Event(kind: .button, down: true))
        _ = await until { b.injections.types == [.leftMouseDown] }

        b.dragToEdge(Self.fileTypes)
        let ready = await until { b.system.catchers.count == 1 && a.stages.count == 1 }
        XCTAssertTrue(ready)
        XCTAssertTrue(tap.isCapturing)
        let file = try makeFile("B 的.txt", "来自 B")
        let catcher = b.system.catchers[0]
        catcher.send(.entered)
        XCTAssertEqual(b.injections.types.last, .leftMouseUp)
        XCTAssertFalse(b.injections.keyCodes.contains(0x35))
        b.server.screenBridge.pointerReleased()
        catcher.drop(.files([file], failed: 0))
        let home = await until { !tap.isCapturing && a.injections.types == [.leftMouseDown] }
        XCTAssertTrue(home, "键鼠收回 A，左键接着按住")
        XCTAssertTrue(a.system.followsMouse && !a.system.isCursorHidden)
        XCTAssertLessThan(a.injections.events[0].location.distance(to: try XCTUnwrap(a.stages[0].point)), 32, "按在准备好的那块上")
        a.stages[0].send(.pressed)
        let began = await until { a.stages[0].items != nil }
        XCTAssertTrue(began)
        XCTAssertEqual(try String(contentsOf: try XCTUnwrap(a.stages[0].fileURLs.first), encoding: .utf8), "来自 B")
        a.stages[0].ended?(true)
    }

    func test_a_drag_back_is_refused_when_the_hand_is_off_or_the_mouse_was_never_there() async throws {
        let (a, b) = try await makePair()
        // B 自己说要送回来，A 的键鼠根本没借出去。
        let connection = try XCTUnwrap(b.server.connections.values.first)
        connection.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: 0, phase: .fileReturnStart, projectedFrame: .zero, sequence: 0, cursorOnPeer: CGPoint(x: 700, y: 300), relaySession: 5))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(a.stages.isEmpty)
        XCTAssertTrue(a.injections.types.isEmpty)
    }

    // MARK: - 零件

    func test_receiver_lets_a_file_drag_roam_and_leave_but_keeps_a_window_drag_in() {
        for carries in [true, false] {
            var exits = 0
            let points = Points()
            let receiver = RemoteScreenBridgePointerReceiver(
                session: 1, geometry: .init(seamEdge: .left, seamFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                                            peerSize: CGSize(width: 1000, height: 800), alignmentOffset: 0,
                                            screens: [CGRect(x: 0, y: 0, width: 1000, height: 800), CGRect(x: 1000, y: 0, width: 1000, height: 800)]),
                cursor: CGPoint(x: 990, y: 400), carriesFiles: carries,
                inject: { payload, _ in points.add(RemoteScreenBridgeRelayWire.decodeInjection(payload)!.point) }, onExit: { _ in points.exit() })
            var sequence: UInt32 = 0
            func send(_ event: Event) {
                sequence += 1
                receiver.receive(RemoteScreenBridgeRelayWire.encode(.init(session: 1, sequence: sequence, event: event)))
            }
            send(Event(kind: .button, down: true))
            send(Event(kind: .move, deltaX: 300))
            XCTAssertEqual(points.last.x > 1000, carries)
            send(Event(kind: .move, deltaX: -1_500))
            exits = points.exits
            XCTAssertEqual(exits, carries ? 1 : 0)
        }
    }

    func test_cancelling_a_drag_presses_escape_before_letting_go() {
        let log = InjectionLog(), injector = log.makeInjector()
        _ = injector.begin(at: .zero)
        injector.deliver(RemoteScreenBridgeRelayWire.encodeInjection(point: .zero, event: Event(kind: .button, down: true)))
        injector.end(cancelsDrag: true)
        XCTAssertEqual(log.types, [.leftMouseDown, .keyDown, .keyUp, .leftMouseUp])
        // 已经松开了：没什么可取消的，别凭空按 Esc。
        _ = injector.begin(at: .zero)
        injector.end(cancelsDrag: true)
        XCTAssertEqual(log.types.count, 4)
    }

    func test_a_button_held_since_before_belongs_to_the_other_mac_when_released() throws {
        let events = Points()
        let tap = RemoteScreenBridgeEventTap(onEvent: { if $0.kind == .button, !$0.down { events.exit() } }, onEscape: {})
        let up = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: .zero, mouseButton: .left))
        XCTAssertFalse(tap.captures(.leftMouseUp, up), "平常：接管前按下的，松开归本机")
        tap.holdLeftButton()
        XCTAssertTrue(tap.captures(.leftMouseUp, up))
        XCTAssertEqual(events.exits, 1)
    }

    func test_the_panel_takes_only_the_release_we_made() throws {
        var events: [String] = []
        let view = RemoteScreenBridgeDropCatcher.DropView { event in
            switch event {
            case .entered: events.append("entered")
            case .taken: events.append("taken")
            case .content(.files(let urls, _)?): events.append(urls[0].lastPathComponent)
            case .content: events.append("其它")
            }
        }
        let info = FakeDrag()
        defer { info.draggingPasteboard.releaseGlobally() }
        info.draggingPasteboard.writeObjects([try makeFile("接.txt") as NSURL])
        info.draggingSourceOperationMask = .move
        XCTAssertEqual(view.draggingEntered(info), [], "只许挪走的不接")
        info.draggingSourceOperationMask = [.copy, .move]
        XCTAssertEqual(view.draggingEntered(info), .copy)
        XCTAssertEqual(view.draggingUpdated(info), .copy)
        XCTAssertFalse(view.performDragOperation(info), "用户自己松的手：弹回原处")
        view.isArmed = true
        XCTAssertTrue(view.performDragOperation(info))
        XCTAssertEqual(events, ["entered", "taken", "接.txt"])
        XCTAssertEqual(RemoteBridgePanel.frame(at: CGPoint(x: 100, y: 50), side: 20, primaryHeight: 800), NSRect(x: 90, y: 740, width: 20, height: 20))
    }

    // MARK: - 辅助

    /// 过去了、B 上的拖放也起了。
    private func crossed(_ a: Mac, _ b: Mac) async throws -> (FakeDragStage, FakeRelayTap, URL) {
        let catcher = try await carry(from: a, to: b)
        catcher.send(.entered)
        _ = await until { b.injections.types == [.leftMouseDown] }
        // B 的监视看见了注入的那一下按下，随后系统起了拖放。
        b.server.screenBridge.pointerPressed(at: b.injections.events[0].location)
        b.stages[0].send(.pressed)
        catcher.drop(.files([try makeFile("过.txt")], failed: 0))
        let began = await until { b.stages[0].items != nil }
        XCTAssertTrue(began)
        b.system.dragChange += 1
        return (b.stages[0], try XCTUnwrap(a.system.tap), try XCTUnwrap(b.stages[0].fileURLs.first))
    }

    /// 先取消再松开，松在哪儿都不算放下。
    private func assertCancelled(_ b: Mac, _ stage: FakeDragStage, _ message: String = "") throws {
        XCTAssertEqual(stage.allows?(), false, message)
        XCTAssertTrue(stage.isDismissed, message)
        XCTAssertEqual(b.injections.types.suffix(3), [.keyDown, .keyUp, .leftMouseUp], message)
        XCTAssertEqual(b.injections.keyCodes, [0x35, 0x35], message)
    }

    private func until(_ timeout: TimeInterval = 4, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

private nonisolated final class Points: @unchecked Sendable {
    private let lock = NSLock()
    private var points: [CGPoint] = [], count = 0
    var last: CGPoint { lock.withLock { points.last ?? .zero } }
    var exits: Int { lock.withLock { count } }
    func add(_ point: CGPoint) { lock.withLock { points.append(point) } }
    func exit() { lock.withLock { count += 1 } }
}

private extension InjectionLog {
    var keyCodes: [Int64] {
        events.filter { $0.type == .keyDown || $0.type == .keyUp }.map { $0.getIntegerValueField(.keyboardEventKeycode) }
    }
}

private extension CGPoint {
    func distance(to other: CGPoint) -> CGFloat { hypot(x - other.x, y - other.y) }
}

/// 起拖放的假面板。
@MainActor
private final class FakeDragStage: RemoteBridgeDragStaging {
    private(set) var point: CGPoint?
    private(set) var items: [(writer: any NSPasteboardWriting, icon: NSImage)]?
    private(set) var allows: (@MainActor () -> Bool)?
    private(set) var ended: (@MainActor (Bool) -> Void)?
    private(set) var isDismissed = false
    private var onEvent: (@MainActor (RemoteBridgeStageEvent) -> Void)?

    var fileURLs: [URL] {
        (items ?? []).compactMap { ($0.writer as? NSPasteboardItem)?.string(forType: .fileURL).flatMap(URL.init(string:)) }
    }
    func send(_ event: RemoteBridgeStageEvent) { onEvent?(event) }
    func present(at point: CGPoint, onEvent: @escaping @MainActor (RemoteBridgeStageEvent) -> Void) {
        self.point = point
        self.onEvent = onEvent
    }
    func begin(_ items: [(writer: any NSPasteboardWriting, icon: NSImage)], allows: @escaping @MainActor () -> Bool,
               ended: @escaping @MainActor (Bool) -> Void) -> Bool {
        (self.items, self.allows, self.ended) = (items, allows, ended)
        return true
    }
    func dismiss() { isDismissed = true }
}

/// 一台完整的 Mac。
@MainActor
private final class Mac {
    let id = UUID()
    let system = FakeBridgeSystem()
    let injections = InjectionLog()
    let desktop = FakeDesktopMac()
    let status = RemoteShareStatus()
    let board: NSPasteboard
    var allowsFiles = true
    private(set) var stages: [FakeDragStage] = []
    private(set) var server: RemoteHostServer!
    private(set) var hub: RemoteWindowProxyHub!
    private let peerEdge: RemoteScreenEdge
    private let folder: URL
    private let prefetchLimit: Int64
    private var coordinator: RemoteScreenBridgeCoordinator!
    private let store: RemoteScreenBridgeStore
    private let directory: RemoteMacDirectory
    private let hostKeys = RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage())
    private let keys = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
    private let suite = "com.uozi.uTerm.tests.fileDrag.\(UUID().uuidString)"
    private weak var peer: Mac?

    init(_ name: String, peerEdge: RemoteScreenEdge, _ folder: URL, prefetchLimit: Int64, knowsFiles: Bool = true, dropDeadline: Duration = .seconds(5)) async throws {
        system.dropDeadline = dropDeadline
        self.peerEdge = peerEdge
        self.folder = folder.appendingPathComponent(name)
        self.prefetchLimit = prefetchLimit
        board = NSPasteboard(name: NSPasteboard.Name("file-drag-\(UUID().uuidString)"))
        let defaults = UserDefaults(suiteName: suite)!
        store = RemoteScreenBridgeStore(defaults: defaults, localID: id)
        directory = RemoteMacDirectory(identity: keys, defaults: defaults, adoptsRelayAsDefault: false)
        var environment = desktop.environment()
        environment.shareBoard = NullBoard()
        server = RemoteHostServer(registry: TerminalSessionRegistry(), identity: hostKeys, localName: name, localID: id, advertises: false,
                                  localFeatures: RemoteConstants.localFeatures.filter { knowsFiles || $0 != RemoteFeature.screenBridgeFiles },
                                  desktopEnvironment: environment)
        server.fileAccess = RemoteFileAccess(refusal: { [weak self] _ in
            self?.allowsFiles == false ? RemoteFileError(.disabled, "文件关着") : nil
        }, perform: { RemoteFileCodec.packReply(.failure(RemoteFileCodec.requestID(of: $0) ?? UUID(), RemoteFileError(.notFound, "none")), compress: false) })
        server.screenBridgeSystem = system.system()
        server.screenBridgeInjector = injections.makeInjector()
        hub = RemoteWindowProxyHub(bridge: RemoteWindowProxyBridge(
            store: { [store] in store }, screens: { [system] in system.screens }, server: { [weak self] in self?.server },
            spawnProxy: { _, _, _ in throw CocoaError(.featureUnsupported) },
            makeDragStage: { [weak self] in
                let stage = FakeDragStage()
                self?.stages.append(stage)
                return stage
            }))
        coordinator = RemoteScreenBridgeCoordinator(store: store, hub: hub, screens: { [system] in system.screens }, pasteboard: board)
        server.start()
        for _ in 0..<500 where server.port == nil { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// 记下对方，对方也记下这台。
    func meet(_ other: Mac) throws {
        peer = other
        try other.server.trust(RemotePeer(id: id, name: server.localName, publicKey: try keys.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        try keys.trust(RemotePeer(id: other.id, name: other.server.localName,
                                  publicKey: try other.hostKeys.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        store.setConfig(.init(peerEdge: peerEdge, updatedAtMillis: 1000), for: other.id.uuidString)
        directory.setDiscovered([other.id: (other.server.localName, .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: other.server.port!)!))])
    }

    var client: RemoteMacClient? { peer.flatMap { directory.existingClient(macID: $0.id.uuidString) } }

    func start() {
        coordinator.start(directory: directory, server: server)
        // 连接还没拨：换成这台自己的设备号，提示也不往真的屏幕上弹。
        guard let client else { return XCTFail("没有建连接") }
        client.localDeviceOverride = (id, server.localName)
        client.localFeatures = server.localFeatures
        _ = RemoteShareController(client: client, board: NullBoard(), pasteboard: board, folder: folder, status: status, prefetchLimit: prefetchLimit)
    }

    func isReady(with other: Mac) -> Bool {
        client?.state == .connected
            && server.connections.values.contains { $0.peerID == other.id && $0.hasScreenBridgeSync && $0.screenBridgeAcceptsPointer }
            && server.screenBridge.configs[other.id.uuidString]?.peerEdge == peerEdge
    }

    /// 像用户那样按住、拖到挨着对方的那条边、再往外推。`startsDrag`：系统起了一次拖放（拖窗口、框选时不会）。
    func dragToEdge(_ types: [String], push: CGFloat = 40, startsDrag: Bool = true) {
        let controller = server.screenBridge
        system.pointer = CGPoint(x: 700, y: 400)
        system.leftButtonDown = true
        controller.pointerPressed(at: system.pointer)
        if startsDrag {
            system.dragChange += 1
            system.dragTypes = types
        }
        let isRight = peerEdge == .right
        system.pointer = CGPoint(x: isRight ? 1511.5 : 0.5, y: 400)
        controller.pointerDragged(to: system.pointer, delta: CGPoint(x: isRight ? 6 : -6, y: 0))
        controller.pointerDragged(to: system.pointer, delta: CGPoint(x: (isRight ? 1 : -1) * (push - 6), y: 0))
    }

    func release() {
        system.leftButtonDown = false
        server.screenBridge.pointerReleased()
    }

    func stop() {
        coordinator.stop()
        hub.closeAll()
        server.stop()
        board.releaseGlobally()
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

@MainActor
private final class NullBoard: RemoteShareBoard {
    func promise(_ offer: RemoteShareOffer, provide: @escaping @MainActor () async -> [URL]?, finished: @escaping @MainActor (Bool) -> Void) {}
    func withdraw(_ token: UUID) {}
    func put(_ items: [RemoteShareItem], files: [URL], token: UUID) {}
    func put(_ contents: RemoteClipboardContents, token: UUID) {}
    var changeCount: Int { 0 }
    var types: [String] { [] }
}

@MainActor
private final class FakeDrag: NSObject, @MainActor NSDraggingInfo {
    let draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("file-drag-info-\(UUID().uuidString)"))
    var draggingSourceOperationMask: NSDragOperation = .copy
    override init() {
        super.init()
        draggingPasteboard.clearContents()
    }
    var draggingLocation: NSPoint { .zero }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
