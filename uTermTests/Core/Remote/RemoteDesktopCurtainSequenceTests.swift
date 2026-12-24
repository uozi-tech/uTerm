import XCTest
@preconcurrency import Network
@testable import uTerm

/// 远程解锁之后帘幕撤不掉的组合回归（2026-12-11 真机：18 Pro Max 解锁后，手机上关帘幕、Mac 上连按三下 Esc
/// 都没反应，重连之后才撤得掉；日志里那三分钟 Mac 一条帘幕请求都没收到）。时序在真机上不好复现，这里把当时
/// 经过的几种步骤两两组合，走真实的 `RemoteHostServer` / 加密链路 / 手机侧会话，只有屏幕控制换成假件：
///
/// - 看的方式：整个屏幕 / 窗口模式（锁着屏时窗口调不动、画面先不发）；
/// - 之前发生过什么：新连接 / 解锁后断开再连 / 旧连接还没断新连接就来了（旧的后来才断）/ 同一条连接里换流；
/// - 怎么撤：手机关帘幕 / Mac 本机连按 Esc。
///
/// 不变式：解锁成功进入帘幕之后，不用重连就能撤掉。
@MainActor
final class RemoteDesktopCurtainSequenceTests: XCTestCase {
    enum Mode: String, CaseIterable { case fullScreen = "整个屏幕", window = "窗口模式" }
    enum History: String, CaseIterable {
        case fresh = "新连接"
        case reconnectAfterUnlock = "解锁后断开再连"
        case overlappingOldLink = "旧连接晚断"
        case streamRestart = "同一连接里换流"
    }
    enum Lift: String, CaseIterable { case phone = "手机关帘幕", localEscape = "本机连按 Esc" }

    private static let windowID: UInt32 = 42
    private static let fit = CGSize(width: 400, height: 300)

    func test_curtain_can_be_lifted_after_unlock_in_every_combination() async throws {
        var failures: [String] = []
        for mode in Mode.allCases {
            for history in History.allCases {
                for lift in Lift.allCases {
                    let label = "\(mode.rawValue) / \(history.rawValue) / \(lift.rawValue)"
                    if let problem = try await run(mode: mode, history: history, lift: lift) {
                        failures.append("\(label)：\(problem)")
                    }
                }
            }
        }
        XCTAssertEqual(failures, [], "解锁后撤不掉帘幕的组合：\n" + failures.joined(separator: "\n"))
    }

    // MARK: - 一个组合

    private func run(mode: Mode, history: History, lift: Lift) async throws -> String? {
        let mac = FakeDesktopMac()
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        mac.windows = [(id: Self.windowID, app: "Claude", title: "Claude", bounds: CGRect(x: 0, y: 30, width: 800, height: 500))]
        mac.screen.locked = true
        mac.screenLocked = true
        mac.fitRefusedWhileLocked = true
        let server = try await makeServer(mac)
        defer { server.stop() }
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 iPhone",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        var clients: [RemoteMacClient] = []
        var sessions: [RemoteDesktopSession] = []
        defer {
            sessions.forEach { $0.stop() }
            clients.forEach { $0.disconnect() }
        }
        func connect() async throws -> RemoteMacClient {
            let client = RemoteMacClient(macName: "测试 Mac",
                                         endpoint: .hostPort(host: "127.0.0.1",
                                                             port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                         identity: identity)
            await client.connect()
            clients.append(client)
            return client
        }
        func open(_ client: RemoteMacClient) async -> RemoteDesktopSession? {
            let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
            sessions.append(session)
            switch mode {
            case .fullScreen: await session.start()
            case .window: await session.switchWindow(to: Self.windowID, fit: Self.fit)
            }
            guard session.state == .streaming else { return nil }
            return session
        }
        /// 解锁（Mac 锁着时）：成功后帘幕开着、手机看到已解锁 + 帘幕开着。
        func unlock(_ session: RemoteDesktopSession) async -> String? {
            mac.screenLocked = mac.screen.locked
            guard await waitUntil({ session.screen.locked == mac.screen.locked }) else { return "手机没收到锁屏状态" }
            guard mac.screen.locked else { return nil }
            let outcome = await session.unlock(password: "hunter2")
            guard outcome == .unlocked else { return "解锁结果 \(outcome)" }
            mac.screenLocked = false
            guard await waitUntil({ mac.screen.isCurtained && session.screen.curtained && !session.screen.locked }) else {
                return "解锁后帘幕状态不对（Mac 帘幕 \(mac.screen.isCurtained)，手机看到帘幕 \(session.screen.curtained)、锁屏 \(session.screen.locked)）"
            }
            return nil
        }

        // 之前发生过什么，走到「解锁成功、帘幕开着」。
        guard let first = try? await connect(), first.state == .connected else { return "连不上" }
        guard var session = await open(first) else { return "开不了流" }
        if let problem = await unlock(session) { return "第一次解锁：\(problem)" }
        switch history {
        case .fresh:
            break
        case .reconnectAfterUnlock:
            session.stop()
            first.disconnect()
            guard await waitUntil({ mac.screen.locked && !mac.screen.isCurtained }) else { return "断开后没锁回去、撤帘幕" }
            guard let second = try? await connect(), second.state == .connected else { return "重连不上" }
            guard let reopened = await open(second) else { return "重连后开不了流" }
            session = reopened
            if let problem = await unlock(session) { return "重连后解锁：\(problem)" }
        case .overlappingOldLink:
            // 手机换了条路连回来，Mac 还没发现旧连接断了（中继上要等 30 秒没动静）：新连接开流挤掉旧的那一路，
            // 新连接解锁之后，旧连接才真的断。
            guard let second = try? await connect(), second.state == .connected else { return "第二条连接连不上" }
            guard let reopened = await open(second) else { return "第二条连接开不了流" }
            session = reopened
            if let problem = await unlock(session) { return "第二条连接解锁：\(problem)" }
            first.disconnect()
            try? await Task.sleep(for: .milliseconds(300))
            guard mac.screen.isCurtained else { return "旧连接晚断，把新连接的帘幕撤了" }
        case .streamRestart:
            switch mode {
            case .fullScreen: await session.switchWindow(to: Self.windowID, fit: Self.fit)
            case .window: await session.switchWindow(to: nil)
            }
            guard session.state == .streaming else { return "换流后没在放" }
            if let problem = await unlock(session) { return "换流后解锁：\(problem)" }
        }
        guard mac.screen.isCurtained else { return "撤之前帘幕就没开着" }

        // 撤帘幕：不重连。
        switch lift {
        case .phone:
            guard await waitUntil({ session.screen.canToggleCurtain(supportsUnlock: session.supportsUnlock) }) else {
                return "手机上的帘幕开关不可用（锁屏 \(session.screen.locked)，帘幕 \(session.screen.curtained)，可解锁 \(session.screen.unlockAvailable)）"
            }
            session.setCurtain(false)
        case .localEscape:
            mac.screen.fireLocalRelease()
        }
        guard await waitUntil({ !mac.screen.isCurtained }) else { return "帘幕没撤（帘幕记录 \(mac.screen.curtainHistory)）" }
        return nil
    }

    // MARK: - 夹具

    private func waitUntil(_ condition: () async -> Bool, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func makeServer(_ mac: FakeDesktopMac) async throws -> RemoteHostServer {
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: mac.environment())
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready, "服务端没起来：\(server.status)")
        return server
    }

