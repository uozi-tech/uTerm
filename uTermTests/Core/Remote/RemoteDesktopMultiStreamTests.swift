import CoreGraphics
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 同一条远控连接上的多路并发窗口流（Phase 1 单 Mac 多独立远程窗口）。
@MainActor
final class RemoteDesktopMultiStreamTests: XCTestCase {

    func test_window_id_distinguishes_fullscreen_and_standalone_windows() throws {
        let full = RemoteDesktopWindowID(macID: "mac-1")
        let win42 = RemoteDesktopWindowID(macID: "mac-1", windowID: 42)
        let win43 = RemoteDesktopWindowID(macID: "mac-1", windowID: 43)
        let virt = RemoteDesktopWindowID(macID: "mac-1", virtualDisplay: true)
        XCTAssertNil(full.windowID)
        XCTAssertFalse(full.virtualDisplay)
        XCTAssertTrue(virt.virtualDisplay)
        XCTAssertNotEqual(full, win42)
        XCTAssertNotEqual(win42, win43)
        XCTAssertNotEqual(full, virt)
        XCTAssertEqual(win42, RemoteDesktopWindowID(macID: "mac-1", windowID: 42))

        // 老版本持久化的 JSON 不含 virtualDisplay 字段，必须向后兼容解码为 false。
        let legacyJSON = Data(#"{"macID":"mac-1","windowID":42}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(RemoteDesktopWindowID.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy, win42)
        XCTAssertFalse(decodedLegacy.virtualDisplay)

        // 独立虚拟屏可完整往返编码解码。
        let encodedVirt = try JSONEncoder().encode(virt)
        XCTAssertEqual(try JSONDecoder().decode(RemoteDesktopWindowID.self, from: encodedVirt), virt)
    }

    func test_extended_virtual_display_target_size_matches_retina_controller() {
        let mbp14 = RemoteExtendedVirtualDisplay.targetSize(viewerPixels: (3024, 1964), pointScale: 2.0)
        XCTAssertEqual(mbp14.width, 1512)
        XCTAssertEqual(mbp14.height, 982)
        XCTAssertEqual(mbp14.pixelWidth, 3024)
        XCTAssertEqual(mbp14.pixelHeight, 1964)

        // 奇数点自动偶对齐且不低于下限。
        let odd = RemoteExtendedVirtualDisplay.targetSize(viewerPixels: (2562, 1602), pointScale: 2.0)
        XCTAssertEqual(odd.width % 2, 0)
        XCTAssertEqual(odd.height % 2, 0)
    }

    func test_virtual_display_stream_acquires_coexists_and_releases_owner() async throws {
        let mac = FakeDesktopMac()
        var env = mac.environment()
        let virtualID: CGDirectDisplayID = 9903
        var extraDisplays: [CGDirectDisplayID: RemoteDesktopDisplay] = [:]
        var acquiredOwners: [UUID] = []
        var releasedOwners: [UUID] = []
        env.acquireVirtualDisplay = { owner, pixels, scale, _ in
            acquiredOwners.append(owner)
            let sz = RemoteExtendedVirtualDisplay.targetSize(viewerPixels: pixels, pointScale: scale)
            extraDisplays[virtualID] = RemoteDesktopDisplay(
                id: virtualID,
                bounds: CGRect(x: 2560, y: 0, width: CGFloat(sz.width), height: CGFloat(sz.height)),
                pixelWidth: sz.pixelWidth,
                pixelHeight: sz.pixelHeight)
            return virtualID
        }
        env.releaseVirtualDisplay = { owner in
            releasedOwners.append(owner)
        }
        let baseDisplay = env.display
        env.display = { requested in
            if let requested, let extra = extraDisplays[requested] { return extra }
            return baseDisplay(requested)
        }

        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: env)
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)
        defer { server.stop() }

        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "测试 Mac",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: phoneIdentity)
        defer { client.disconnect() }
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        XCTAssertTrue(client.supportsDesktopVirtualDisplay)

        let physical = RemoteDesktopSession(client: client, maxWidth: 1920, maxHeight: 1200)
        let virtual = RemoteDesktopSession(client: client, maxWidth: 3024, maxHeight: 1964,
                                           pointScale: 2.0, maxFrameRate: 120,
                                           virtualDisplay: true, autoRestoreAudio: false)
        defer { physical.stop(); virtual.stop() }

        await physical.start()
        await virtual.start()
        XCTAssertEqual(physical.state, .streaming)
        XCTAssertEqual(virtual.state, .streaming)
        XCTAssertFalse(physical.isVirtualDisplay)
        XCTAssertTrue(virtual.isVirtualDisplay)
        XCTAssertEqual(virtual.info?.displayID, virtualID)
        XCTAssertEqual(acquiredOwners.count, 1)

        // 关闭虚拟扩展屏窗口应释放对应 owner，且物理屏流保持不受影响。
        virtual.stop()
        let released = await waitUntil { releasedOwners.count == 1 }
        XCTAssertTrue(released)
        XCTAssertEqual(releasedOwners, acquiredOwners)
        XCTAssertEqual(physical.state, .streaming)
    }

    func test_opening_same_window_or_virtual_display_twice_notifies_old_session_instead_of_freezing() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop(); client.disconnect() }
        mac.windows = [
            (id: 42, app: "Xcode", title: "uTerm.xcodeproj", bounds: CGRect(x: 100, y: 80, width: 960, height: 640)),
        ]

        let first = RemoteDesktopSession(client: client, maxWidth: 1600, maxHeight: 1000,
                                         windowID: 42, windowIndependentInput: true, autoRestoreAudio: false)
        let second = RemoteDesktopSession(client: client, maxWidth: 1600, maxHeight: 1000,
                                          windowID: 42, windowIndependentInput: true, autoRestoreAudio: false)
        defer { first.stop(); second.stop() }

        await first.start()
        XCTAssertEqual(first.state, .streaming)

        // 另一扇窗口重复打开同一个 windowID=42：旧窗口必须收到 `.ended` 通知，不能静默停在 `.streaming` 假死。
        await second.start()
        XCTAssertEqual(second.state, .streaming)
        let oldNotified = await waitUntil {
            if case .ended = first.state { return true }
            return false
        }
        XCTAssertTrue(oldNotified, "重复打开同一窗口时，旧窗口应收到关闭通知而非静默假死")
    }

    func test_streams_two_independent_windows_concurrently_on_same_connection() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop(); client.disconnect() }
        mac.windows = [
            (id: 42, app: "Xcode", title: "uTerm.xcodeproj", bounds: CGRect(x: 100, y: 80, width: 960, height: 640)),
            (id: 43, app: "Terminal", title: "zsh — build", bounds: CGRect(x: 300, y: 120, width: 800, height: 500)),
        ]
        XCTAssertTrue(client.supportsDesktopMultiStream)
        XCTAssertNotNil(client.activeInterfaceName)

        let win1 = RemoteDesktopSession(client: client, maxWidth: 1920, maxHeight: 1280,
                                        windowID: 42, windowIndependentInput: true, autoRestoreAudio: false)
        let win2 = RemoteDesktopSession(client: client, maxWidth: 1600, maxHeight: 1000,
                                        windowID: 43, windowIndependentInput: true, autoRestoreAudio: false)
        defer { win1.stop(); win2.stop() }

        await win1.start()
        XCTAssertEqual(win1.state, .streaming)
        XCTAssertEqual(win1.info?.windowID, 42)
        XCTAssertEqual(win1.info?.windowTitle, "uTerm.xcodeproj")

        await win2.start()
        XCTAssertEqual(win2.state, .streaming)
        XCTAssertEqual(win2.info?.windowID, 43)
        XCTAssertEqual(win2.info?.windowTitle, "zsh — build")
        // 开启第二个独立窗口不能挤掉第一个窗口。
        XCTAssertEqual(win1.state, .streaming)
        XCTAssertNotNil(server.desktopViewer)

        // 关掉第一个窗口后，第二个窗口照常推流，且服务端仍保持 desktopViewer（不提前撤虚拟屏）。
        win1.stop()
        let settled = await waitUntil { win1.state == .idle }
        XCTAssertTrue(settled)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(win2.state, .streaming)
        XCTAssertNotNil(server.desktopViewer)

        // 关掉最后一个窗口后，服务端释放 desktopViewer。
        win2.stop()
        let released = await waitUntil { server.desktopViewer == nil }
        XCTAssertTrue(released)
    }

    func test_fullscreen_and_standalone_window_coexist_and_end_desktop_stops_both() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop(); client.disconnect() }
        mac.windows = [
            (id: 77, app: "Safari", title: "Apple", bounds: CGRect(x: 50, y: 50, width: 1000, height: 700)),
        ]

        let full = RemoteDesktopSession(client: client, maxWidth: 1920, maxHeight: 1200)
        let win = RemoteDesktopSession(client: client, maxWidth: 1600, maxHeight: 1000,
                                       windowID: 77, windowIndependentInput: true, autoRestoreAudio: false)
        defer { full.stop(); win.stop() }

        await full.start()
        await win.start()
        XCTAssertEqual(full.state, .streaming)
        XCTAssertEqual(win.state, .streaming)

        // Mac 侧点击「断开」应同时结束同一连接上的全部桌面流。
        server.endDesktop(reason: "已在 Mac 上断开")
        let bothEnded = await waitUntil {
            if case .ended = full.state, case .ended = win.state { return true }
            return false
        }
        XCTAssertTrue(bothEnded)
        XCTAssertNil(server.desktopViewer)
    }

    func test_second_controller_connection_evicts_all_streams_of_first_connection() async throws {
        let (server, mac, client1) = try await makeRig()
        defer { server.stop(); client1.disconnect() }
        mac.windows = [
            (id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 900, height: 600)),
            (id: 43, app: "Terminal", title: "B", bounds: CGRect(x: 100, y: 100, width: 800, height: 500)),
        ]

        let win1 = RemoteDesktopSession(client: client1, maxWidth: 1600, maxHeight: 1000,
                                        windowID: 42, autoRestoreAudio: false)
        let win2 = RemoteDesktopSession(client: client1, maxWidth: 1600, maxHeight: 1000,
                                        windowID: 43, autoRestoreAudio: false)
        defer { win1.stop(); win2.stop() }
        await win1.start()
        await win2.start()
        XCTAssertEqual(win1.state, .streaming)
        XCTAssertEqual(win2.state, .streaming)

        // 第二台已配对设备接入并开桌面流，应把第一台设备的两路窗口全部接管结束。
        let secondID = UUID()
        let secondIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: secondID, name: "第二台 Mac",
                                    publicKey: try secondIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client2 = RemoteMacClient(
            macName: "测试 Mac",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: secondIdentity)
        client2.localDeviceOverride = (secondID, "第二台 Mac")
        defer { client2.disconnect() }
        await client2.connect()
        XCTAssertEqual(client2.state, .connected)

        let takeOver = RemoteDesktopSession(client: client2, maxWidth: 1600, maxHeight: 1000)
        defer { takeOver.stop() }
        await takeOver.start()
        XCTAssertEqual(takeOver.state, .streaming)

        let evicted = await waitUntil {
            if case .ended = win1.state, case .ended = win2.state { return true }
            return false
        }
        XCTAssertTrue(evicted)
    }

    /// 换流（同一目标再开一次、或另一台设备接管）时屏幕一直有人在用：不能在中间报一次「没人看了」。
    /// 无头 Mac 会话中接上过真显示器时，一听到「没人看了」就立刻拆虚拟屏，而新流正建在那块屏上（9cc3790b6 之后）。
    func test_replacing_or_taking_over_a_stream_never_reports_displays_unused_in_between() async throws {
        let (server, mac, client1) = try await makeRig()
        defer { server.stop(); client1.disconnect() }

        let first = RemoteDesktopSession(client: client1, maxWidth: 1600, maxHeight: 1000, autoRestoreAudio: false)
        let replacement = RemoteDesktopSession(client: client1, maxWidth: 1920, maxHeight: 1200, autoRestoreAudio: false)
        defer { first.stop(); replacement.stop() }
        await first.start()
        XCTAssertEqual(first.state, .streaming)
        // 同一条连接再开一次整屏：替换掉前一路。
        await replacement.start()
        XCTAssertEqual(replacement.state, .streaming)
        XCTAssertFalse(mac.displayUse.contains(false), "同一目标换流时报了「没人看了」：\(mac.displayUse)")

        // 另一台设备接管。
        let secondID = UUID()
        let secondIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: secondID, name: "第二台 Mac",
                                    publicKey: try secondIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client2 = RemoteMacClient(
            macName: "测试 Mac",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: secondIdentity)
        client2.localDeviceOverride = (secondID, "第二台 Mac")
        defer { client2.disconnect() }
        await client2.connect()
        let takeOver = RemoteDesktopSession(client: client2, maxWidth: 1600, maxHeight: 1000, autoRestoreAudio: false)
        defer { takeOver.stop() }
        await takeOver.start()
        XCTAssertEqual(takeOver.state, .streaming)
        let evicted = await waitUntil {
            if case .ended = replacement.state { return true }
            return false
        }
        XCTAssertTrue(evicted)
        XCTAssertFalse(mac.displayUse.contains(false), "被别的设备接管时报了「没人看了」：\(mac.displayUse)")

        // 真没人看了才报。
        takeOver.stop()
        let released = await waitUntil { mac.displayUse.last == false }
        XCTAssertTrue(released)
    }

    /// Mac 上关掉远程桌面：窗口拓扑推送（窗口标题、App 名）跟着停，不能等主控端自己退订或断开。
    func test_turning_off_remote_desktop_stops_window_topology_push() async throws {
        final class FakeTopologyMonitor: RemoteDesktopWindowTopologyMonitoring {
            let emit: @MainActor (RemoteDesktopWindowTopologyUpdate) -> Void
            var started = false
            var stopped = false
            init(emit: @escaping @MainActor (RemoteDesktopWindowTopologyUpdate) -> Void) { self.emit = emit }
            func start() { started = true }
            func stop() { stopped = true }
        }
        let mac = FakeDesktopMac()
        var env = mac.environment()
        var monitors: [FakeTopologyMonitor] = []
        env.makeWindowTopologyMonitor = { _, onUpdate in
            let monitor = FakeTopologyMonitor(emit: onUpdate)
            monitors.append(monitor)
            return monitor
        }
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: env)
        server.start()
        defer { server.stop() }
        let serverReady = await waitUntil { server.port != nil }
        XCTAssertTrue(serverReady)
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "测试 Mac",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: identity)
        defer { client.disconnect() }
        await client.connect()
        var received: [RemoteDesktopWindowTopologyUpdate] = []
        client.onWindowTopologyUpdate = { received.append($0) }

        // 订阅后马上退订：被控端等授权查询回来时不该再建监控器，建了也得马上停。
        client.setWindowTopologySubscribed(true)
        client.setWindowTopologySubscribed(false)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(monitors.allSatisfy(\.stopped), "退订之后不该留着在跑的监控器")

        client.setWindowTopologySubscribed(true)
        let subscribed = await waitUntil { monitors.last?.started == true && monitors.last?.stopped == false }
        XCTAssertTrue(subscribed)
        let monitor = try XCTUnwrap(monitors.last)
        let update = RemoteDesktopWindowTopologyUpdate(windows: [], terminatedPIDs: nil, terminatedBundleIDs: nil, icons: nil)
        monitor.emit(update)
        let delivered = await waitUntil { received.count == 1 }
        XCTAssertTrue(delivered)

        mac.enabled = false
        server.endDesktop(reason: "Mac 上关闭了远程桌面")
        XCTAssertTrue(monitor.stopped, "关掉远程桌面，拓扑推送要停")
        monitor.emit(update)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(received.count, 1, "关掉远程桌面之后不该再往外送窗口拓扑")
    }

    func test_native_window_drag_policy_and_1to1_geometry() {
        let bounds = CGRect(x: 0, y: 0, width: 900, height: 640)
        // 左上角红绿灯区不拦截拖动
        XCTAssertFalse(RemoteNativeWindowDragPolicy.isTitlebarDragCandidate(point: CGPoint(x: 24, y: 14), bounds: bounds))
        // 标题栏空白区可触发拖动判定，内容区不拦截
        XCTAssertTrue(RemoteNativeWindowDragPolicy.isTitlebarDragCandidate(point: CGPoint(x: 260, y: 14), bounds: bounds))
        XCTAssertFalse(RemoteNativeWindowDragPolicy.isTitlebarDragCandidate(point: CGPoint(x: 260, y: 80), bounds: bounds))
        // ⌥ 拖移任意位置立即生效，普通 ⌘+⌥ 不误触
        XCTAssertTrue(RemoteNativeWindowDragPolicy.shouldImmediateDrag(modifiers: [.option]))
        XCTAssertFalse(RemoteNativeWindowDragPolicy.shouldImmediateDrag(modifiers: [.option, .command]))
        // 4pt 拖动阈值：点击不误判为拖动，拖超过 4pt 才进窗口拖动
        XCTAssertFalse(RemoteNativeWindowDragPolicy.exceededDragThreshold(from: CGPoint(x: 100, y: 14), to: CGPoint(x: 102, y: 15)))
        XCTAssertTrue(RemoteNativeWindowDragPolicy.exceededDragThreshold(from: CGPoint(x: 100, y: 14), to: CGPoint(x: 105, y: 14)))

        // 1:1 真实点数对齐：放得下时一像素不缩
        let exact = RemoteNativeWindowGeometry.localContentSize(
            remotePoints: CGSize(width: 900, height: 640),
            visibleScreen: CGSize(width: 2304, height: 1260))
        XCTAssertEqual(exact, CGSize(width: 900, height: 640))

        // 超过本机可见屏时等比收敛
        let clamped = RemoteNativeWindowGeometry.localContentSize(
            remotePoints: CGSize(width: 3000, height: 1500),
            visibleScreen: CGSize(width: 1500, height: 1000))
        XCTAssertEqual(clamped, CGSize(width: 1500, height: 750))

        // 改尺寸保持左上角锚定（maxY 不变）并夹在可见屏内
        let anchored = RemoteNativeWindowGeometry.frameKeepingTopLeft(
            currentFrame: CGRect(x: 200, y: 400, width: 900, height: 600),
            targetFrameSize: CGSize(width: 1100, height: 700),
            visibleScreen: CGRect(x: 0, y: 40, width: 2304, height: 1220))
        XCTAssertEqual(anchored.minX, 200)
        XCTAssertEqual(anchored.maxY, 1000)
        XCTAssertEqual(anchored.size, CGSize(width: 1100, height: 700))
    }

    func test_phase2_window_menu_mirror_end_to_end_and_modifiers() async throws {
        // AX 修饰键位掩码映射（0 = 仅 ⌘，bit0=⇧，bit1=⌥，bit2=⌃，bit3=无 ⌘）
        XCTAssertEqual(RemoteMenuBarSwitcher.modifierFlags(from: RemoteWindowMenuMirror.mapAXModifiers(0, hasKeyEquivalent: true)), [.command])
        XCTAssertEqual(RemoteMenuBarSwitcher.modifierFlags(from: RemoteWindowMenuMirror.mapAXModifiers(1, hasKeyEquivalent: true)), [.shift, .command])
        XCTAssertEqual(RemoteMenuBarSwitcher.modifierFlags(from: RemoteWindowMenuMirror.mapAXModifiers(2 | 8, hasKeyEquivalent: true)), [.option])
        XCTAssertEqual(RemoteMenuBarSwitcher.modifierFlags(from: RemoteWindowMenuMirror.mapAXModifiers(0, hasKeyEquivalent: false)), NSEvent.ModifierFlags())

        // 端到端菜单镜像（desktopMenuRequest 85 -> desktopMenuSnapshot 86 -> desktopMenuInvoke 87）
        let mac = FakeDesktopMac()
        mac.windows = [(id: 88, app: "Xcode", title: "uTerm.xcodeproj", bounds: CGRect(x: 0, y: 0, width: 1200, height: 800))]
        var env = mac.environment()
        env.windowOwner = { _ in (app: "Xcode", pid: 4242, iconPNG: Data([0x89, 0x50, 0x4E, 0x47])) }
        let invoked = LockedInvocations()
        env.readWindowMenu = { _, path in
            if let path, path == [2, 1] {
                return RemoteDesktopMenuSnapshot(appName: "Xcode", path: path, items: [
                    RemoteDesktopMenuItem(title: "Swift 文件…", path: [2, 1, 0], keyEquivalent: "n", modifiers: 8),
                ])
            }
            return RemoteDesktopMenuSnapshot(appName: "Xcode", path: nil, items: [
                RemoteDesktopMenuItem(title: "Xcode", path: [1], hasSubmenu: true, children: [
                    RemoteDesktopMenuItem(title: "设置…", path: [1, 0], keyEquivalent: ",", modifiers: 8),
                ]),
                RemoteDesktopMenuItem(title: "文件", path: [2], hasSubmenu: true, children: [
                    RemoteDesktopMenuItem(title: "新建", path: [2, 1], hasSubmenu: true),
                ]),
            ])
        }
        env.invokeWindowMenu = { windowID, path, title in
            invoked.record((windowID, path, title))
            return true
        }

        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: env)
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)

        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "测试 Mac",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: phoneIdentity)
        defer { client.disconnect() }
        await client.connect()
        XCTAssertTrue(client.supportsDesktopWindowMenu)

        let session = RemoteDesktopSession(client: client, maxWidth: 1600, maxHeight: 1000,
                                           windowID: 88, windowIndependentInput: true, autoRestoreAudio: false)
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(session.info?.appName, "Xcode")
        XCTAssertEqual(session.info?.appPID, 4242)
        XCTAssertNotNil(session.info?.appIconPNG)

        // 1. 拉取顶层菜单栏
        session.requestWindowMenu(path: nil)
        let gotTop = await waitUntil { session.menuSnapshot?.appName == "Xcode" }
        XCTAssertTrue(gotTop)
        let snap = try XCTUnwrap(session.menuSnapshot)
        let nsMenu = RemoteMenuBarSwitcher.shared.buildMainMenu(
            from: snap, macName: "Mac Studio",
            extraAppActions: [.init(title: "关闭投影窗口") {}])
        XCTAssertEqual(nsMenu.items.count, 2)
        XCTAssertEqual(nsMenu.items[0].title, "Xcode")
        XCTAssertEqual(nsMenu.items[1].title, "文件")

        // 2. 懒加载深层子菜单
        var lazySub: [RemoteDesktopMenuItem]?
        session.onMenuSubmenuUpdate = { path, items in
            if path == [2, 1] { lazySub = items }
        }
        session.requestWindowMenu(path: [2, 1])
        let gotSub = await waitUntil { lazySub?.first?.title == "Swift 文件…" }
        XCTAssertTrue(gotSub)

        // 3. 远程原地触发菜单项
        session.invokeWindowMenu(path: [1, 0], expectedTitle: "设置…")
        let gotInvoke = await waitUntil { invoked.count == 1 }
        XCTAssertTrue(gotInvoke)
        XCTAssertEqual(invoked.last?.0, 88)
        XCTAssertEqual(invoked.last?.1, [1, 0])
        XCTAssertEqual(invoked.last?.2, "设置…")
    }

    func test_phase3_window_proxy_wire_framing_over_socketpair() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }

        // 1. 零拷贝 20B IOSurface 帧头按 windowID 多路复用往返
        let surfHdr = WindowProxyWire.SurfaceFrameHeader(
            surfaceID: 123456, width: 4608, height: 2592,
            pixelFormat: kCVPixelFormatType_ARGB2101010LEPacked, generation: 99)
        XCTAssertTrue(WindowProxyWire.writeFrame(fd: fds[0], kind: .frameSurface, windowID: 4201, payload: surfHdr.encode()))
        let receivedSurf = try XCTUnwrap(WindowProxyWire.readFrame(fd: fds[1]))
        XCTAssertEqual(receivedSurf.kind, .frameSurface)
        XCTAssertEqual(receivedSurf.windowID, 4201)
        XCTAssertEqual(WindowProxyWire.SurfaceFrameHeader.decode(receivedSurf.payload), surfHdr)

        // 2. openWindow / windowState / windowVisibility / metadata / input 多窗口多路复用往返
        let openDTO = WindowProxyWire.WindowOpenDTO(
            windowTitle: "uTerm.xcodeproj", displayWidth: 1440, displayHeight: 900,
            minimized: false, isRDMA: true, rdmaLinkGbps: 80, canControl: true, activate: true)
        XCTAssertTrue(WindowProxyWire.writeFrame(fd: fds[0], kind: .openWindow, windowID: 4202,
                                                 payload: try JSONEncoder().encode(openDTO)))
        let receivedOpen = try XCTUnwrap(WindowProxyWire.readFrame(fd: fds[1]))
        XCTAssertEqual(receivedOpen.kind, .openWindow)
        XCTAssertEqual(receivedOpen.windowID, 4202)
        XCTAssertEqual(try JSONDecoder().decode(WindowProxyWire.WindowOpenDTO.self, from: receivedOpen.payload), openDTO)

        let visDTO = WindowProxyWire.WindowVisibilityDTO(visible: false, minimized: false, occluded: true)
        XCTAssertTrue(WindowProxyWire.writeFrame(fd: fds[1], kind: .windowVisibility, windowID: 4202,
                                                 payload: try JSONEncoder().encode(visDTO)))
        let receivedVis = try XCTUnwrap(WindowProxyWire.readFrame(fd: fds[0]))
        XCTAssertEqual(receivedVis.kind, .windowVisibility)
        XCTAssertEqual(receivedVis.windowID, 4202)
        XCTAssertEqual(try JSONDecoder().decode(WindowProxyWire.WindowVisibilityDTO.self, from: receivedVis.payload), visDTO)

        let meta = WindowProxyWire.Metadata(
            appName: "Antigravity", macName: "Mac Studio", windowTitle: "uTerm",
            displayWidth: 1440, displayHeight: 900, iconPNG: Data(repeating: 0xAB, count: 4096),
            isRDMA: true, rdmaLinkGbps: 80, canControl: true)
        XCTAssertTrue(WindowProxyWire.writeFrame(fd: fds[0], kind: .metadata, windowID: 4201,
                                                 payload: try JSONEncoder().encode(meta)))
        let receivedMeta = try XCTUnwrap(WindowProxyWire.readFrame(fd: fds[1]))
        XCTAssertEqual(receivedMeta.kind, .metadata)
        XCTAssertEqual(receivedMeta.windowID, 4201)
        XCTAssertEqual(try JSONDecoder().decode(WindowProxyWire.Metadata.self, from: receivedMeta.payload), meta)

        let keyEv = WindowProxyWire.InputEvent.key(code: 36, down: true, modifiersRaw: 8)
        XCTAssertTrue(WindowProxyWire.writeFrame(fd: fds[1], kind: .input, windowID: 4201,
                                                 payload: try JSONEncoder().encode(keyEv)))
        let receivedEv = try XCTUnwrap(WindowProxyWire.readFrame(fd: fds[0]))
        XCTAssertEqual(receivedEv.kind, .input)
        XCTAssertEqual(receivedEv.windowID, 4201)
        XCTAssertEqual(try JSONDecoder().decode(WindowProxyWire.InputEvent.self, from: receivedEv.payload), keyEv)
    }

    func test_coherence_p2_app_identity_and_topology_diff_and_subscription() async throws {
        // 1. 按 App 维度聚合键优先级：PID > Bundle ID > App 名兜底
        XCTAssertEqual(RemoteDesktopAppIdentity.canonicalKey(pid: 9001, bundleID: "com.apple.Safari", appName: "Safari"), "pid:9001")
        XCTAssertEqual(RemoteDesktopAppIdentity.canonicalKey(pid: nil, bundleID: "com.apple.Safari", appName: "Safari"), "bid:com.apple.safari")
        XCTAssertEqual(RemoteDesktopAppIdentity.canonicalKey(pid: 0, bundleID: "", appName: "Safari"), "name:safari")

        // 2. 拓扑变更 diff 规则（过滤 <2pt 抖动，捕获新建/关闭/最小化/改标题/改尺寸）
        let w1 = RemoteDesktopWindowSummary(id: 10, app: "Safari", title: "Home", width: 1200, height: 800,
                                            pid: 500, bundleID: "com.apple.Safari", minimized: false)
        var w1Jitter = w1
        w1Jitter.width = 1201
        XCTAssertFalse(RemoteDesktopWindowTopologyMonitor.hasMeaningfulChange(previous: [w1], current: [w1Jitter]), "1pt 抖动不推送")
        var w1Min = w1
        w1Min.minimized = true
        XCTAssertTrue(RemoteDesktopWindowTopologyMonitor.hasMeaningfulChange(previous: [w1], current: [w1Min]), "最小化状态变更需推送")
        var w1Title = w1
        w1Title.title = "Docs"
        XCTAssertTrue(RemoteDesktopWindowTopologyMonitor.hasMeaningfulChange(previous: [w1], current: [w1Title]), "标题变更需推送")

        // 3. 端到端拓扑订阅（88）与实时推送（89）+ 退订清理
        final class FakeTopologyMonitor: RemoteDesktopWindowTopologyMonitoring {
            let emit: @MainActor (RemoteDesktopWindowTopologyUpdate) -> Void
            var started = false
            var stopped = false
            init(emit: @escaping @MainActor (RemoteDesktopWindowTopologyUpdate) -> Void) { self.emit = emit }
            func start() { started = true }
            func stop() { stopped = true }
        }

        let mac = FakeDesktopMac()
        var env = mac.environment()
        var activeMonitor: FakeTopologyMonitor?
        env.makeWindowTopologyMonitor = { _, onUpdate in
            let mon = FakeTopologyMonitor(emit: onUpdate)
            activeMonitor = mon
            return mon
        }

        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: env)
        server.start()
        defer { server.stop() }
        let serverReady = await waitUntil { server.port != nil }
        XCTAssertTrue(serverReady)

        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "测试 Mac",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: phoneIdentity)
        defer { client.disconnect() }
        await client.connect()
        XCTAssertTrue(client.supportsWindowTopology)

        var receivedUpdates: [RemoteDesktopWindowTopologyUpdate] = []
        client.onWindowTopologyUpdate = { update in receivedUpdates.append(update) }
        client.setWindowTopologySubscribed(true)
        let subscribed = await waitUntil { activeMonitor?.started == true }
        XCTAssertTrue(subscribed)

        let update = RemoteDesktopWindowTopologyUpdate(
            windows: [w1],
            terminatedPIDs: [999],
            terminatedBundleIDs: ["com.example.Quit"],
            icons: nil
        )
        activeMonitor?.emit(update)
        let gotPush = await waitUntil { receivedUpdates.count == 1 }
        XCTAssertTrue(gotPush)
        XCTAssertEqual(receivedUpdates.first, update)

        client.setWindowTopologySubscribed(false)
        let unsubscribed = await waitUntil { activeMonitor?.stopped == true }
        XCTAssertTrue(unsubscribed)
    }

    // MARK: - 夹具

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private func makeRig() async throws -> (RemoteHostServer, FakeDesktopMac, RemoteMacClient) {
        let mac = FakeDesktopMac()
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: mac.environment())
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready, "服务端没起来：\(server.status)")
        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "测试 Mac",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: phoneIdentity)
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        return (server, mac, client)
    }
}

private final class LockedInvocations: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(UInt32, [Int], String)] = []

    func record(_ item: (UInt32, [Int], String)) {
        lock.withLock { entries.append(item) }
    }

    var count: Int { lock.withLock { entries.count } }
    var last: (UInt32, [Int], String)? { lock.withLock { entries.last } }
}
