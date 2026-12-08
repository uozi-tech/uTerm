import CoreGraphics
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 程序屏幕会话端到端（回环）：命令行的 handler（`ControlHandler.handleMacScreen`）→ `ControlScreenGrants`（假审批）→
/// `ControlMacScreens` → 真的 `RemoteMacClient` → 127.0.0.1 上的加密链路 → 真的 `RemoteHostServer` /
/// `RemoteHostConnection` / `RemoteComputerUseSession`。只有采集与注入是夹具（`FakeDesktopMac`）。
@MainActor
final class RemoteComputerUseEndToEndTests: XCTestCase {

    /// 只提供屏幕入口的「远程 Mac」。
    private final class ScreensOnly: ControlRemoteMacs {
        let screens: ControlMacScreens?
        init(_ screens: ControlMacScreens) { self.screens = screens }
        func snapshots(session: UUID?) -> [ControlMacSnapshot] { [] }
        func provider(for needle: String, session: UUID?) async throws(ControlFailure) -> ControlMacSession {
            throw ControlFailure(code: .invalid_request, message: "not used")
        }
        func finished(_ session: ControlMacSession) {}
        func release(_ needle: String?) -> Int { 0 }
    }

    private struct Rig {
        let server: RemoteHostServer
        let mac: FakeDesktopMac
        let client: RemoteMacClient
        let grants: ControlScreenGrants
        let screens: ControlMacScreens
        let macs: ScreensOnly
    }

    private var approver: Task<Void, Never>?
    private var approvals = 0
    private var denyNext = false
    /// 面板上出现过的系统授权框确认（按顺序），与下一个确认点「拒绝」。
    private var consents: [ControlScreenGrants.Request] = []
    private var denyConsentNext = false
    /// 开会话的授权点「允许并观看」而不是「允许」。
    private var watchOnApprove = false