    func test_curtain_input_classification_blocks_local_and_unlocks_on_click_or_key() {
        let hid = Int64(CGEventSourceStateID.hidSystemState.rawValue)
        let remoteTag = RemoteInjectedEvent.userDataTag
        let bridgeTag = RemoteInjectedEvent.screenBridgeUserDataTag

        // 远端注入的事件全部放行穿透幕帘。
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .leftMouseDown, userData: remoteTag, sourceStateID: hid), .passThrough)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .keyDown, userData: remoteTag, sourceStateID: hid), .passThrough)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .mouseMoved, userData: remoteTag, sourceStateID: hid), .passThrough)

        // 本机物理鼠标晃动、滚轮、抬起、单独修饰键静默吞掉，防误触。
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .mouseMoved, userData: 0, sourceStateID: hid), .swallow)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .scrollWheel, userData: 0, sourceStateID: hid), .swallow)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .leftMouseUp, userData: 0, sourceStateID: hid), .swallow)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .flagsChanged, userData: 0, sourceStateID: hid), .swallow)

        // 本机物理点击或按键立即触发锁屏走正常系统解锁。
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .leftMouseDown, userData: 0, sourceStateID: hid), .triggerLocalUnlock)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .rightMouseDown, userData: 0, sourceStateID: hid), .triggerLocalUnlock)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .keyDown, userData: 0, sourceStateID: hid), .triggerLocalUnlock)

        // 跨屏键鼠带独立标记，不穿透隐私幕帘：移动/滚轮/抬起/修饰键静默吞掉，点击或按键立即触发本机解除幕帘。
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .mouseMoved, userData: bridgeTag, sourceStateID: hid), .swallow)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .scrollWheel, userData: bridgeTag, sourceStateID: hid), .swallow)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .leftMouseUp, userData: bridgeTag, sourceStateID: hid), .swallow)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .flagsChanged, userData: bridgeTag, sourceStateID: hid), .swallow)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .leftMouseDown, userData: bridgeTag, sourceStateID: hid), .triggerLocalUnlock)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .rightMouseDown, userData: bridgeTag, sourceStateID: hid), .triggerLocalUnlock)
        XCTAssertEqual(RemoteCurtain.classifyInput(type: .keyDown, userData: bridgeTag, sourceStateID: hid), .triggerLocalUnlock)

        // 虚拟屏识别：不铺物理屏遮罩。
        XCTAssertTrue(RemoteCurtain.isVirtualDisplay(vendor: RemoteHeadlessDisplay.virtualVendor, model: RemoteHeadlessDisplay.virtualModel))
        XCTAssertTrue(RemoteCurtain.isVirtualDisplay(vendor: RemoteHeadlessDisplay.virtualVendor, model: RemoteWindowStage.model))
        XCTAssertFalse(RemoteCurtain.isVirtualDisplay(vendor: 0x0610, model: 0x9999))
    }
}
