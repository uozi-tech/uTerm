import XCTest
@testable import uTerm

/// 接管 / 配对设备的图标：Mac 接管时标签与接管状态条画电脑，不画手机（用户报：Mac 接管也显示 iPhone 图标）。
@MainActor
final class RemoteControllerSymbolTests: XCTestCase {

    func test_symbol_by_platform_and_model() {
        let mac = RemoteDevicePlatform.mac.rawValue
        let mobile = RemoteDevicePlatform.mobile.rawValue
        XCTAssertEqual(RemoteDevicePlatform.symbol(platform: mac, model: "MacBook Pro (14-inch, M5 Pro)",
                                                   name: "Jacky的MacBook Pro"), "laptopcomputer")
        XCTAssertEqual(RemoteDevicePlatform.symbol(platform: mac, model: "Mac mini (2024)", name: "书房"),
                       "desktopcomputer")
        // 没报机型：看名字。
        XCTAssertEqual(RemoteDevicePlatform.symbol(platform: mac, model: nil, name: "Jacky的MacBook Pro"),
                       "laptopcomputer")
        XCTAssertEqual(RemoteDevicePlatform.symbol(platform: mobile, model: "iPad Air (13-inch) (M3)", name: "iPad"),
                       "ipad")
        XCTAssertEqual(RemoteDevicePlatform.symbol(platform: mobile, model: "iPhone 17 Pro", name: "iPhone"), "iphone")
        // 老版本不报平台：当手机看。
        XCTAssertEqual(RemoteDevicePlatform.symbol(platform: nil, model: nil, name: "MacBook"), "iphone")
    }

    /// Mac 接管本机的终端：会话上标的是电脑图标，改尺寸之后也不变回手机。
    func test_mac_controller_marks_session_with_computer_symbol() async throws {
        let registry = TerminalSessionRegistry()
        let session = TerminalSession()
        session.attentionSink = { _ in }
        let backend = MockBackend()
        await session.connect(using: backend)
        defer { session.dispose() }
        let sessionID = UUID()
        registry.register(TerminalSessionEntry(id: sessionID, serverID: UUID(), serverName: "测试主机",
                                               windowKind: TerminalWindowKind.workspace, title: "zsh",
                                               connectedAt: Date()),
                          session: session)
        let sessions = RemoteRegistrySessions(registry: registry)

        let result = await sessions.attach(RemoteHostAttachRequest(
            sessionID: sessionID, cols: 80, rows: 24, controller: "Jacky的MacBook Pro",
            controllerPlatform: RemoteDevicePlatform.mac.rawValue, controllerModel: "MacBook Pro (14-inch, M5 Pro)",
            settleTimeout: 1, onReadable: {}))
        let handle = try result.get()
        XCTAssertEqual(session.remoteController, "Jacky的MacBook Pro")
        XCTAssertEqual(session.remoteControllerSymbol, "laptopcomputer")

        handle.resize(cols: 100, rows: 30, controller: "Jacky的MacBook Pro")
        XCTAssertEqual(session.remoteControllerSymbol, "laptopcomputer", "改尺寸不把图标换回手机")
        handle.detach()
        XCTAssertNil(session.remoteController)
    }

    /// 远控进程与 App 之间的接入请求：老远控进程不带设备类型也解得开（按手机画）；新字段来回不丢。
    func test_agent_attach_wire_is_backward_compatible() throws {
        let old = Data(#"{"sessionID":"\#(UUID().uuidString)","cols":80,"rows":24,"controller":"手机","settleTimeout":1}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteHostAgentAttach.self, from: old)
        XCTAssertNil(decoded.controllerPlatform)
        XCTAssertNil(decoded.controllerModel)

        let new = RemoteHostAgentAttach(sessionID: UUID(), cols: 80, rows: 24, controller: "Mac", settleTimeout: 1,
                                        controllerPlatform: "mac", controllerModel: "Mac mini")
        XCTAssertEqual(try JSONDecoder().decode(RemoteHostAgentAttach.self, from: JSONEncoder().encode(new)), new)

        let oldPairing = Data(#"{"id":"\#(UUID().uuidString)","deviceName":"手机","code":"123456"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(RemoteHostAgentState.PairingRequest.self, from: oldPairing).deviceSymbol)
    }
}
