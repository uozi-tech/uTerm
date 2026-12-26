import AgentKit
import SwiftUI
import SwiftData
import UIKit
import XCTest
@testable import uTermMobile

/// 样式画廊：把每个页面按「设备形态 × 日 / 夜」挂起来截图，供人眼核对样式与 iPhone Duo 适配。
///
/// 这不是闸门：只在设置了环境变量 `UTERM_STYLE_SHOTS_DIR` 时才跑（`xcodebuild test` 里写成
/// `TEST_RUNNER_UTERM_STYLE_SHOTS_DIR=/path`），否则整条 `XCTSkip`，不拖慢 `make test-mobile`。
///
/// ## 设备形态
///
/// iPhone Duo（iPhone19,4，iOS 27.1 起）是一台横向对折的折叠屏：
/// - **外屏（合起）**：1398×2034 px @3x = **466×678pt**，灵动岛与状态栏在**侧边**，
///   只有远离铰链一侧是大圆角（59 / 8）；
/// - **内屏（展开）**：2007×2853 px @3x = **669×951pt**，宽度落进常规（regular）水平尺寸类；
/// - **内屏分屏**：iOS 27 把 iPad 的 Split View 搬了过来，两个 app 并排时每边约 **330pt**，
///   比 iPhone SE（375pt）还窄，必须按紧凑尺寸类排。
///
/// 探针窗口关掉了安全区（见 `MobileProbeWindow.make`），所以这里只核对内容排版与配色；
/// 侧边灵动岛 / 圆角等安全区行为以模拟器整机截图为准。
@MainActor
final class StyleGalleryTests: XCTestCase {

    private struct Device {
        let name: String
        let size: CGSize
        let hSize: UserInterfaceSizeClass
    }

    private static let devices: [Device] = [
        Device(name: "duo-folded", size: CGSize(width: 466, height: 678), hSize: .compact),
        Device(name: "duo-unfolded", size: CGSize(width: 669, height: 951), hSize: .regular),
        Device(name: "duo-split", size: CGSize(width: 330, height: 951), hSize: .compact),
        Device(name: "iphone", size: CGSize(width: 402, height: 874), hSize: .compact),
        Device(name: "ipad", size: CGSize(width: 820, height: 1180), hSize: .regular),
    ]

    private var outputDir: URL!
    /// `UTERM_STYLE_SHOTS_DYNAMIC_TYPE=xxxLarge` 之类：按这一档「文字大小」截（文件名带上档位），核大字号下的排版。
    private var dynamicType: (size: DynamicTypeSize, name: String)?

