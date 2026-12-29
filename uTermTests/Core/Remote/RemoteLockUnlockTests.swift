import Darwin
import Foundation
import Network
import XCTest
@testable import uTerm

/// 锁屏免密码直操：`authorizationdb` 规则安全合并/无损备份卸载、一次性 Unix socket 令牌握手（含 tokenID / ownerID 隔离与非阻塞清除）、
/// 并发单飞自动解锁、跨版本能力位兼容及本机退出幕帘冷却。
final class RemoteLockUnlockTests: XCTestCase {

    // MARK: - authorizationdb 规则合并与无损备份/卸载

    func test_merge_into_default_screensaver_rule_uses_k_of_n_1_and_keeps_login_window_ui() {
        let stock: [String: Any] = [
            "class": "rule",
            "rule": ["use-login-window-ui"],
            "version": 1,
        ]
        let merged = RemoteLockUnlockAuthDB.mergeIntoScreensaverRule(stock)
        XCTAssertEqual(merged["class"] as? String, "rule")
        XCTAssertEqual(merged["k-of-n"] as? Int, 1)
        XCTAssertEqual(merged["rule"] as? [String], [
            RemoteLockUnlockAuthDB.customRightName,
            "use-login-window-ui",
        ])
        XCTAssertTrue(RemoteLockUnlockAuthDB.isRuleInstalled(in: merged))

        // 幂等：重复合并不产生重复项。
        let mergedTwice = RemoteLockUnlockAuthDB.mergeIntoScreensaverRule(merged)
        XCTAssertEqual(mergedTwice["rule"] as? [String], merged["rule"] as? [String])
    }

    func test_merge_and_remove_preserve_existing_third_party_plugins_like_openai() {
        let withOpenAI: [String: Any] = [
            "class": "rule",
            "k-of-n": 1,
            "rule": [
                "com.openai.sky.CUAService.AuthorizationPlugin.remote",
                "use-login-window-ui",
            ],
        ]
        let merged = RemoteLockUnlockAuthDB.mergeIntoScreensaverRule(withOpenAI)
        XCTAssertEqual(merged["k-of-n"] as? Int, 1)
        XCTAssertEqual(merged["rule"] as? [String], [
            RemoteLockUnlockAuthDB.customRightName,
            "com.openai.sky.CUAService.AuthorizationPlugin.remote",
            "use-login-window-ui",
        ])
        XCTAssertTrue(RemoteLockUnlockAuthDB.isRuleInstalled(in: merged))

        // 卸载只移除我们那条，完整保留 OpenAI 与系统原规则。
        let removed = RemoteLockUnlockAuthDB.removeFromScreensaverRule(merged)
        XCTAssertFalse(RemoteLockUnlockAuthDB.isRuleInstalled(in: removed))
        XCTAssertEqual(removed["k-of-n"] as? Int, 1)
        XCTAssertEqual(removed["rule"] as? [String], [
            "com.openai.sky.CUAService.AuthorizationPlugin.remote",
            "use-login-window-ui",
        ])
    }

