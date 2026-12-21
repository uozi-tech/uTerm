import Foundation
import SwiftData
import SwiftUI
import UIKit
import VideoToolbox
import XCTest
@testable import uTermMobile

/// 命令面板的筛选按 `localizedStandardContains`：忽略大小写与变音（改前是 `lowercased().contains`，「cafe」搜不到「Café」）。
@MainActor
final class CommandPaletteMatchTests: XCTestCase {
    private func host(_ name: String) -> ServerProfile {
        let host = ServerProfile()
        host.name = name
        host.host = "10.0.0.1"
        return host
    }

    private func hosts(matching query: String, in hosts: [ServerProfile]) -> [String] {
        PaletteMemo().results(query: query, hosts: hosts, commands: [], keys: [], groups: []).hosts.map(\.name)
    }

    func testIgnoresDiacriticsAndCase() {
        let all = [host("Café Prod"), host("staging")]
        XCTAssertEqual(hosts(matching: "cafe", in: all), ["Café Prod"])
        XCTAssertEqual(hosts(matching: "CAFÉ", in: all), ["Café Prod"])
        XCTAssertEqual(hosts(matching: "STAG", in: all), ["staging"])
    }

    func testEmptyQueryKeepsEverything() {
        let all = [host("a"), host("b")]
        XCTAssertEqual(hosts(matching: "", in: all), ["a", "b"])
    }

    func testNoMatch() {
        XCTAssertEqual(hosts(matching: "zzz", in: [host("prod")]), [])
    }
}

/// 已知主机指纹页：左滑删除只在 `List` 里生效，所以这里钉的是它真的是列表、数据变了会跟。
/// 滑动手势本身合成不了，走不到确认框。
@MainActor
final class FingerprintsListTests: XCTestCase {
    private func collectionView(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        for child in view.subviews {
            if let found = collectionView(in: child) { return found }
        }
        return nil
    }

    func testRowsAreInASwipeableListAndFollowTheStore() async throws {
        defer { MobileProbeWindow.closeAll() }
        let container = try MobileFixtures.emptyContainer()
        let known = KnownHost()
        known.host = "10.0.0.1"
        known.keyTypeRaw = "ssh-ed25519"
        known.fingerprint = "SHA256:abc"
        container.mainContext.insert(known)
        try container.mainContext.save()

        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 700), placement: .visibleOnScreen,
                                                 rootView: NavigationStack { FingerprintsView() }.modelContainer(container))
        try await Task.sleep(for: .milliseconds(500))
        let list = try XCTUnwrap(collectionView(in: window), "swipeActions 只在 List 里生效")
        XCTAssertEqual(list.numberOfItems(inSection: 0), 1)

        container.mainContext.delete(known)
        try container.mainContext.save()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(collectionView(in: window), "删光了显示空状态")
    }
}

/// 分组色块只有颜色，读屏靠 `GroupColorName` 念名字：色板里每一种都要有自己的名字，
/// 不能落到「自定义颜色」，也不能两种念成同一个。
final class GroupColorNameTests: XCTestCase {
    func testEveryPaletteColorHasItsOwnName() {
        let fallback = GroupColorName.name(hex: "#000000")
        let names = ServerGroup.palette.map { GroupColorName.name(hex: $0) }
        XCTAssertFalse(names.contains(fallback), "色板里的颜色落到了「自定义颜色」：\(names)")
        XCTAssertEqual(Set(names).count, ServerGroup.palette.count, "色板里有两种颜色同名：\(names)")
    }

    func testHexCaseDoesNotMatter() {
        XCTAssertEqual(GroupColorName.name(hex: "#F87171"), GroupColorName.name(hex: "#f87171"))
    }
}

/// 首启（还没用过本地网络）时，主机卡片的在线探测不能碰局域网地址：那会弹「本地网络」授权（7df5a09a 的初衷）。
@MainActor
final class LocalNetworkProbeGateTests: XCTestCase {