    // async 版 setUp 跑在主 actor 上；同步版是 nonisolated，写不了 outputDir。
    override func setUp() async throws {
        try await super.setUp()
        guard let dir = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"], !dir.isEmpty else {
            throw XCTSkip("未设置 UTERM_STYLE_SHOTS_DIR：样式画廊只按需跑")
        }
        outputDir = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        if let name = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DYNAMIC_TYPE"], !name.isEmpty {
            let size = try XCTUnwrap(DynamicTypeSize.allCases.first { "\($0)" == name }, "不认识的档位：\(name)")
            dynamicType = (size, name)
            AppTextScale.shared.dynamicTypeSize = size
        }
    }

    override func tearDown() async throws {
        AppTextScale.shared.dynamicTypeSize = .large
        try await super.tearDown()
    }

    // MARK: - 挂载与截图

    /// 挂一屏、等它排完版、按日 / 夜各截一张。返回成功写出的张数。
    @discardableResult
    private func shoot<V: View>(_ name: String, on device: Device,
                                settle: Duration = .milliseconds(350),
                                _ view: () -> V) async throws -> Int {
        var written = 0
        let readable = MarkdownDocumentMetalLayer.readableForTests
        MarkdownDocumentMetalLayer.readableForTests = true
        defer { MarkdownDocumentMetalLayer.readableForTests = readable }
        for style in [UIUserInterfaceStyle.light, .dark] {
            // 宿主 App 的场景跟着模拟器的外观走（常是深色），只改探针窗口的 `overrideUserInterfaceStyle` 截出来的
            // 浅色版仍是深色的（两张逐字节相同）：SwiftUI 这一层再明说一次。
            let root = view()
                .environment(\.colorScheme, style == .dark ? .dark : .light)
                .environment(\.horizontalSizeClass, device.hSize)
                .environment(\.mAccent, M.accentInk)
                .environment(\.dynamicTypeSize, dynamicType?.size ?? .large)
                .tint(M.accentInk)
                .frame(width: device.size.width, height: device.size.height)
            let (window, host) = MobileProbeWindow.make(size: device.size, rootView: root)
            window.overrideUserInterfaceStyle = style
            host.view.backgroundColor = style == .dark ? .black : .white
            host.view.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(for: settle)
            host.view.layoutIfNeeded()
            CATransaction.flush()

            let renderer = UIGraphicsImageRenderer(bounds: host.view.bounds)
            let png = renderer.pngData { context in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                // Metal 画的文档（会话记录、Markdown 预览）`drawHierarchy` 拍不到：读回核心最后那一帧贴上去。
                for document in host.view.metalDocuments() where document.window != nil {
                    guard let image = MetalShot(document.canvasLayer)?.image() else { continue }
                    let frame = document.convert(document.bounds, to: host.view)
                    context.cgContext.saveGState()
                    context.cgContext.translateBy(x: frame.minX, y: frame.maxY)
                    context.cgContext.scaleBy(x: 1, y: -1)
                    context.cgContext.draw(image, in: CGRect(origin: .zero, size: frame.size))
                    context.cgContext.restoreGState()
                }
            }
            let file = outputDir.appendingPathComponent(
                "\(name)-\(device.name)-\(style == .dark ? "dark" : "light")\(dynamicType.map { "-\($0.name)" } ?? "").png")
            try png.write(to: file)
            written += 1
            MobileProbeWindow.close(window)
        }
        XCTAssertEqual(written, 2, "\(name) @ \(device.name)")
        return written
    }

    private func store(tab: MTab) -> MobileStore {
        let s = MobileStore()
        s.tab = tab
        return s
    }

    /// 工作区展开（盖住标签栏）的 store。
    private func workspaceStore() -> MobileStore {
        let s = MobileStore()
        s.showWorkspace = true
        return s
    }

    private func lanSync(_ c: ModelContainer) -> LANSyncCoordinator {
        LANSyncCoordinator(role: .receiver, preferences: SharedPreferencesSync(),
                           dataStore: LANSyncDataStore(container: c))
    }

    /// Code 页挂在真的外壳里（底部标签栏选在 Code，同 App）：看得到标签栏里的 Code、页头的主机切换，窄屏进到详情时
    /// 两条栏都让开。
    private func codeShell(_ workspace: MobileWorkspace, container c: ModelContainer, relay: HostKeyChallengeRelay,
                           defaults: UserDefaults) -> some View {
        let directory = RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()), defaults: defaults)
        if defaults.string(forKey: "RemoteDebugEndpoint") != nil { directory.activate() }
        return MobileTabShell()
            .environment(store(tab: .code))
            .environment(workspace)
            .environment(relay)
            .environment(TerminalActivityCenter())
            .environment(lanSync(c))
            .environment(directory)
            .environment(CloudKitSyncMonitor())
            .modelContainer(c)
            .defaultAppStorage(defaults)
    }

    // MARK: - 列表类屏（@Query 驱动）

    func testListScreens() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.modelContainer(seed: .smoke)
        let sync = CloudKitSyncMonitor()
        let lan = lanSync(c)

        for device in Self.devices {
            try await shoot("hosts", on: device) {
                HomeScreen().environment(store(tab: .home)).modelContainer(c)
            }
            // 工作区收起、仍有会话开着：首页的「继续」里列出来。
            try await shoot("hosts-with-sessions", on: device) {
                let workspace = MobileWorkspace()
                if let host = MobileFixtures.firstServer(in: c) { workspace.open(.files(FileTab(host: host))) }
                return HomeScreen()
                    .environment(store(tab: .home))
                    .environment(workspace)
                    .modelContainer(c)
            }
            try await shoot("commands", on: device) {
                CommandsScreen().environment(store(tab: .commands)).modelContainer(c)
            }
            try await shoot("settings", on: device) {
                SettingsScreen()
                    .environment(store(tab: .settings))
                    .environment(sync)
                    .environment(lan)
                    .environment(RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())))
                    .modelContainer(c)
            }
            try await shoot("keys", on: device) {
                NavigationStack { KeysScreen() }.modelContainer(c)
            }
            try await shoot("groups", on: device) {
                NavigationStack { GroupsScreen() }.modelContainer(c)
            }
            try await shoot("fingerprints", on: device) {
                NavigationStack { FingerprintsView() }.modelContainer(c)
            }
            try await shoot("palette", on: device) {
                CommandPaletteView().environment(store(tab: .home)).modelContainer(c)
            }
        }
    }

    // MARK: - 抽屉 / 表单

    func testSheets() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.modelContainer(seed: .smoke)
        let host = try XCTUnwrap(MobileFixtures.firstServer(in: c))
        let cmd = try XCTUnwrap(try c.mainContext.fetch(FetchDescriptor<QuickCommand>()).first)

        for device in Self.devices {
            try await shoot("host-sheet", on: device) {
                HostSheet(host: host, onConnect: {}, onSFTP: {}, onEdit: {}).modelContainer(c)
            }
            try await shoot("host-form", on: device) {
                HostFormSheet(host: host).modelContainer(c)
            }
            // 密钥认证：表单里只有一行「密钥 › 名字」，全部密钥在点进去的那一页。
            let keys = try c.mainContext.fetch(FetchDescriptor<SSHKey>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)]))
            let keyHost = try XCTUnwrap(try c.mainContext.fetch(FetchDescriptor<ServerProfile>()).last)
            keyHost.authMethod = .privateKey
            keyHost.keyID = keys.dropFirst().first?.id
            try await shoot("host-form-key", on: device) {
                HostFormSheet(host: keyHost).modelContainer(c)
            }
            try await shoot("host-form-key-picker", on: device) {
                NavigationStack {
                    HostKeyPickerScreen(keys: keys, selection: .constant(keyHost.keyID))
                }
            }
            try await shoot("command-detail", on: device) {
                NavigationStack { QuickCommandDetailView(cmd: cmd) }
                    .environment(store(tab: .commands))
                    .modelContainer(c)
            }
        }
    }

    // MARK: - 终端会话（假传输，真终端视图）

    func testTerminalSession() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.modelContainer(seed: .smoke)
        let hosts = Array(try c.mainContext.fetch(
            FetchDescriptor<ServerProfile>(sortBy: [SortDescriptor(\.sortOrder)])).filter { !$0.sftpOnly }.prefix(3))
        let relay = HostKeyChallengeRelay()

        for device in Self.devices {
            let (sessions, _) = MobileFakeTerminal.sessions(
                count: 2, hosts: hosts, script: .interactive(seconds: 2), container: c, relay: relay)
            for tab in sessions.terminalTabs { await MobileFakeTerminal.waitUntilConnected(tab.controller) }
            try await shoot("terminal-session", on: device, settle: .milliseconds(900)) {
                WorkspaceScreen()
                    .environment(workspaceStore())
                    .environment(relay)
                    .environment(sessions)
                    .modelContainer(c)
            }
            for tab in sessions.terminalTabs { tab.controller.close() }
        }
    }

    /// Duo 状态栏在侧边一列（外屏竖握、展开横屏）：AI 与分屏竖排在侧列里，标签条整条留给标签。
    /// 探针窗口没有安全区，这里把侧列当成工作区右边的一块空白、把量到的系统 UI 几何直接注入（`mChrome`）。
    /// 文件名 `terminal-side-…`：`plain` 是终端模式，`agent` 是前台标签切到 Agent，`split` 是分屏中。
    func testTerminalSideColumn() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.modelContainer(seed: .smoke)
        let hosts = Array(try c.mainContext.fetch(
            FetchDescriptor<ServerProfile>(sortBy: [SortDescriptor(\.sortOrder)])).filter { !$0.sftpOnly }.prefix(3))
        let relay = HostKeyChallengeRelay()
        let column: CGFloat = 84
        let devices = [
            Device(name: "duo-folded", size: CGSize(width: 466, height: 678), hSize: .compact),
            Device(name: "duo-unfolded-landscape", size: CGSize(width: 951, height: 669), hSize: .regular),
        ]
        for device in devices {
            var chrome = MChromeGeometry()
            chrome.root = CGRect(x: 0, y: 0, width: device.size.width - column, height: device.size.height)
            chrome.safeAreaInsets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: column)
            chrome.statusBar = CGRect(x: device.size.width - column, y: 0, width: column, height: 60)
            XCTAssertNotNil(chrome.sideColumn, "注入的几何要认得出侧列")
            let (sessions, _) = MobileFakeTerminal.sessions(
                count: 2, hosts: hosts, script: .interactive(seconds: 2), container: c, relay: relay)
            for tab in sessions.terminalTabs { await MobileFakeTerminal.waitUntilConnected(tab.controller) }
            func screen() -> some View {
                // 侧列的按钮由工作区的浮层挪进右边那一列：那一列只能是底色，不能是排在后面的兄弟视图（会盖住按钮）。
                WorkspaceScreen()
                    .environment(workspaceStore())
                    .environment(relay)
                    .environment(sessions)
                    .modelContainer(c)
                    .environment(\.mChrome, chrome)
                    .frame(width: device.size.width - column)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(M.surface)
            }
            try await shoot("terminal-side-plain", on: device, settle: .milliseconds(900)) { screen() }
            sessions.split()
            try await shoot("terminal-side-split", on: device, settle: .milliseconds(900)) { screen() }
            sessions.unsplit()
            for tab in sessions.terminalTabs { tab.controller.close() }
        }
    }

    /// 标签条上的玻璃控件的各种状态（AI 关 / 开、只有一格、侧列竖排），垫在终端底色上。
    func testWorkspaceGlassControls() async throws {
        defer { MobileProbeWindow.closeAll() }
        let device = Device(name: "controls", size: CGSize(width: 402, height: 260), hSize: .compact)
        try await shoot("workspace-glass-controls", on: device) {
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 16) {
                    WorkspaceRoundButton(icon: "back", label: "返回主机列表") {}
                    WorkspaceGlassControls(axis: .horizontal, agentOn: false, splitOn: false, onAgent: {}, onToggleSplit: {})
                    WorkspaceGlassControls(axis: .horizontal, agentOn: true, splitOn: true, onAgent: {}, onToggleSplit: {})
                    HStack(spacing: 16) {
                        WorkspaceGlassControls(axis: .horizontal, agentOn: false, splitOn: nil, onAgent: {}, onToggleSplit: {})
                        WorkspaceGlassControls(axis: .horizontal, agentOn: true, splitOn: nil, onAgent: {}, onToggleSplit: {})
                        WorkspaceGlassControls(axis: .horizontal, agentOn: nil, splitOn: false, onAgent: {}, onToggleSplit: {})
                    }
                }
                WorkspaceGlassControls(axis: .vertical, agentOn: false, splitOn: false, onAgent: {}, onToggleSplit: {})
                WorkspaceGlassControls(axis: .vertical, agentOn: true, splitOn: true, onAgent: {}, onToggleSplit: {})
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(M.surface)
        }
    }

    /// 快捷条：只有常驻行，和两个面板。
    func testTerminalKeyBarPanels() async throws {
        defer { MobileProbeWindow.closeAll() }
        for device in Self.devices {
            for (name, panel) in [("row", nil), ("prompts", TerminalKeyBar.Panel.prompts), ("keys", .keys)] {
                let (controller, _) = MobileFakeTerminal.controller(.idle)
                try await shoot("keybar-\(name)", on: device) {
                    VStack(spacing: 0) {
                        Color.clear
                        TerminalKeyBar(controller: controller, panel: panel)
                    }
                    .background(M.surface)
                }
            }
        }
    }

    /// 自定义直连地址的抽屉内容，覆盖窄分屏、手机和 iPad 表单宽度。
    func testRemoteAddressEditor() async throws {
        defer { MobileProbeWindow.closeAll() }
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        let peer = RemotePeer(id: UUID(), name: "办公室 Mac mini", publicKey: Data(count: 32), pairedAt: .now)
        try identity.trust(peer)
        let directory = RemoteMacDirectory(identity: identity, accountDevices: nil)
        let mac = try XCTUnwrap(directory.mac(id: peer.id.uuidString))
        for device in Self.devices where ["duo-split", "iphone", "ipad"].contains(device.name) {
            let sheet = Device(name: device.name, size: CGSize(width: min(540, device.size.width), height: 300),
                               hSize: device.hSize)
            try await shoot("remote-address", on: sheet) {
                RemoteAddressEditor(mac: mac, directory: directory)
            }
        }
    }

    /// 主机页的「我的 Mac」：一台在线（调试直连）、一台不在线（配对过的），标题右侧是扫码配对。
    func testRemoteMacSection() async throws {
        defer { MobileProbeWindow.closeAll() }
        let suite = "StyleGalleryTests.remoteMacs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("127.0.0.1:1", forKey: "RemoteDebugEndpoint")
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try identity.trust(RemotePeer(id: UUID(), name: "办公室 iMac", publicKey: Data(count: 32), pairedAt: .now))
        let directory = RemoteMacDirectory(identity: identity, defaults: defaults)
        directory.activate()
        for device in Self.devices {
            try await shoot("remote-mac-section", on: device) {
                ScrollView { RemoteMacSection().padding(.top, 20) }
                    .background(M.canvas)
                    .environment(directory)
                    .environment(MobileStore())
            }
        }
    }

    /// 网络诊断：上次结果（局域网通、IPv4 打洞全失败、中继通）+ 结论；历史页按次分组。没配中继时目标那一组给出指引。
    func testNetworkDiagnostics() async throws {
        defer { MobileProbeWindow.closeAll() }
        let suite = "StyleGalleryTests.networkDiagnostics.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = RemotePathMatrixLog(defaults: defaults)
        for (runIndex, network) in ["蜂窝 · 无 IPv6", "Wi-Fi · 有 IPv6"].enumerated() {
            let runID = UUID()
            var seeded: [RemotePathProbeResult] = []
            for round in 1...3 {
                var lan = RemotePathProbeResult(runID: runID, round: round, mode: .localNetwork,
                                                note: runIndex == 1 ? "家里" : "", network: network,
                                                connected: runIndex == 1, failure: runIndex == 1 ? nil : "Mac 不在这个局域网里")
                if runIndex == 1 {
                    lan.setupMillis = 180
                    lan.roundTripMillis = 4.2
                    lan.roundTripP95Millis = 9.8
                    lan.lossPercent = 0
                }
                let direct = RemotePathProbeResult(runID: runID, round: round, mode: .directIPv4, network: network,
                                                   connected: false, failure: "超时")
                var relay = RemotePathProbeResult(runID: runID, round: round, mode: .relay, network: network,
                                                  connected: true)
                relay.setupMillis = [1199, 1014, 936][round - 1]
                relay.roundTripMillis = [96, 113, 113][round - 1]
                relay.roundTripP95Millis = [174, 143, 184][round - 1]
                relay.lossPercent = 0
                seeded += [lan, direct, relay]
            }
            log.append(seeded)
        }
        let directory = RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()),
                                           defaults: defaults)
        for device in Self.devices {
            try await shoot("network-diagnostics", on: device, settle: .milliseconds(600)) {
                NavigationStack { RemoteNetworkDiagnosticsScreen(log: log) }
                    .environment(directory)
            }
            try await shoot("network-diagnostics-history", on: device, settle: .milliseconds(600)) {
                NavigationStack { RemotePathHistoryScreen(log: log) }
            }
        }
    }

    /// 远程桌面的键盘条：与终端同一个外壳，黑底深色。
    func testRemoteDesktopKeyBarPanels() async throws {
        defer { MobileProbeWindow.closeAll() }
        for device in Self.devices {
            for (name, panel) in [("row", nil), ("prompts", RemoteDesktopKeyBar.Panel.prompts), ("keys", .keys)] {
                try await shoot("remote-keybar-\(name)", on: device) {
                    VStack(spacing: 0) {
                        Color.black
                        RemoteDesktopKeyBar(keys: RemoteDesktopKeyState(), keyboardShown: .constant(false),
                                            panel: panel) { _ in }
                    }
                    .environment(\.colorScheme, .dark)
                }
            }
        }
    }

    // MARK: - SFTP 浏览（假会话）

    func testSFTPBrowser() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.modelContainer(seed: .smoke)
        let host = try XCTUnwrap(MobileFixtures.firstServer(in: c))

        for device in Self.devices {
            let provider = MobileFakeSFTPProvider(entries: 40, subdirectories: 6, childCount: 10, depth: 2)
            let (workspace, _) = await MobileFakeSFTP.workspace(host: host, provider: provider)
            try await shoot("sftp-browser", on: device) {
                WorkspaceScreen()
                    .environment(workspaceStore())
                    .environment(HostKeyChallengeRelay())
                    .environment(workspace)
                    .modelContainer(c)
            }
        }
    }

    /// 文件标签里的 Markdown 预览（markdown-core 整篇画成一个 Metal 文档）：标题、列表、表格、代码高亮、同一台主机上的图、链接。
    func testMarkdownPreview() async throws {
        defer { MobileProbeWindow.closeAll() }
        let source = """
        # shop-api 部署说明

        线上的 **shop-api** 由 nginx 反代到三台应用实例。改配置前先读 [运维手册](https://example.com/runbook)。

        ![架构](docs/architecture.png)

        ## 发布步骤

        1. 拉新镜像：`docker compose pull`
        2. 滚动重启：`./deploy.sh`

        | 名字 | 默认值 |
        | --- | --- |
        | `MAX_OPEN_CONNS` | 20 |

        ```yaml
        services:
          api:
            image: registry.example.com/api:2.14.0
        ```
        """
        let picture: MarkdownImageSource = { _ in
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 720, height: 260))
            let image = renderer.image { context in
                UIColor(red: 0.93, green: 0.95, blue: 0.98, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 720, height: 260))
                for (index, color) in [UIColor.systemGreen, .systemBlue, .systemOrange].enumerated() {
                    color.setFill()
                    UIBezierPath(roundedRect: CGRect(x: 40 + CGFloat(index) * 240, y: 80, width: 160, height: 100),
                                 cornerRadius: 14).fill()
                }
            }
            return image.cgImage.map { MarkdownPicture(image: $0) }
        }
        for device in Self.devices {
            try await shoot("markdown-preview", on: device, settle: .milliseconds(900)) {
                MarkdownDocument(source: source, documentID: "README.md", style: .preview, imageSource: picture)
                    .background(M.surface)
            }
        }
    }

    // MARK: - 历史会话：只有 Claude Code（假的 ~/.claude/projects，几种工具的数据源都建，只有它有记录）

    /// Code 页：第一次用时整页是选主机；列表、对话、空态。宽屏（展开的 Duo、iPad）列表与对话左右并排，
    /// 窄屏点进对话、左上角返回（导航栏与底部标签栏让开）。
    func testClaudeHistoryTab() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.modelContainer(seed: .smoke)
        let host = try XCTUnwrap(MobileFixtures.firstServer(in: c))
        let relay = HostKeyChallengeRelay()
        let suite = "StyleGalleryTests.claudeHistory"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        func mount(_ workspace: MobileWorkspace) -> some View {
            codeShell(workspace, container: c, relay: relay, defaults: defaults)
        }

        for device in Self.devices {
            try await shoot("code-host-picker", on: device, settle: .milliseconds(600)) { mount(MobileWorkspace()) }

            let workspace = MobileWorkspace()
            let history = workspace.openHistory(MobileFakeClaudeHistory.tab(host: host, tree: MobileClaudeFixture.standard()))
            let settled = await MobileFakeClaudeHistory.settle(history)
            XCTAssertTrue(settled)
            try await shoot("claude-history-list", on: device, settle: .milliseconds(600)) { mount(workspace) }

            let model = try XCTUnwrap(history.connection.history)
            model.select(try XCTUnwrap(model.visibleFiles.first))
            _ = await MobileFakeTerminal.waitUntil { model.transcript?.reachedStart == true }
            try await shoot("claude-history-transcript", on: device, settle: .milliseconds(900)) { mount(workspace) }

            // 会话还开着：往上翻着时末尾又写进了一问一答——标题旁「正在更新」、底部「有新消息」。
            let liveTree = MobileClaudeFixture.standard()
            let liveWorkspace = MobileWorkspace()
            let live = liveWorkspace.openHistory(MobileFakeClaudeHistory.tab(host: host, tree: liveTree))
            _ = await MobileFakeClaudeHistory.settle(live)
            let liveModel = try XCTUnwrap(live.connection.history)
            let liveFile = try XCTUnwrap(liveModel.visibleFiles.first)
            liveModel.select(liveFile)
            _ = await MobileFakeTerminal.waitUntil { liveModel.transcript?.reachedStart == true }
            // 新接上的这一问一答是刚写的：时间戳取此刻，顶栏的「最后活动」才和「正在更新」对得上。
            let liveStamp = Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            await liveTree.append(liveFile.path, (MobileClaudeFixture.user("顺便把慢查询日志也打开吧。", uuid: "u-live") + "\n"
                + MobileClaudeFixture.assistant(MobileClaudeFixture.text("好，已经在 `postgresql.conf` 里打开了。"), uuid: "a-live") + "\n")
                .replacingOccurrences(of: "2026-11-20T10:00:00.000Z", with: liveStamp))
            let liveTranscript = try XCTUnwrap(liveModel.transcript)
            liveTranscript.setFollowsTail(false)
            await liveTranscript.followOnce()
            try await shoot("claude-history-live", on: device, settle: .milliseconds(900)) { mount(liveWorkspace) }

            // 搜索：列表顶上的搜索框，结果按会话分组、命中的字加粗；点一条进到对话，停在那一条上（整条高亮）。
            let searchWorkspace = MobileWorkspace()
            let searching = searchWorkspace.openHistory(MobileFakeClaudeHistory.tab(host: host, tree: MobileClaudeFixture.standard()))
            _ = await MobileFakeClaudeHistory.settle(searching)
            let searchModel = try XCTUnwrap(searching.connection.history)
            searchModel.searchText = "接口"
            searchModel.submitSearch()
            _ = await MobileFakeTerminal.waitUntil { searchModel.search?.phase == .finished }
            try await shoot("claude-history-search", on: device, settle: .milliseconds(600)) { mount(searchWorkspace) }
            let hitSession = try XCTUnwrap(searchModel.search?.sessions.first)
            searchModel.openHit(try XCTUnwrap(hitSession.hits.first), in: hitSession)
            _ = await MobileFakeTerminal.waitUntil { searchModel.transcript?.items.isEmpty == false }
            try await shoot("claude-history-search-hit", on: device, settle: .milliseconds(900)) { mount(searchWorkspace) }

            // 比一屏长的对话：打开时停在最后一条（短的从顶上排起，见上一张）。
            let longWorkspace = MobileWorkspace()
            let long = longWorkspace.openHistory(MobileFakeClaudeHistory.tab(host: host, tree: MobileClaudeFixture.longOnly()))
            let longSettled = await MobileFakeClaudeHistory.settle(long)
            XCTAssertTrue(longSettled)
            let longModel = try XCTUnwrap(long.connection.history)
            longModel.select(try XCTUnwrap(longModel.visibleFiles.first))
            _ = await MobileFakeTerminal.waitUntil { longModel.transcript?.reachedStart == true }
            try await shoot("claude-history-long", on: device, settle: .milliseconds(900)) { mount(longWorkspace) }

            // 派了子代理的对话：调用下面有入口；点进第二个（它又派了一个，同样有入口），左上角返回上一层。
            let agentsWorkspace = MobileWorkspace()
            let agents = agentsWorkspace.openHistory(MobileFakeClaudeHistory.tab(host: host, tree: MobileClaudeFixture.withSubagents()))
            let agentsSettled = await MobileFakeClaudeHistory.settle(agents)
            XCTAssertTrue(agentsSettled)
            let agentsModel = try XCTUnwrap(agents.connection.history)
            agentsModel.select(try XCTUnwrap(agentsModel.visibleFiles.first))
            _ = await MobileFakeTerminal.waitUntil {
                agentsModel.transcript?.reachedStart == true && agentsModel.transcript?.subagentLinks.count == 2
            }
            try await shoot("claude-history-subagents", on: device, settle: .milliseconds(900)) { mount(agentsWorkspace) }
            let second = try XCTUnwrap(agentsModel.transcript?.subagentLinks["toolu_s2"])
            agentsModel.openSubagent(second)
            _ = await MobileFakeTerminal.waitUntil {
                agentsModel.displayedTranscript?.reachedStart == true
                    && agentsModel.displayedTranscript?.subagentLinks.isEmpty == false
            }
            try await shoot("claude-history-subagent", on: device, settle: .milliseconds(900)) { mount(agentsWorkspace) }

            // 这台主机上没用过 Claude Code：没有 ~/.claude/projects。
            let empty = MobileWorkspace()
            let none = empty.openHistory(MobileFakeClaudeHistory.tab(
                host: host, tree: MobileFakeClaudeTree(home: MobileClaudeFixture.home, files: [])))
            let emptySettled = await MobileFakeClaudeHistory.settle(none)
            XCTAssertTrue(emptySettled)
            try await shoot("claude-history-empty", on: device, settle: .milliseconds(500)) { mount(empty) }
        }
    }

    /// 几种编码工具混排的历史会话标签（手写的假数据源，Claude Code / Codex / Antigravity）：按项目分组（定位到终端目录那一组）、
    /// 按工具、按日期、只看其中几种、搜索结果（Antigravity 不参与搜索的说明）、某种工具读不出来、对话。
    /// 只有 Claude Code 的样子见 `testClaudeHistoryTab`（`claude-history-*`）。
    func testAgentHistoryMixedTools() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.modelContainer(seed: .smoke)
        let host = try XCTUnwrap(MobileFixtures.firstServer(in: c))
        let relay = HostKeyChallengeRelay()
        let suite = "StyleGalleryTests.agentHistory"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        func mount(_ workspace: MobileWorkspace) -> some View {
            codeShell(workspace, container: c, relay: relay, defaults: defaults)
        }

        func open(_ source: any AgentHistorySource, grouping: AgentHistoryGrouping = .project, shown: String = "")
            async throws -> (MobileWorkspace, AgentHistoryModel) {
            defaults.set(grouping.rawValue, forKey: DefaultsKey.agentHistoryGrouping)
            defaults.set(shown, forKey: DefaultsKey.agentHistoryShownTools)
            let workspace = MobileWorkspace()
            let tab = workspace.openHistory(MobileAgentHistoryFixture.tab(host: host, source: source))
            let settled = await MobileFakeClaudeHistory.settle(tab)
            XCTAssertTrue(settled)
            return (workspace, try XCTUnwrap(tab.connection.history))
        }

        let shots = Self.devices.filter { ["iphone", "ipad", "duo-split", "duo-unfolded"].contains($0.name) }
        for device in shots {
            let (projects, projectModel) = try await open(MobileAgentHistoryFixture.source())
            // 「博客」那一组折起来：看折叠箭头与会话数。
            projectModel.collapsedGroups = ["project:" + MobileAgentHistoryFixture.blog]
            try await shoot("agent-history-projects", on: device, settle: .milliseconds(600)) { mount(projects) }

            let (byTool, _) = try await open(MobileAgentHistoryFixture.source(), grouping: .tool)
            try await shoot("agent-history-by-tool", on: device, settle: .milliseconds(600)) { mount(byTool) }

            let (byDate, _) = try await open(MobileAgentHistoryFixture.source(), grouping: .date)
            try await shoot("agent-history-by-date", on: device, settle: .milliseconds(600)) { mount(byDate) }

            let (filtered, _) = try await open(MobileAgentHistoryFixture.source(), shown: "codex,antigravity")
            try await shoot("agent-history-filtered", on: device, settle: .milliseconds(600)) { mount(filtered) }

            let (failing, _) = try await open(MobileAgentHistoryFixture.source(antigravityFails: true))
            try await shoot("agent-history-tool-failure", on: device, settle: .milliseconds(600)) { mount(failing) }

            let (searching, searchModel) = try await open(MobileAgentHistoryFixture.source())
            searchModel.searchText = "订单"
            searchModel.submitSearch()
            _ = await MobileFakeTerminal.waitUntil { searchModel.search?.phase == .finished }
            try await shoot("agent-history-search", on: device, settle: .milliseconds(600)) { mount(searching) }

            let (reading, readModel) = try await open(MobileAgentHistoryFixture.source())
            readModel.select(try XCTUnwrap(readModel.visibleFiles.first { $0.tool == .codex }))
            _ = await MobileFakeTerminal.waitUntil { readModel.transcript?.reachedStart == true }
            try await shoot("agent-history-transcript", on: device, settle: .milliseconds(900)) { mount(reading) }
        }
    }

    /// Code 页里继续聊天：右边（窄屏是详情那一层）是活终端（假传输喂一段写好的输出），跑着两个（一个继续的 Codex 会话，
    /// 列表里它那一行（在它那一组里）标着此刻的状态；一个还没有记录的新会话，在列表最顶上）；同一个会话切到「记录」；
    /// 列表顶上「置顶」一组（跑着的那个也置顶了：在「置顶」里，不在别处）；连接中的样子。
    func testCodeTabRuns() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.modelContainer(seed: .smoke)
        let host = try XCTUnwrap(MobileFixtures.firstServer(in: c))
        let relay = HostKeyChallengeRelay()
        let suite = "StyleGalleryTests.codeTab"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let output = [
            "\u{1B}[2m% codex resume x-tests\u{1B}[0m",
            "",
            "\u{1B}[1m>_ Codex\u{1B}[0m  \u{1B}[2m(resumed · ~/projects/shop-api)\u{1B}[0m",
            "",
            "\u{1B}[36m›\u{1B}[0m 给订单服务补上集成测试：下单、取消、退款各两条。",
            "",
            "\u{1B}[32m•\u{1B}[0m Ran \u{1B}[1mgo test ./internal/order/...\u{1B}[0m",
            "  \u{1B}[2m└ ok   shop-api/internal/order  1.42s\u{1B}[0m",
            "",
            "\u{1B}[32m•\u{1B}[0m 补了 6 个用例，全部通过。",
            "",
            "\u{1B}[36m›\u{1B}[0m 再看看退款的边界情况",
            "",
            "\u{1B}[33m•\u{1B}[0m Working (12s • esc to interrupt)",
        ].joined(separator: "\r\n")
            // 程序经 OSC 7501 报「运行中」：侧栏里它那一行上写着（同 Codex 在干活时报的）。
            + "\u{1B}]7501;state=working:app=codex\u{1B}\\"

        func mount(_ workspace: MobileWorkspace) -> some View {
            codeShell(workspace, container: c, relay: relay, defaults: defaults)
        }

        /// Code 页上的一台主机，继续了 Codex 那个会话、又开了一个新会话；`connectsSlowly` 时继续的那个停在连接中。
        func codeTab(connectsSlowly: Bool = false) async throws -> (MobileWorkspace, ClaudeHistoryTab, UUID) {
            let workspace = MobileWorkspace()
            let tab = workspace.openHistory(MobileAgentHistoryFixture.tab(host: host, source: MobileAgentHistoryFixture.source()))
            var script = MobileFakeTerminalScript.transcript(output)
            if connectsSlowly { script.connectLatency = .seconds(60) }
            tab.runTerminalFactory = { MobileFakeTerminal.tab(host: $0, script).0 }
            _ = await MobileFakeClaudeHistory.settle(tab)
            let model = try XCTUnwrap(tab.connection.history)
            tab.startNewInPlace(tool: .claude, command: "cd -- '\(MobileAgentHistoryFixture.shop)' && claude",
                                directory: MobileAgentHistoryFixture.shop, container: c, relay: relay)
            let file = try XCTUnwrap(model.visibleFiles.first { $0.tool == .codex })
            tab.select(file)
            let plan = try XCTUnwrap(model.resumeCommand(for: file))
            tab.resumeInPlace(file, command: plan.command, directory: plan.directory, container: c, relay: relay)
            let run = try XCTUnwrap(tab.runs.focused)
            for each in tab.runs.runs where !(connectsSlowly && each.id == run.id) {
                _ = await MobileFakeTerminal.waitUntilConnected(each.terminal.controller)
            }
            return (workspace, tab, run.id)
        }

        let shots = Self.devices.filter { ["iphone", "ipad", "duo-split", "duo-unfolded"].contains($0.name) }
        for device in shots {
            let (live, liveTab, runID) = try await codeTab()
            try await shoot("code-run-terminal", on: device, settle: .milliseconds(1200)) { mount(live) }
            liveTab.setShowsTerminal(runID, false)
            _ = await MobileFakeTerminal.waitUntil { liveTab.connection.history?.transcript?.reachedStart == true }
            try await shoot("code-run-record", on: device, settle: .milliseconds(900)) { mount(live) }
            // 窄屏回到列表：还没对上记录的新会话在最顶上一行，继续着的那个在它那一组里自己那一行上标着状态。
            liveTab.backToList()
            try await shoot("code-run-list", on: device, settle: .milliseconds(600)) { mount(live) }
            // 置顶两个（Codex、Claude Code 各一）再加上跑着的那个：最上面一组「置顶」，跑着的那个就在里面（行上标着状态，
            // 不在别处）；组里混着两种工具，行上写工具名。
            if let model = liveTab.connection.history {
                let pins = AgentHistoryPins(host: .server(host.id), defaults: defaults)
                model.pins = pins
                let runningPath = liveTab.runs.run(id: runID)?.sessionPath
                if let file = model.files.first(where: { $0.path == runningPath }) { pins.pin(AgentHistoryPinKey(file)) }
                for id in ["x-cert", "c-nginx"] {
                    if let file = model.files.first(where: { $0.sessionID == id }) { pins.pin(AgentHistoryPinKey(file)) }
                }
                _ = await MobileFakeTerminal.waitUntil { model.pinnedFiles.count == 3 }
            }
            try await shoot("code-run-pinned", on: device, settle: .milliseconds(600)) { mount(live) }
            defaults.removeObject(forKey: DefaultsKey.agentHistoryPinnedSessions)
            liveTab.close()

            let (slow, slowTab, _) = try await codeTab(connectsSlowly: true)
            try await shoot("code-run-connecting", on: device, settle: .milliseconds(900)) { mount(slow) }
            slowTab.close()
        }
    }

    // MARK: - 分屏：终端 + 文件（多态标签）

    /// 左格两个终端标签、右格一个文件标签，聚焦右格：看前台胶囊与活动图标的配色（不画焦点框）。
    func testSplitWorkspace() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.modelContainer(seed: .smoke)
        let hosts = Array(try c.mainContext.fetch(
            FetchDescriptor<ServerProfile>(sortBy: [SortDescriptor(\.sortOrder)])).filter { !$0.sftpOnly }.prefix(3))
        let relay = HostKeyChallengeRelay()

        for device in Self.devices {
            let (workspace, _) = MobileFakeTerminal.sessions(
                count: 2, hosts: hosts, script: .interactive(seconds: 2), container: c, relay: relay)
            for tab in workspace.terminalTabs { await MobileFakeTerminal.waitUntilConnected(tab.controller) }
            let provider = MobileFakeSFTPProvider(entries: 40, subdirectories: 6, childCount: 10, depth: 2)
            let files = FileTab(host: hosts[0], controller: await MobileFakeSFTP.controller(provider: provider))
            workspace.open(.files(files))
            workspace.moveToOtherPane(files.id)
            try await shoot("workspace-split", on: device, settle: .milliseconds(900)) {
                WorkspaceScreen()
                    .environment(workspaceStore())
                    .environment(relay)
                    .environment(workspace)
                    .modelContainer(c)
            }
            // 拖到底边选了「上下」：宽屏照办，窄屏本来就是上下。
            workspace.dock(files.id, to: .bottom)
            try await shoot("workspace-docked-bottom", on: device, settle: .milliseconds(600)) {
                WorkspaceScreen()
                    .environment(workspaceStore())
                    .environment(relay)
                    .environment(workspace)
                    .modelContainer(c)
            }
            for tab in workspace.terminalTabs { tab.controller.close() }
        }
    }

    // MARK: - Agent 会话 / 并行执行

    func testAgentAndParallel() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.emptyContainer()
        let context = c.mainContext
        context.autosaveEnabled = false
        let provider = MobileFakeAgent.provider()
        context.insert(provider)
        let host = ServerProfile()
        host.name = "probe-node-01"
        host.host = "10.0.0.11"
        host.username = "root"
        context.insert(host)
        try context.save()

        let pc = try MobileFixtures.modelContainer(seed: .smoke)
        let profiles = Array(try pc.mainContext.fetch(
            FetchDescriptor<ServerProfile>(sortBy: [SortDescriptor(\.sortOrder)])).prefix(6))

        let short = AssistantModel(client: MobilePacedLLMClient(chunks: []), provider: provider, apiKey: "sk-probe")
        short.attach(context: context)
        MobileFakeAgent.replayShortChat(into: short, context: context)
        for device in Self.devices where device.name == "iphone" {
            try await shoot("agent-short", on: device) {
                MobileAgentChat(model: short, host: host, tasks: MAgentTaskBag(),
                                serverContext: "probe-node-01（root@10.0.0.11:22）")
                    .environment(\.agentCommandExecutorFactory, .none)
                    .modelContainer(c)
            }
        }
        short.dispose()

        for device in Self.devices {
            let model = AssistantModel(client: MobilePacedLLMClient(chunks: []),
                                       provider: provider, apiKey: "sk-probe")
            model.attach(context: context)
            MobileFakeAgent.replayHistory(into: model, context: context, messages: 4)
            try await shoot("agent", on: device) {
                MobileAgentChat(model: model, host: host, tasks: MAgentTaskBag(),
                                serverContext: "probe-node-01（root@10.0.0.11:22）")
                    .environment(\.agentCommandExecutorFactory, .none)
                    .modelContainer(c)
            }
            model.dispose()

            let config = MobileFakeParallelRun.Config.streaming(
                hosts: profiles.count, lines: 30, seconds: 0.3, failing: 1, unreachable: 1)
            let fake = MobileFakeParallelRun(config: config, targets: profiles)
            let commandID = UUID()
            let controller = ParallelRunController(
                commandID: commandID, commandName: "重启并抓日志",
                command: config.command, intent: "", aiAssisted: false,
                targets: profiles, doctor: nil,
                store: QuickCommandStore(context: pc.mainContext),
                container: pc, executor: fake)
            let request = ParallelRunRequest(commandID: commandID, name: "重启并抓日志",
                                             command: config.command, intent: "",
                                             aiAssisted: false, serverIDs: profiles.map(\.id))
            controller.start()
            try await shoot("parallel", on: device, settle: .milliseconds(900)) {
                ParallelRunView(request: request, controller: controller, onClose: {})
                    .environment(store(tab: .commands))
                    .modelContainer(pc)
            }
            controller.cancel()
        }
    }

    // MARK: - Agent 输入区 / 模型服务

    /// Agent 空对话（输入区带思考深度）、模型选择、设置 › 模型服务的列表 / 编辑 / 新建。
    /// 控制台的聊天：你的消息（气泡、图片附件、回执一行）、Claude 的回复（链接、行内代码、附件）、计划卡片、没答的与
    /// 答过的权限、提醒、状态行。开着停在底部；宽的几台一屏能看到大部分。
    func testConsoleChat() async throws {
        defer { MobileProbeWindow.closeAll() }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        func item(_ role: ConsoleChatItem.Role, _ kind: ConsoleChatItem.Kind, _ text: String, at minute: Double,
                  plan: ConsolePlanCard? = nil, states: [String: ConsoleItemState]? = nil,
                  permission: ConsolePermissionRequest? = nil, verdict: String? = nil, receipt: String? = nil) -> ConsoleChatItem {
            var item = ConsoleChatItem(id: "gallery-\(Int(minute))", date: date.addingTimeInterval(minute * 60), role: role,
                                       kind: kind, text: text, plan: plan, itemStates: states, permission: permission,
                                       verdict: verdict)
            item.receipt = receipt
            return item
        }
        let plan = ConsolePlanCard(planID: "20261127T1500Z", title: "acme-api：2 项待处理", items: [
            ConsolePlanItem(key: "pr#123", summary: "合并依赖升级（CI 全绿）", detail: "只改 `go.mod` / `go.sum`。",
                            draft: "Thanks! Merging."),
            ConsolePlanItem(key: "issue#118", summary: "回复：请补充复现步骤"),
        ])
        let items = [
            item(.system, .status, "控制台已启动：acme-api", at: 0),
            item(.user, .message, "今天有什么要我处理的？", at: 1, receipt: ConsoleWire.Receipt.read),
            item(.claude, .message, """
                截图里是 **1.4.2** 的旧问题，1.4.3 已经修了（`issue#96`），说明见 https://example.com/changelog。

                今天有两项要你决定，计划卡片在下面。
                """, at: 2),
            item(.claude, .plan, "", at: 3, plan: plan,
                 states: ["issue#118": ConsoleItemState(status: ConsoleWire.ItemStatus.approved)]),
            item(.claude, .permission, "", at: 4,
                 permission: ConsolePermissionRequest(requestID: "abcde", toolName: "Bash", description: "Merge PR #123",
                                                      inputPreview: "gh pr merge 123 --squash"), verdict: "allow"),
            item(.claude, .notify, "依赖升级已经合并，等 CD 跑完再看一眼。", at: 5),
            item(.user, .message, "好，合并完顺便把 `internal/cert/issue.go` 里那处超时也看一下，日志里高峰期一直在报。", at: 6,
                 receipt: ConsoleWire.Receipt.queued),
        ]
        let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
            RemoteConsoleReply(requestID: request.requestID, revision: 1, items: items, reset: true, hasEarlier: true)
        }
        await chat.sync()
        for device in Self.devices where ["duo-unfolded", "iphone", "ipad"].contains(device.name) {
            try await shoot("console-chat", on: device, settle: .milliseconds(900)) {
                MobileConsoleTranscript(chat: chat).background(M.surface)
            }
        }
    }

    /// 配对的 Mac 上不进终端的会话：列表里的任务、审批卡、任务卡，提问，记录下面的输入框，新会话。
    func testAgentSessions() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.modelContainer(seed: .smoke)
        let suite = "StyleGalleryTests.agentSessions"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        for shot in ["session", "question", "queued", "record", "new"] {
            let agentd = FakeRemoteAgentd()
            agentd.states = FakeRemoteAgentd.busy(directory: MobileClaudeFixture.directory)
            let client = RemoteMacClient(macName: "Mac Studio", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                         identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
            client.adoptAgentLinkForTesting(agentd.link())
            let tab = ClaudeHistoryTab(host: client.filesTabHost, connection: AgentHistoryConnection(
                preferredDirectory: nil, tools: AgentHistoryTool.allCases, followsCurrentProject: false) { _ in MobileClaudeFixture.standard() },
                                       remoteMac: client)
            await tab.connection.open()
            await MobileFakeClaudeHistory.settle(tab)
            await tab.connectChats()
            let main = try XCTUnwrap(tab.chatPlacement.topLevel.first)
            switch shot {
            case "session": tab.selectChat(main.id)
            case "question":
                tab.selectChat(main.id)
                agentd.send("approval.resolved", ["approvalId": "ap1"])
                agentd.send("approval.requested", FakeRemoteAgentd.question)
                try await Task.sleep(for: .milliseconds(300))
            case "queued":
                tab.selectChat(main.id)
                agentd.send("approval.resolved", ["approvalId": "ap1"])
                agentd.send("queue.updated", ["queue": [
                    ["messageId": "m1", "prompt": "顺便看看这张截图里的查询", "attachments": [["attachmentId": "f1", "name": "慢查询截图.png", "path": "/x"]]],
                    ["messageId": "m2", "prompt": "最后跑一遍测试"]]])
                main.draft = "还有这个文件"
                main.draftFiles = [.init(name: "schema.sql", content: .data(Data("x".utf8)))]
                try await Task.sleep(for: .milliseconds(300))
            case "record": tab.select(try XCTUnwrap(tab.connection.history?.files.first))
            default: _ = tab.startChat(tool: .claude, in: MobileClaudeFixture.directory)
            }
            let workspace = MobileWorkspace()
            workspace.openHistory(tab)
            for device in Self.devices where ["iphone", "ipad"].contains(device.name) {
                try await shoot("agent-\(shot)", on: device, settle: .milliseconds(900)) {
                    codeShell(workspace, container: c, relay: HostKeyChallengeRelay(), defaults: defaults)
                }
            }
            tab.close()
        }
    }

    /// 手机连不上一台 SSH 主机：可以经在线的 Mac 去连。
    func testServerOutOfReach() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.modelContainer(seed: .smoke)
        let suite = "StyleGalleryTests.serverOutOfReach"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set("127.0.0.1:1", forKey: "RemoteDebugEndpoint")
        let host = ServerProfile()
        host.name = "web-1"
        c.mainContext.insert(host)
        let tab = ClaudeHistoryTab(host: host, connection: AgentHistoryConnection(preferredDirectory: nil) { _ in
            throw AgentHistoryAccess.Failure(message: "连接超时")
        })
        await tab.connection.open()
        let workspace = MobileWorkspace()
        workspace.openHistory(tab)
        try await shoot("server-unreachable", on: Self.devices.first { $0.name == "iphone" }!, settle: .milliseconds(900)) {
            codeShell(workspace, container: c, relay: HostKeyChallengeRelay(), defaults: defaults)
        }
        tab.close()
    }

    func testAgentComposerAndProviders() async throws {
        defer { MobileProbeWindow.closeAll() }
        let c = try MobileFixtures.emptyContainer()
        let context = c.mainContext
        context.autosaveEnabled = false
        let claude = AIProvider(name: "Claude", kind: .anthropic, baseURL: ProviderPreset.anthropicBaseURL,
                                model: "claude-opus-4-7", sortOrder: 0)
        let deepseek = AIProvider(name: "DeepSeek", kind: .openai, baseURL: "https://api.deepseek.com",
                                  model: "", sortOrder: 1)
        context.insert(claude)
        context.insert(deepseek)
        let host = ServerProfile()
        host.name = "probe-node-01"
        host.host = "10.0.0.11"
        host.username = "root"
        context.insert(host)
        try context.save()

        let suite = "StyleGallery-reasoning-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        for device in Self.devices where device.name == "iphone" || device.name == "duo-split" {
            let model = AssistantModel(client: MobilePacedLLMClient(chunks: []),
                                       provider: claude, apiKey: "sk-probe")
            model.reasoningPreferences = AgentReasoningPreferences(defaults: defaults)
            model.attach(context: context)
            try await shoot("agent-empty", on: device) {
                MobileAgentChat(model: model, host: host, tasks: MAgentTaskBag(),
                                serverContext: "probe-node-01（root@10.0.0.11:22）")
                    .environment(\.agentCommandExecutorFactory, .none)
                    .modelContainer(c)
            }
            model.providers = [claude, deepseek]
            try await shoot("agent-model-picker", on: device) {
                MModelPickerSheet(model: model, activeProviderIDString: .constant(""),
                                  onManageProviders: {})
                    .modelContainer(c)
            }
            model.dispose()

            try await shoot("providers", on: device) {
                NavigationStack { ProvidersScreen() }.modelContainer(c)
            }
            try await shoot("provider-edit", on: device) {
                NavigationStack { ProviderEditScreen(provider: deepseek) }.modelContainer(c)
            }
            try await shoot("provider-new", on: device) {
                NewProviderSheet().modelContainer(c)
            }
        }
    }
}