    func test_prepare_install_and_uninstall_preserve_enterprise_mechanisms_and_and_rules_losslessly() {
        // 企业 Jamf/Duo 等 evaluate-mechanisms 策略：必须无损备份到 Fallback，卸载原样还原。
        let enterprise: [String: Any] = [
            "class": "evaluate-mechanisms",
            "mechanisms": ["JamfConnectLogin:PowerControl,privileged", "builtin:authenticate"],
            "version": 1,
        ]
        let plan = RemoteLockUnlockAuthDB.prepareInstall(currentScreensaver: enterprise)
        XCTAssertEqual(plan.screensaver["class"] as? String, "rule")
        XCTAssertEqual(plan.screensaver["k-of-n"] as? Int, 1)
        XCTAssertEqual(plan.screensaver["rule"] as? [String], [
            RemoteLockUnlockAuthDB.customRightName,
            RemoteLockUnlockAuthDB.fallbackBackupRightName,
        ])
        XCTAssertEqual(plan.backupFallback?["class"] as? String, "evaluate-mechanisms")
        XCTAssertEqual(plan.backupFallback?["mechanisms"] as? [String], enterprise["mechanisms"] as? [String])

        let restored = RemoteLockUnlockAuthDB.prepareUninstall(currentScreensaver: plan.screensaver,
                                                               backupFallback: plan.backupFallback)
        XCTAssertEqual(restored["class"] as? String, "evaluate-mechanisms")
        XCTAssertEqual(restored["mechanisms"] as? [String], enterprise["mechanisms"] as? [String])

        // 多因素 AND 规则（无 k-of-n）：不得降级为 OR，同样走无损备份并在卸载时还原。
        let mfaAnd: [String: Any] = [
            "class": "rule",
            "rule": ["smartcard-auth", "use-login-window-ui"],
            "version": 1,
        ]
        let mfaPlan = RemoteLockUnlockAuthDB.prepareInstall(currentScreensaver: mfaAnd)
        XCTAssertNotNil(mfaPlan.backupFallback)
        XCTAssertEqual(mfaPlan.screensaver["rule"] as? [String], [
            RemoteLockUnlockAuthDB.customRightName,
            RemoteLockUnlockAuthDB.fallbackBackupRightName,
        ])
        let mfaRestored = RemoteLockUnlockAuthDB.prepareUninstall(currentScreensaver: mfaPlan.screensaver,
                                                                  backupFallback: mfaPlan.backupFallback)
        XCTAssertEqual(mfaRestored["rule"] as? [String], ["smartcard-auth", "use-login-window-ui"])
        XCTAssertNil(mfaRestored["k-of-n"], "卸载后必须恢复原 AND 语义，不能残留 k-of-n = 1")
    }

    func test_remove_from_stock_restores_single_fallback_rule_without_k_of_n() {
        let installed: [String: Any] = [
            "class": "rule",
            "k-of-n": 1,
            "rule": [RemoteLockUnlockAuthDB.customRightName, "use-login-window-ui"],
        ]
        let removed = RemoteLockUnlockAuthDB.removeFromScreensaverRule(installed)
        XCTAssertEqual(removed["rule"] as? [String], ["use-login-window-ui"])
        XCTAssertNil(removed["k-of-n"])
        XCTAssertFalse(RemoteLockUnlockAuthDB.isRuleInstalled(in: removed))
    }

    func test_plugin_version_compatibility_tolerates_app_rebuilds_and_flags_protocol_upgrades() {
        // 首批 v1 插件未写入显式协议版本键时默认视为 1，兼容新版 App 升级重签。
        XCTAssertEqual(RemoteLockUnlockAuthDB.pluginVersion(from: ["CFBundleShortVersionString": "2.9.0"]), 1)
        XCTAssertEqual(RemoteLockUnlockAuthDB.pluginVersion(from: [RemoteLockUnlockAuthDB.pluginVersionInfoKey: 2]), 2)
        XCTAssertTrue(RemoteLockUnlockAuthDB.isPluginVersionCompatible(installed: 1, required: 1))
        XCTAssertTrue(RemoteLockUnlockAuthDB.isPluginVersionCompatible(installed: 2, required: 1))
        XCTAssertFalse(RemoteLockUnlockAuthDB.isPluginVersionCompatible(installed: 1, required: 2))
    }

    func test_session_keybag_lock_state_classification_and_empty_password_guard() {
        XCTAssertFalse(RemoteSessionKeybag.isLocked(rawState: nil))
        XCTAssertFalse(RemoteSessionKeybag.isLocked(rawState: 0), "0 = Unlocked")
        XCTAssertTrue(RemoteSessionKeybag.isLocked(rawState: 1), "1 = Locked")
        XCTAssertTrue(RemoteSessionKeybag.isLocked(rawState: 2), "2 = Locking")
        XCTAssertFalse(RemoteSessionKeybag.isLocked(rawState: 3), "3 = Disabled")
        XCTAssertFalse(RemoteSessionKeybag.isLocked(rawState: -1), "负数错误码不误判为锁定")
        XCTAssertFalse(RemoteSessionKeybag.currentAccountName().isEmpty)
        XCTAssertFalse(RemoteSessionKeybag.unlockIfNeeded(password: ""), "空密码必须直接拒绝，不发起授权评估")
    }