    func test_background_probe_skips_lan_hosts_until_local_network_was_used() throws {
        let suite = "LocalNetworkProbeGateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(LocalNetworkUse.allowsBackgroundProbe(host: "192.168.1.10", defaults: defaults))
        XCTAssertFalse(LocalNetworkUse.allowsBackgroundProbe(host: "nas.local", defaults: defaults))
        XCTAssertTrue(LocalNetworkUse.allowsBackgroundProbe(host: "github.com", defaults: defaults))

        defaults.set(true, forKey: DefaultsKey.lanSyncReceiverActivated)
        XCTAssertTrue(LocalNetworkUse.allowsBackgroundProbe(host: "192.168.1.10", defaults: defaults))
    }

    func test_monitor_does_not_probe_disallowed_hosts() async {
        let probed = ProbeLog()
        let monitor = HostReachabilityMonitor(probe: { await probed.add($0.host); return true },
                                              allowsProbe: { !LocalNetworkUse.mayBeLocal($0.host) })
        let lan = Task { await monitor.watch(HostEndpointKey(host: "192.168.1.10", port: 22)) }
        let wan = Task { await monitor.watch(HostEndpointKey(host: "example.com", port: 22)) }
        try? await Task.sleep(for: .milliseconds(300))
        lan.cancel()
        wan.cancel()
        let hosts = await probed.hosts
        XCTAssertEqual(hosts, ["example.com"])
    }
}

private actor ProbeLog {
    private(set) var hosts: [String] = []
    func add(_ host: String) { hosts.append(host) }
}

/// 系统菜单必须走 `MMenu` / `mContextMenu`：直接写 `Menu` / `.contextMenu` 会继承根视图的 tint，
/// 图标被染成强调色，和文字对不上（典型是「删除」红字配蓝图标）。
///
/// 渲染结果由系统菜单决定，单测里读不到颜色，所以这里守的是调用方式。
final class MMenuTintLintTests: XCTestCase {
    func testMobileMenusResetInheritedTint() throws {
        let root = testRepoRoot()
            .appendingPathComponent("uTermMobile")
        let pattern = try NSRegularExpression(pattern: #"(?<![A-Za-z])Menu\s*(\{|\()|\.contextMenu\b"#)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))

        var scanned = 0
        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            scanned += 1
            guard url.lastPathComponent != "MMenu.swift" else { continue }
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = line.components(separatedBy: "//")[0]
                let range = NSRange(code.startIndex..., in: code)
                if pattern.firstMatch(in: code, range: range) != nil {
                    offenders.append("\(url.lastPathComponent):\(index + 1)")
                }
            }
        }

        XCTAssertGreaterThan(scanned, 50, "没扫到源码，路径可能不对：\(root.path)")
        XCTAssertEqual(offenders, [], "改用 MMenu / mContextMenu")
    }
}

/// 在 Mac 上新开终端前问开在哪：主目录 + 最近的工作区，路径缩写成 `~`，点哪个回哪个。
@MainActor
final class MacWorkspaceDialogTests: XCTestCase {
    private struct Harness: View {
        let workspaces: RemoteLocalWorkspaces
        let onPick: (String?) -> Void

        @State private var choices: RemoteLocalWorkspaces?

        var body: some View {
            Color.clear
                .macWorkspaceDialog($choices, onPick: onPick)
                .task {
                    try? await Task.sleep(for: .milliseconds(300))
                    choices = workspaces
                }
        }
    }

    func testDialogListsHomeAndRecentDirectories() async throws {
        defer { MobileProbeWindow.closeAll() }
        let workspaces = RemoteLocalWorkspaces(requestID: UUID(), home: "/Users/me",
                                               directories: ["/Users/me/Workspace/uTerm", "/opt/app"])
        let root = Harness(workspaces: workspaces, onPick: { _ in }).environment(\.mAccent, M.accentInk)
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 402, height: 874),
                                                 placement: .visibleOnScreen,
                                                 isolateHost: true, rootView: root)
        let controller = try XCTUnwrap(window.rootViewController)
        var dialog: UIViewController?
        for _ in 0..<50 where dialog == nil {
            try await Task.sleep(for: .milliseconds(100))
            dialog = controller.presentedViewController
        }
        let presented = try XCTUnwrap(dialog, "选择框没有弹出来")
        defer { presented.dismiss(animated: false) }
        let alert = try XCTUnwrap(presented as? UIAlertController, "\(type(of: presented))")
        XCTAssertEqual(alert.title, "在哪个目录打开？")
        XCTAssertEqual(alert.actions.map(\.title), ["主目录", "~/Workspace/uTerm", "/opt/app", "取消"])
    }
}