    override func tearDown() async throws {
        approver?.cancel()
        approver = nil
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private func makeRig(features: [String] = RemoteConstants.localFeatures) async throws -> Rig {
        let mac = FakeDesktopMac()
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      localFeatures: features, desktopEnvironment: mac.environment())
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready, "服务端没起来：\(server.status)")
        let controllerIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "工作室 MacBook",
                                    publicKey: try controllerIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1",
                                                         port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                     identity: controllerIdentity)
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        let grants = ControlScreenGrants()
        let screens = ControlMacScreens(grants: grants) { _, _ throws(ControlFailure) in
            ControlMacScreens.Located(id: "mac-1", name: "测试 Mac", client: client)
        }
        // 假审批：面板上一出现请求就点「允许」（`denyNext` 时点「拒绝」）。系统授权框的确认另记（`denyConsentNext`）。
        approver = Task { [weak self] in
            while !Task.isCancelled {
                if let pending = grants.pending, let self {
                    let allow: Bool
                    if case .consent = pending.kind {
                        self.consents.append(pending)
                        allow = !self.denyConsentNext
                        self.denyConsentNext = false
                    } else {
                        allow = !self.denyNext
                        self.denyNext = false
                        if allow { self.approvals += 1 }
                    }
                    let watch = allow && self.watchOnApprove && pending.kind == .session
                    await grants.respond(pending.id, allow: allow, watch: watch)
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        return Rig(server: server, mac: mac, client: client, grants: grants, screens: screens, macs: ScreensOnly(screens))
    }

    private func request(_ json: String) throws -> ControlRequest {
        try JSONDecoder().decode(ControlRequest.self, from: Data(json.utf8))
    }

    private func perform(_ rig: Rig, _ json: String) async throws -> ControlResponse {
        try await ControlHandler().handleMacScreen(try request(json), macs: rig.macs)
    }

    private func failure(_ rig: Rig, _ json: String) async -> ControlFailure? {
        do {
            _ = try await perform(rig, json)
            return nil
        } catch let failure as ControlFailure {
            return failure
        } catch {
            XCTFail("\(error)")
            return nil
        }
    }

    // MARK: - 主流程

    func test_screenshot_click_type_and_both_ways_of_stopping() async throws {
        let rig = try await makeRig()
        defer { rig.server.stop() }
        XCTAssertTrue(rig.client.supportsComputerUse, "新版 Mac 握手时报 computer-use 能力")

        // 1. 第一次截图：问一次人，批了。被控端多一条程序的指示，人的远程桌面没被占。
        let shot = try await perform(rig, #"{"id":"1","action":"mac-screen","mac":{"target":"测试 Mac"}}"#)
        XCTAssertTrue(shot.ok)
        XCTAssertEqual(approvals, 1)
        let screen = try XCTUnwrap(shot.mac?.screen)
        let expected = RemoteComputerUseGeometry.imageSize(native: (3024, 1964), shot: RemoteComputerUseShot())
        XCTAssertEqual(screen.width, expected.width)
        XCTAssertEqual(screen.height, expected.height)
        XCTAssertEqual(Data(base64Encoded: screen.base64), FakeDesktopMac.fakeImage(width: expected.width, height: expected.height))
        let state = try XCTUnwrap(shot.mac?.screenState)
        XCTAssertEqual(state.baseWidth, expected.width)
        XCTAssertEqual(state.canControl, true)
        XCTAssertEqual(rig.server.agentViewers.count, 1)
        XCTAssertEqual(rig.server.agentViewers.first?.agentName, rig.grants.grants["mac-1"]?.caller.name)
        XCTAssertNil(rig.server.desktopViewer, "程序的会话不是人的远程桌面")

        // 2. 按截图像素点击：换成归一化坐标后经程序的注入器注入。不再问人。
        let x = Double(expected.width) / 4, y = Double(expected.height) / 2
        let click = try await perform(rig, #"{"id":"2","action":"mac-act","mac":{"target":"测试 Mac","act":{"kind":"click","x":\#(x),"y":\#(y)}}}"#)
        XCTAssertTrue(click.ok, click.message)
        XCTAssertEqual(approvals, 1, "同一个调用方接着用不再问")
        let buttons = rig.mac.agentInjector.all.compactMap { input -> (Float, Float)? in
            if case .button(.left, true, _, let bx, let by, _) = input { return (bx, by) }
            return nil
        }
        XCTAssertEqual(buttons.count, 1)
        XCTAssertEqual(buttons.first?.0 ?? 0, 0.25, accuracy: 0.001)
        XCTAssertEqual(buttons.first?.1 ?? 0, 0.5, accuracy: 0.001)
        XCTAssertTrue(rig.mac.injector.all.isEmpty, "人的注入器不碰")

        // 3. 打字带顺带截图。
        let typed = try await perform(rig, #"{"id":"3","action":"mac-act","mac":{"target":"测试 Mac","screen":{"shot":true},"act":{"kind":"type","text":"hello"}}}"#)
        XCTAssertTrue(typed.ok)
        XCTAssertNotNil(typed.mac?.screen, "--shot 带回一张图")
        XCTAssertTrue(rig.mac.agentInjector.all.contains(.text("hello")))

        // 4. 被控端的人点了「停止」（程序闲着时）：主控端的授权跟着结束。下一条命令先回 stopped_on_mac、不弹面板
        //    （2026-12-08 真机：原来直接再弹面板，程序不知道用户停了它）；用户让它继续时再发的命令才重新问。
        let viewer = try XCTUnwrap(rig.server.agentViewers.first)
        rig.server.endComputerUse(connection: viewer.connection, channel: viewer.channel)
        let revoked = await waitUntil { rig.grants.grants.isEmpty }
        XCTAssertTrue(revoked, "被控端停止后授权结束")
        XCTAssertTrue(rig.server.agentViewers.isEmpty)
        let toldStopped = await failure(rig, #"{"id":"4","action":"mac-cursor","mac":{"target":"测试 Mac"}}"#)
        XCTAssertEqual(toldStopped?.code, .stopped_on_mac)
        XCTAssertEqual(approvals, 1, "告诉程序被停了，不马上再问人")
        _ = try await perform(rig, #"{"id":"4b","action":"mac-cursor","mac":{"target":"测试 Mac"}}"#)
        XCTAssertEqual(approvals, 2, "用户让它继续：再发的命令重新问人")

        // 5. 本机指示条上点了「停止」：被控端的指示跟着收起。
        XCTAssertEqual(rig.server.agentViewers.count, 1)
        rig.grants.end("mac-1", reason: .stoppedHere)
        let closed = await waitUntil { rig.server.agentViewers.isEmpty }
        XCTAssertTrue(closed, "主控端停止后被控端的指示条收起")
        let toldStoppedHere = await failure(rig, #"{"id":"4c","action":"mac-cursor","mac":{"target":"测试 Mac"}}"#)
        XCTAssertEqual(toldStoppedHere?.code, .grant_stopped, "本机停的同样先告诉程序")
        XCTAssertEqual(approvals, 2)

        // 6. 拒绝：回 authorization_denied，不开会话。
        denyNext = true
        let denied = await failure(rig, #"{"id":"5","action":"mac-screen","mac":{"target":"测试 Mac"}}"#)
        XCTAssertEqual(denied?.code, .authorization_denied)
        XCTAssertTrue(rig.server.agentViewers.isEmpty)
        rig.screens.close(macID: "mac-1")
    }

    /// 「允许并观看」：批了之后在本机开那台 Mac 的屏幕窗口旁观（窗口换成 router 的闭包与窗口模型），程序照常操作、
    /// 旁观的人一个输入都不发；授权结束时还在旁观的窗口关掉。没接显示器的 Mac 在旁观开流时把主显示器换成 2 倍虚拟屏：
    /// 程序的会话照旧跟着主显示器走，换屏后第一个输入回 `display_changed`，重新截图后照常。
    func test_allow_and_watch_opens_a_watching_screen_alongside_the_program() async throws {
        let rig = try await makeRig()
        defer { rig.server.stop() }
        let router = RemoteDesktopWatchRouter()
        router.activate = {}
        var opened: [RemoteDesktopWindowID] = []
        router.openWindow = { opened.append($0) }
        rig.grants.onWatch = { router.watch(macID: $0) }
        rig.grants.onWatchEnded = { router.grantEnded(macID: $0) }
        watchOnApprove = true

        let shot = try await perform(rig, #"{"id":"1","action":"mac-screen","mac":{"target":"测试 Mac"}}"#)
        XCTAssertTrue(shot.ok)
        XCTAssertEqual(approvals, 1)
        XCTAssertEqual(opened, [RemoteDesktopWindowID(macID: "mac-1")], "批了之后开那台 Mac 的屏幕窗口")
        XCTAssertNil(rig.server.desktopViewer, "开窗口之前不碰人的远程桌面")

        // 窗口出现（真窗口由 SwiftUI 开，这里直接走窗口模型）：从旁观起步。
        var closed = 0
        let registered = router.windowOpened(macID: "mac-1") { closed += 1 }
        XCTAssertTrue(registered.watching)
        rig.mac.displayAfterWake = RemoteDesktopDisplay(id: 31, bounds: CGRect(x: 0, y: 0, width: 2304, height: 1296),
                                                        pixelWidth: 4608, pixelHeight: 2592)
        let model = RemoteDesktopWindowModel(
            client: rig.client, session: RemoteDesktopSession(client: rig.client, maxWidth: 1920, maxHeight: 1080))
        defer { model.close() }
        model.session.setWatchOnly(registered.watching)
        await model.start()
        XCTAssertEqual(model.session.state, .streaming)
        XCTAssertEqual(model.session.info?.displayID, 31, "旁观开流照常整理显示器（无显示器换 2 倍虚拟屏）")
        XCTAssertEqual(rig.mac.preparedDisplays, 1)
        XCTAssertEqual(rig.server.desktopViewer?.isWatching, true)
        XCTAssertEqual(rig.server.agentViewers.count, 1, "程序的会话照旧，人旁观不顶掉它")

        let click = #"{"id":"2","action":"mac-act","mac":{"target":"测试 Mac","act":{"kind":"click","x":100,"y":100}}}"#
        let changed = await failure(rig, click)
        XCTAssertEqual(changed?.code, .display_changed, "换了屏，按旧截图算的坐标先不点")
        let again = try await perform(rig, #"{"id":"3","action":"mac-screen","mac":{"target":"测试 Mac"}}"#)
        XCTAssertTrue(again.ok)
        let clicked = try await perform(rig, click)
        XCTAssertTrue(clicked.ok, clicked.message)
        XCTAssertFalse(rig.mac.agentInjector.all.isEmpty, "程序的输入照常（旁观的人没输入，不用让人）")
        XCTAssertTrue(rig.mac.injector.all.isEmpty, "旁观的这一路一个输入都没发")
        XCTAssertEqual(approvals, 1)

        // 授权结束（放掉）：还在旁观的窗口关掉。
        rig.grants.end("mac-1", reason: .released)
        XCTAssertEqual(closed, 1)
        rig.screens.close(macID: "mac-1")
    }

    /// 那台 Mac 屏上有系统授权框：每个输入动作先在这台 Mac 上问人（带动作描述与框的截图），点了「允许这一次」才做，
    /// 只放行那一个动作；拒绝回 `consent_denied`。截图不问。
    func test_consent_prompt_is_confirmed_per_action() async throws {
        let rig = try await makeRig()
        defer { rig.server.stop() }
        let shot = try await perform(rig, #"{"id":"1","action":"mac-screen","mac":{"target":"测试 Mac"}}"#)
        let screen = try XCTUnwrap(shot.mac?.screen)
        XCTAssertEqual(approvals, 1)

        rig.mac.consentPromptBounds = CGRect(x: 551, y: 320, width: 410, height: 342)
        let x = Double(screen.width) / 4, y = Double(screen.height) / 2
        let click = #"{"id":"2","action":"mac-act","mac":{"target":"测试 Mac","act":{"kind":"click","x":\#(x),"y":\#(y)}}}"#
        let clicked = try await perform(rig, click)
        XCTAssertTrue(clicked.ok, clicked.message)
        XCTAssertEqual(consents.count, 1, "授权框在屏上：先问人")
        guard case .consent(let action, let image) = consents.first?.kind else { return XCTFail("应是确认请求") }
        XCTAssertEqual(action, String(format: "点按截图上的 (%.0f, %.0f)", x, y))
        let boxShot = try XCTUnwrap(image, "面板上带授权框的截图")
        XCTAssertTrue(String(decoding: boxShot, as: UTF8.self).hasPrefix("fake-image"))
        XCTAssertEqual(rig.mac.agentInjector.all.count, 3, "人确认后照常点了")
        XCTAssertEqual(approvals, 1, "会话的授权不重问")

        _ = try await perform(rig, #"{"id":"3","action":"mac-act","mac":{"target":"测试 Mac","act":{"kind":"type","text":"这是一段超过二十个字的文字，后面的部分不该出现在面板上"}}}"#)
        XCTAssertEqual(consents.count, 2, "确认只管那一个动作：下一个再问")
        guard case .consent(let typing, _) = consents.last?.kind else { return XCTFail("应是确认请求") }
        XCTAssertTrue(typing.contains("「这是一段超过二十个字的文字，后面的部分不…」"), typing)
        XCTAssertFalse(typing.contains("该出现"), "打的字只露前 20 个")

        denyConsentNext = true
        let injected = rig.mac.agentInjector.all.count
        let denied = await failure(rig, click)
        XCTAssertEqual(denied?.code, .consent_denied)
        XCTAssertEqual(rig.mac.agentInjector.all.count, injected, "拒绝了就不做")
        XCTAssertEqual(consents.count, 3)

        _ = try await perform(rig, #"{"id":"4","action":"mac-screen","mac":{"target":"测试 Mac"}}"#)
        XCTAssertEqual(consents.count, 3, "截图不用确认")

        rig.mac.consentPromptBounds = nil
        _ = try await perform(rig, click)
        XCTAssertEqual(consents.count, 3, "框没了不再问")
        rig.screens.close(macID: "mac-1")
    }

    func test_mac_side_refusals_reach_the_cli_with_their_codes() async throws {
        let rig = try await makeRig()
        defer { rig.server.stop() }

        rig.mac.enabled = false
        let disabled = await failure(rig, #"{"action":"mac-screen","mac":{"target":"m"}}"#)
        XCTAssertEqual(disabled?.code, .desktop_disabled)
        rig.mac.enabled = true

        rig.mac.screenLocked = true
        let locked = await failure(rig, #"{"action":"mac-act","mac":{"target":"m","act":{"kind":"move","x":10,"y":10}}}"#)
        XCTAssertEqual(locked?.code, .screen_locked)
        rig.mac.screenLocked = false

        let badKey = await failure(rig, #"{"action":"mac-act","mac":{"target":"m","act":{"kind":"key","combo":"cmd+nope"}}}"#)
        XCTAssertEqual(badKey?.code, .invalid_key)

        let gone = await failure(rig, #"{"action":"mac-screen","mac":{"target":"m","screen":{"window":4242}}}"#)
        XCTAssertEqual(gone?.code, .window_gone)

        rig.mac.windows = [(id: 42, app: "TextEdit", title: "笔记", bounds: CGRect(x: 100, y: 100, width: 800, height: 600))]
        let windows = try await perform(rig, #"{"action":"mac-windows","mac":{"target":"m"}}"#)
        XCTAssertEqual(windows.mac?.windows?.map(\.id), [42])
        let window = try await perform(rig, #"{"action":"mac-screen","mac":{"target":"m","screen":{"window":42}}}"#)
        XCTAssertEqual(window.mac?.screenState?.window, 42)
        XCTAssertEqual(window.mac?.screenState?.windowTitle, "笔记")
        XCTAssertEqual(rig.mac.raisedWindows.last, 42, "开窗口会话先把它提到最前")
        XCTAssertEqual(approvals, 1, "换了目标只重开会话，不重新问")
        rig.screens.close(macID: "mac-1")
    }

    func test_old_mac_is_reported_without_asking() async throws {
        let rig = try await makeRig(features: RemoteConstants.localFeatures.filter { $0 != RemoteFeature.computerUse })
        defer { rig.server.stop() }
        XCTAssertFalse(rig.client.supportsComputerUse)
        let old = await failure(rig, #"{"action":"mac-screen","mac":{"target":"m"}}"#)
        XCTAssertEqual(old?.code, .mac_too_old)
        XCTAssertEqual(approvals, 0, "老 Mac 先报，不弹面板")
    }

    func test_pixel_coordinates_follow_the_latest_full_screenshot() throws {
        let target = RemoteComputerUseTarget(width: 1512, height: 982, pixelWidth: 3024, pixelHeight: 1964, displayID: 7)
        let base = ControlMacScreens.Base(target: target, imageSize: (1000, 500))
        let action = try ControlHandler.screenAction(.init(kind: "move", x: 500, y: 125), norm: false, base: base)
        XCTAssertEqual(action, .move(x: 0.5, y: 0.25))
        var norm = ControlMacScreenAction(kind: "move")
        norm.x = 0.1
        norm.y = 0.2
        XCTAssertEqual(try ControlHandler.screenAction(norm, norm: true, base: base), .move(x: 0.1, y: 0.2))
        var region = ControlMacScreenArguments()
        region.region = [250, 125, 500, 250]
        let shot = try ControlHandler.shot(region, base: base, region: true)
        XCTAssertEqual(shot.region, RemoteComputerUseRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
    }
}

private extension ControlMacScreenAction {
    init(kind: String, x: Double, y: Double) {
        self.init(kind: kind)
        self.x = x
        self.y = y
    }
}