    // MARK: - 一次性 Unix socket 令牌握手

    private func tempSocketPath(_ tag: String) -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("u-\(tag)-\(UUID().uuidString.prefix(6)).sock")
            .path
    }

    private func querySocket(at path: String, payload: String = RemoteLockUnlockGrantServer.requestLine,
                             delayBeforeSendMillis: UInt32 = 0) -> String? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() where i < raw.count - 1 { raw[i] = b }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { return nil }
        if delayBeforeSendMillis > 0 { usleep(delayBeforeSendMillis * 1000) }
        let out = Array(payload.utf8)
        _ = out.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        var buf = [UInt8](repeating: 0, count: 64)
        let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
        guard n > 0 else { return "" }
        return String(decoding: buf[..<n], as: UTF8.self)
    }

    func test_grant_server_issues_single_use_token_handles_delayed_send_and_isolates_owners() throws {
        let sockPath = tempSocketPath("t")
        let myUID = getuid()
        let server = RemoteLockUnlockGrantServer(socketPath: sockPath, acceptPeerUID: { $0 == myUID })
        defer { server.stop() }

        let ownerA = UUID()
        let ownerB = UUID()
        let token1 = try XCTUnwrap(server.arm(ttlSeconds: 5.0, ownerID: ownerA))

        // 另一条连接 B 断开不应误撤连接 A 的令牌。
        server.disarm(tokenID: nil, ownerID: ownerB)
        // 旧/不匹配 tokenID 也不应误撤当前令牌。
        server.disarm(tokenID: UUID().uuidString, ownerID: ownerA)

        // 非法协议报文必须拒绝，且不消耗合法令牌。
        XCTAssertEqual(querySocket(at: sockPath, payload: "BAD_REQ\n"), RemoteLockUnlockGrantServer.denyLine)
        // 模拟 XNU accept 后对端晚 20ms 才 send：清除 O_NONBLOCK 后必须可靠等待并放行，不能因 EAGAIN 误判 DENY。
        XCTAssertEqual(querySocket(at: sockPath, delayBeforeSendMillis: 20), RemoteLockUnlockGrantServer.allowLine)
        // 第二次立即拒绝（单次消费）。
        XCTAssertEqual(querySocket(at: sockPath), RemoteLockUnlockGrantServer.denyLine)

        // 按匹配 tokenID / ownerID 精准 disarm：立刻拒绝。
        let token2 = try XCTUnwrap(server.arm(ttlSeconds: 5.0, ownerID: ownerA))
        XCTAssertNotEqual(token1, token2)
        server.disarm(tokenID: token2, ownerID: ownerA)
        XCTAssertEqual(querySocket(at: sockPath), RemoteLockUnlockGrantServer.denyLine)
    }

    func test_grant_server_rejects_unauthorized_peer_uid() throws {
        let sockPath = tempSocketPath("u")
        let server = RemoteLockUnlockGrantServer(socketPath: sockPath, acceptPeerUID: { $0 == getuid() &+ 12345 })
        defer { server.stop() }

        XCTAssertNotNil(server.arm(ttlSeconds: 5.0))
        XCTAssertEqual(querySocket(at: sockPath), RemoteLockUnlockGrantServer.denyLine)
    }

    func test_production_grant_server_rejects_same_uid_non_authhost_process() throws {
        // 默认生产校验要求对端具备 Apple 系统授权宿主签名，即使是同 UID 的本机普通进程（如测试宿主自身）也必须拒绝。
        let sockPath = tempSocketPath("prod")
        let server = RemoteLockUnlockGrantServer(socketPath: sockPath)
        defer { server.stop() }

        let token = try XCTUnwrap(server.arm(ttlSeconds: 5.0))
        XCTAssertEqual(querySocket(at: sockPath), RemoteLockUnlockGrantServer.denyLine)
        server.disarm(tokenID: token)
    }

    // MARK: - 端到端自动解锁 + 单飞防踩踏 + 跨版本能力位 + 本机退出冷却

    @MainActor
    func test_passwordless_auto_unlock_opens_locked_desktop_behind_curtain_and_relocks_on_close() async throws {
        let mac = FakeDesktopMac()
        mac.unlockEnabled = true
        mac.screen.locked = true
        mac.screen.passwordlessUnlockAvailable = true

        let server = RemoteHostServer(
            registry: TerminalSessionRegistry(),
            identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
            localName: "Studio", localID: UUID(), advertises: false,
            desktopEnvironment: mac.environment()
        )
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)

        let client = try await pairAndConnect(server: server, name: "Jacky的MacBook")
        defer { client.disconnect() }

        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.screen.autoUnlockCalls, 1, "锁屏连入应自动触发免密码解锁")
        XCTAssertEqual(mac.screen.curtainedAtAutoUnlockTrigger, [true], "触发解锁前必须先挂上幕帘防闪露")
        XCTAssertFalse(mac.screen.isLocked, "Mac 应已自动解锁")
        XCTAssertTrue(mac.screen.isCurtained, "物理屏应保持幕帘遮挡")
        XCTAssertEqual(session.lockPrompt(macName: "Studio"), .none, "主控端不再弹出密码框")

        // 远控结束：自动重新锁屏并撤掉幕帘。
        session.stop()
        let relocked = await waitUntil { mac.screen.isLocked && !mac.screen.isCurtained && mac.screen.lockScreenCalls == 1 }
        XCTAssertTrue(relocked, "断开后应自动锁屏并撤掉幕帘")
    }

    /// 换显示器是先停旧流再开新流：锁屏要过一会儿才生效，新流赶在前面到时也得等它锁上、再走插件解锁，不能让人输密码。
    @MainActor
    func test_switching_display_waits_for_relock_then_unlocks_without_password() async throws {
        let mac = FakeDesktopMac()
        mac.unlockEnabled = true
        mac.screen.locked = true
        mac.screen.passwordlessUnlockAvailable = true
        mac.screen.lockDelay = .milliseconds(200)
        mac.hasSecondDisplay = true

        let server = RemoteHostServer(
            registry: TerminalSessionRegistry(),
            identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
            localName: "Studio", localID: UUID(), advertises: false,
            desktopEnvironment: mac.environment()
        )
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)

        let client = try await pairAndConnect(server: server, name: "iPhone Duo")
        defer { client.disconnect() }

        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        await session.start()
        XCTAssertEqual(mac.screen.autoUnlockCalls, 1)

        await session.switchDisplay(to: 9)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.screen.lockScreenCalls, 1, "换显示器时照旧先锁屏")
        XCTAssertEqual(mac.screen.autoUnlockCalls, 2, "锁屏生效后应再用插件解开")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(mac.screen.isLocked, "晚到的锁屏不能把 Mac 留在密码框")
        XCTAssertTrue(mac.screen.isCurtained)
        XCTAssertEqual(session.lockPrompt(macName: "Studio"), .none)

        // 真的结束时照样锁回去。
        session.stop()
        let relocked = await waitUntil { mac.screen.isLocked && !mac.screen.isCurtained }
        XCTAssertTrue(relocked)
        XCTAssertEqual(mac.screen.lockScreenCalls, 2)
    }

    /// 窗口模式里换看另一个窗口：晚到的锁屏不能让新窗口停在原来的大小。
    /// 2026-12-29 真机：要 1303×961，开流后 0.2 秒锁屏才生效，窗口一直是 2304×1200，手机上下留着大黑边。
    @MainActor
    func test_switching_window_waits_for_relock_then_fits_the_new_window() async throws {
        let mac = FakeDesktopMac()
        mac.unlockEnabled = true
        mac.lockFollowsScreen = true
        mac.fitRefusedWhileLocked = true
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        // 真机上调一次要一百多毫秒，锁屏正好落在这中间。
        mac.fitDelay = .milliseconds(150)
        mac.screen.locked = true
        mac.screen.passwordlessUnlockAvailable = true
        mac.screen.lockDelay = .milliseconds(100)
        mac.windows = [
            (id: 41, app: "Claude", title: "Claude", bounds: CGRect(x: 0, y: 30, width: 780, height: 480)),
            (id: 42, app: "Codex", title: "Codex", bounds: CGRect(x: 0, y: 30, width: 800, height: 500))
        ]

        let server = RemoteHostServer(
            registry: TerminalSessionRegistry(),
            identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
            localName: "Studio", localID: UUID(), advertises: false,
            desktopEnvironment: mac.environment()
        )
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)

        let client = try await pairAndConnect(server: server, name: "iPhone Duo")
        defer { client.disconnect() }

        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        defer { session.stop() }
        let fit = CGSize(width: 400, height: 300)
        await session.switchWindow(to: 41, fit: fit)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.windows[0].bounds.size, fit)

        await session.switchWindow(to: 42, fit: fit)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.screen.lockScreenCalls, 1, "换窗口时照旧先锁屏")
        XCTAssertEqual(mac.screen.autoUnlockCalls, 2, "锁屏生效后应再用插件解开")
        XCTAssertFalse(mac.screen.isLocked)
        XCTAssertTrue(mac.refusedFits.isEmpty, "不能赶在锁屏中间调大小：\(mac.refusedFits)")
        XCTAssertEqual(mac.windows[1].bounds.size, fit, "新窗口应调成手机要的大小")
        XCTAssertEqual(session.info?.displayWidth, 400)
        XCTAssertEqual(session.info?.displayHeight, 300)
        let restored = await waitUntil { mac.windows[0].bounds.size == CGSize(width: 780, height: 480) }
        XCTAssertTrue(restored, "换走的窗口应放回原来的大小：\(mac.windows[0].bounds)")
    }

    /// 锁屏一直没生效：等到上限就继续开流，不能卡住。
    @MainActor
    func test_pending_relock_wait_gives_up_when_lock_never_lands() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = false
        mac.screen.lockDelay = .seconds(60)
        let server = RemoteHostServer(
            registry: TerminalSessionRegistry(),
            identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
            localName: "Studio", localID: UUID(), advertises: false,
            desktopEnvironment: mac.environment()
        )
        let clock = ContinuousClock()
        let idle = clock.now
        await server.waitForPendingSelfLock()
        XCTAssertLessThan(clock.now - idle, .milliseconds(200), "没在锁屏时不用等")

        server.lockAndDisableCurtainFromServer(mac.screen)
        let started = clock.now
        await server.waitForPendingSelfLock()
        XCTAssertGreaterThanOrEqual(clock.now - started, .milliseconds(1500))
        XCTAssertLessThan(clock.now - started, .seconds(5))
        XCTAssertNil(server.pendingSelfLockSince, "等过一次就清掉，下次开流不再等")
    }

    @MainActor
    func test_concurrent_streams_coalesce_auto_unlock_and_keep_curtain_until_last_stream_stops() async throws {
        let mac = FakeDesktopMac()
        mac.unlockEnabled = true
        mac.screen.locked = true
        mac.screen.passwordlessUnlockAvailable = true
        mac.windows = [
            (id: 101, app: "Safari", title: "A", bounds: CGRect(x: 0, y: 30, width: 800, height: 600)),
            (id: 102, app: "Terminal", title: "B", bounds: CGRect(x: 50, y: 50, width: 800, height: 600)),
        ]

        let server = RemoteHostServer(
            registry: TerminalSessionRegistry(),
            identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
            localName: "Studio", localID: UUID(), advertises: false,
            desktopEnvironment: mac.environment()
        )
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)

        let client = try await pairAndConnect(server: server, name: "Jacky的MacBook")
        defer { client.disconnect() }

        let s1 = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600, windowID: 101)
        let s2 = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600, windowID: 102)
        async let start1: Void = s1.start()
        async let start2: Void = s2.start()
        _ = await (start1, start2)

        XCTAssertEqual(s1.state, .streaming)
        XCTAssertEqual(s2.state, .streaming)
        XCTAssertEqual(mac.screen.autoUnlockCalls, 1, "双流并发开流应单飞合并为一次自动解锁")
        XCTAssertTrue(mac.screen.isCurtained, "并发开流不能互相撤掉已解锁桌面的幕帘")

        // 停掉第一路，第二路还在看：不能提前锁屏或撤幕帘。
        s1.stop()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(mac.screen.isLocked)
        XCTAssertTrue(mac.screen.isCurtained)

        // 停掉最后一路：立即锁屏并撤幕帘。
        s2.stop()
        let relocked = await waitUntil { mac.screen.isLocked && !mac.screen.isCurtained }
        XCTAssertTrue(relocked)
    }

    @MainActor
    func test_old_host_without_locked_window_direct_feature_still_shows_unlock_prompt() async throws {
        let mac = FakeDesktopMac()
        mac.unlockEnabled = true
        mac.screenLocked = true
        mac.screen.locked = true
        mac.windows = [(id: 42, app: "Notes", title: "Notes", bounds: CGRect(x: 0, y: 30, width: 800, height: 500))]
        let legacyFeatures = RemoteConstants.localFeatures.filter { $0 != RemoteFeature.desktopLockedWindowDirect }

        let server = RemoteHostServer(
            registry: TerminalSessionRegistry(),
            identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
            localName: "OldMac", localID: UUID(), advertises: false,
            localFeatures: legacyFeatures,
            desktopEnvironment: mac.environment()
        )
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)

        let client = try await pairAndConnect(server: server, name: "NewClient")
        defer { client.disconnect() }
        XCTAssertFalse(client.supportsLockedWindowDirect)

        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600, windowID: 42)
        defer { session.stop() }
        await session.start()
        let locked = await waitUntil { session.screen.locked }
        XCTAssertTrue(locked)
        XCTAssertEqual(session.lockPrompt(macName: "OldMac"), .unlock,
                       "连旧版被控端（无 desktop-locked-window-direct）锁屏单窗口必须继续显示解锁入口，避免死锁")
    }

    @MainActor
    func test_local_curtain_release_starts_cooldown_so_reconnect_does_not_immediately_reunlock() async throws {
        let mac = FakeDesktopMac()
        mac.unlockEnabled = true
        mac.screen.locked = true
        mac.screen.passwordlessUnlockAvailable = true

        let server = RemoteHostServer(
            registry: TerminalSessionRegistry(),
            identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
            localName: "Studio", localID: UUID(), advertises: false,
            desktopEnvironment: mac.environment()
        )
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)

        let client = try await pairAndConnect(server: server, name: "iPhone")
        defer { client.disconnect() }

        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        await session.start()
        XCTAssertEqual(mac.screen.autoUnlockCalls, 1)
        XCTAssertFalse(mac.screen.isLocked)

        // 走到 Mac 跟前的人点击了幕帘：立刻锁屏、断开流并进入冷却期。
        mac.screen.fireLocalRelease()
        let lockedBack = await waitUntil { mac.screen.isLocked && !mac.screen.isCurtained }
        XCTAssertTrue(lockedBack)
        XCTAssertTrue(server.inLocalCurtainReleaseCooldown)

        // 冷却期内手机自动重连：绝不立刻把 Mac 又解开。
        let retry = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        defer { retry.stop() }
        await retry.start()
        XCTAssertEqual(mac.screen.autoUnlockCalls, 1, "本机点击幕帘后的冷却期内不应再次自动解锁")
        XCTAssertTrue(mac.screen.isLocked)
    }

    // MARK: - 夹具

    @MainActor
    private func pairAndConnect(server: RemoteHostServer, name: String) async throws -> RemoteMacClient {
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: name,
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        let port = try XCTUnwrap(server.port)
        let client = RemoteMacClient(
            macName: server.localName,
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            identity: identity
        )
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        return client
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 4) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return true
    }
}