/// iOS 设置根页的分区组装与「连接」页的预设档（纯数据，不建界面）。
@MainActor
final class MobileSettingsSectionsTests: XCTestCase {
    /// iOS 可用的每个分区在根页恰好出现一次，mac 专属的分区不出现。
    func testRootPageAssemblesEveryIOSSectionOnce() {
        let order = SettingsScreen.sectionOrder
        XCTAssertEqual(Set(order).count, order.count, "根页有重复分区：\(order)")
        let expected = SettingsSection.allCases.filter { $0.availability.includes(.iOS) }
        XCTAssertEqual(Set(order), Set(expected))
        XCTAssertFalse(order.contains(.general))
        XCTAssertFalse(order.contains(.cli))
        XCTAssertEqual(order.last, .about, "「关于」排在最后（版权之前）")
    }

    /// 预设档必须包含同步清单里的默认值，否则缺键时菜单显示的是一个选不回来的值。
    func testConnectionPresetsIncludeDefaults() {
        XCTAssertTrue(ConnectionPresentation.timeoutOptions.contains(30))
        XCTAssertEqual(ConnectionPresentation.defaultTimeout, 30)
        XCTAssertTrue(SSHHostKeyPolicy.allCases.contains(.ask))
        XCTAssertTrue(ConnectionPresentation.sftpConcurrencyOptions.contains(4))
        XCTAssertEqual(ConnectionPresentation.defaultSFTPConcurrency, 4)
    }

    /// 预设档升序、无重复（菜单按这个顺序列）。
    func testConnectionPresetsAreSortedAndUnique() {
        for options in [ConnectionPresentation.timeoutOptions, ConnectionPresentation.sftpConcurrencyOptions] {
            XCTAssertEqual(options, options.sorted())
            XCTAssertEqual(Set(options).count, options.count)
        }
    }

    func testNonPresetValuesStillGetALabel() {
        XCTAssertEqual(ConnectionPresentation.timeoutLabel(45), "45 秒")
        XCTAssertEqual(ConnectionPresentation.sftpConcurrencyLabel(64), "64 个")
        XCTAssertEqual(ChatRetentionPresentation.label(for: 7), "7 天")
    }
}

/// 远程桌面的省电规则：什么时候让屏幕常亮、什么时候不再每秒刷读数、硬解会话被系统收走后能重建。
@MainActor
final class RemoteDesktopPowerTests: XCTestCase {
    /// 连接中、看画面中、重连中都常亮：静静看着的人不该被锁屏，短暂断线也不该。
    func testScreenStaysAwakeWhileStreamingOrTryingTo() {
        XCTAssertTrue(RemoteDesktopScreen.keepsScreenAwake(nil), "会话还没建好")
        XCTAssertTrue(RemoteDesktopScreen.keepsScreenAwake(.idle))
        XCTAssertTrue(RemoteDesktopScreen.keepsScreenAwake(.connecting))
        XCTAssertTrue(RemoteDesktopScreen.keepsScreenAwake(.streaming))
        XCTAssertTrue(RemoteDesktopScreen.keepsScreenAwake(.reconnecting("断开")))
    }

    /// 停在失败 / 已结束 / Mac 太旧的页面上：要人处理，屏幕交还系统按设置自动锁。
    func testScreenIsReleasedOnPagesThatNeedTheUser() {
        XCTAssertFalse(RemoteDesktopScreen.keepsScreenAwake(.failed("连不上")))
        XCTAssertFalse(RemoteDesktopScreen.keepsScreenAwake(.ended("已在 Mac 上断开")))
        XCTAssertFalse(RemoteDesktopScreen.keepsScreenAwake(.unsupported))
    }

    /// 读数计时器在这些状态下停掉（重试会重新起）。
    func testTerminalStatesAreExactlyTheOnesThatWaitForTheUser() {
        let terminal: [RemoteDesktopSession.State] = [.failed("x"), .ended("x"), .unsupported]
        let live: [RemoteDesktopSession.State] = [.idle, .connecting, .streaming, .reconnecting("x")]
        XCTAssertTrue(terminal.allSatisfy(\.isTerminal))
        XCTAssertFalse(live.contains(where: \.isTerminal))
    }

    /// iOS 在后台收走硬解会话后每次解码都报 kVTInvalidSessionErr：只有这个错要扔掉会话重建，
    /// 其他解码错误（参考断了、坏帧）照旧等关键帧、会话留着用。
    func testOnlyAnInvalidatedDecoderSessionIsRebuilt() {
        XCTAssertTrue(RemoteVideoDecoder.sessionIsGone(RemoteVideoDecodeError.decode(kVTInvalidSessionErr)))
        XCTAssertFalse(RemoteVideoDecoder.sessionIsGone(RemoteVideoDecodeError.decode(-12909)))
        XCTAssertFalse(RemoteVideoDecoder.sessionIsGone(RemoteVideoDecodeError.needsKeyframe))
        XCTAssertFalse(RemoteVideoDecoder.sessionIsGone(RemoteVideoDecodeError.session(kVTInvalidSessionErr)))
    }
}

/// 配对向导的纯逻辑：从粘贴来的文字里取邀请、各页能不能返回。
final class RemotePairingWizardTests: XCTestCase {
    private func invitation() -> RemotePairingInvitation {
        RemotePairingInvitation(macID: UUID(), macName: "书房的 Mac", macKey: Data(repeating: 7, count: 32),
                                token: RemotePairingInvitation.newToken(), relay: nil)
    }

    func testFindsInvitationInBareLink() {
        let invitation = invitation()
        XCTAssertEqual(RemotePairingWizardLink.invitation(in: "  \(invitation.url.absoluteString)\n"), invitation)
    }

    func testFindsInvitationInsideForwardedText() {
        let invitation = invitation()
        let text = "用这个链接配对：\n\(invitation.url.absoluteString) 10 分钟内有效"
        XCTAssertEqual(RemotePairingWizardLink.invitation(in: text), invitation, "聊天里转发时常带一句话")
    }

    func testRejectsOtherText() {
        XCTAssertNil(RemotePairingWizardLink.invitation(in: ""))
        XCTAssertNil(RemotePairingWizardLink.invitation(in: "https://example.com/pair?v=1"))
        XCTAssertNil(RemotePairingWizardLink.invitation(in: "uterm://pair?v=1&d=not-a-uuid"))
    }

    func testOnlyMethodPagesGoBack() {
        XCTAssertFalse(RemotePairingWizardStep.methods.canGoBack)
        XCTAssertTrue(RemotePairingWizardStep.nearby.canGoBack)
        XCTAssertTrue(RemotePairingWizardStep.scan.canGoBack)
        XCTAssertTrue(RemotePairingWizardStep.link.canGoBack)
        XCTAssertFalse(RemotePairingWizardStep.connect("mac").canGoBack, "配对已经记下：只能完成或重试")
    }
}

/// 前置 VPN 不按 App Store 地区关掉：中国区商店的 iPhone 上，经 VPN 的主机照样能建隧道、在线圆点照样经隧道探。
///
/// 回归：2026-12 起 iOS 版在中国区商店下载的一律报「这个地区的 uTerm 不提供 VPN 功能」，`VPNConnector.configuration`
/// 还没读钥匙串就抛错，在线探测不到 1 ms 判离线（Duo 实测）；Mac 不走商店分发，同一台主机显示在线。
/// 要在中国区账号的真机上跑才分得出新旧行为（模拟器 / 别的地区本来就放行）。
final class VPNRegionAvailabilityTests: XCTestCase {
    private struct Secrets: KeychainReading, Sendable {
        func load(profileID: UUID, kind: SecretKind) throws -> String? { "secret" }
    }

    func testConfigurationIsBuiltRegardlessOfStorefront() async throws {
        let vpn = VPNSnapshot(name: "region", kind: .ikev2SharedSecret, server: "203.0.113.1")
        do {
            _ = try await VPNConnector.configuration(for: vpn, keychain: Secrets())
        } catch {
            XCTFail("组 VPN 协商参数失败：\(error.localizedDescription)")
        }
    }
}

@MainActor
final class MarkdownCoreSmokeTests: XCTestCase {
    func test_lays_out_and_draws_a_frame() throws {
        try MarkdownCoreSmokeProbe.verifyFrameDraw()
    }
}
