import Network
import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 系统改一次 scene（转向、换深浅色），整个外壳过一遍要多久。
///
/// 实机（iPhone Duo，2026-12-04 整机 Time Profiler）：离开 App 时系统执行快照请求（`FBSSceneSnapshotAction`），
/// 把窗口转到别的方向再转回来，每一遍主线程约 1.5 秒，连着五到八遍，其间切回来界面完全不动。
///
/// 这里挂和 App 一样的外壳（`MobileTabShell` + `WorkspaceLayer`）到宿主的主窗口上，做真的转向与外观切换，
/// 量每一遍主线程用了多少 CPU、最长一次卡了多久。`UTERM_PASS_PARTS` 选挂哪几块（逗号分隔，默认全挂）：
/// `tabs`（底下的三个标签页）、`workspace`（工作区）、`code`（Code 标签页 + 长记录）、`terminals`（两个终端标签）、
/// `run`（配 `code`：继续选中的会话，右边换成终端、记录压在下面；默认不带）、
/// `agent`（配了模型服务：终端标签页里藏着的 Agent 对话带输入区；默认不带）。`UTERM_PASS_TERMINALS`：终端标签页开几个（默认 2）。
/// `UTERM_PASS_HOLD=0`：关掉「后台期间不跟着系统翻外观」当对照。
/// `UTERM_PASS_BGHOLD=1`（`testScenePassCost`）：两层外壳按「刚进后台」定住，量转向那几遍还剩多少。
/// `UTERM_PASS_SEED`：主机页的数据规模（`smoke` / `realistic`，默认 `realistic`）。
/// 默认跳过（测量门）：`TEST_RUNNER_UTERM_MEASURE=1` 打开，单独跑。
///
/// 模拟器（iPhone 18 Pro Max，2026-12-05，100 台主机、300 个会话、长记录压在终端下面，全挂 + `run`），
/// 每一遍「最长一次连续忙」：被盖住的层不定住时换外观 199–244 ms、转向 426–512 ms；
/// 定住后（`MobileTabShellLayer` + `mFreezesWhenCovered`）换外观 57–75 ms、转向 93–141 ms。
/// 只挂 `tabs,workspace,terminals`：换外观 103–160 → 3–15 ms，转向 158–272 → 19–26 ms。
///
/// 同一天第二轮（全挂 + `run` + `agent`、6 个终端标签页；量的时候机器不空，绝对值偏大）：Agent 对话第一次用才挂、
/// Code 标签页不在屏上时定住之后，换外观 231–312 → 32–79 ms，转向 260–284 → 139–158 ms，挂载 1.8 → 1.1 秒。
/// 真切后台（`testBackgroundingCost`，系统把外观翻过去再翻回来）：进后台后 8 秒里主线程 CPU 约 900 → 280–410 ms，
/// 最长一次卡 510–598 → 170–203 ms；回前台后 5 秒 CPU 397–667 → 178–318 ms（空转对照约 280–470 ms / 8 秒）。
///
/// 第三轮（同一套、机器空）：两层外壳按「刚进后台」定住（`UTERM_PASS_BGHOLD=1`，`MFreezableHostController`）之后，
/// 每一遍转向「最长一次连续忙」143–156 → 26–88 ms，之后 3 秒的主线程 CPU 261–464 → 105–294 ms。
/// 实机（Duo，App 刚装好重开、标签页不多的轻状态）开和关都在 0.5 秒以内，分不出差别；标签页多的重状态没有对照读数。
///
/// `testQuietUpdateCost`：没人动界面时还在发生的事各要多少（另一个上下文存盘模拟 iCloud 导入、终端里的程序报状态）。
/// 模拟器上单次都不贵：改一台主机约 +30 ms，每台主机原样再存一遍约 +130 ms，程序状态变一次约 +20–40 ms
/// （空转对照约 115 ms / 3 秒）。实机离开 App 后 30–41 秒里断续忙的约 2.7 秒是很多次这类更新叠起来的
/// （Mac 推来的程序状态、Code 标签页跟着记录、额度刷新、iCloud 导入叫醒主机页），没有单独一处大头。
@MainActor
final class ScenePassProbeTests: XCTestCase {
    private typealias F = MobileClaudeFixture

    private final class Host: UIHostingController<AnyView> {
        override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }
    }

    /// 和 App 的根一样：宿主的前后台进环境当 `scenePhase`（自己建的宿主控制器读不到 App 那一层的 `scenePhase`）；
    /// `holdsAppearance` = 后台期间不跟着系统翻外观（`mPreferredColorScheme`，App 里一直开着，这里能关掉当对照）。
    private struct AppRoot: ViewModifier {
        let holdsAppearance: Bool
        @State private var phase: ScenePhase = .active

        /// 外壳里面看到的外观：每变一次打一行（后台期间不该变）。
        private struct SchemeLog: View {
            @Environment(\.colorScheme) private var scheme
            @Environment(\.scenePhase) private var phase

            var body: some View {
                Color.clear.onChange(of: scheme) { _, value in
                    print("[bg-pass] 外壳里面换外观 → \(value == .dark ? "深" : "浅")（\(phase)）")
                }
            }
        }

        func body(content: Content) -> some View {
            Group {
                if holdsAppearance {
                    content.background(SchemeLog()).mPreferredColorScheme(nil)
                } else {
                    content.background(SchemeLog())
                }
            }
            .environment(\.scenePhase, phase)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                phase = .background
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                phase = .inactive
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                phase = .active
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                phase = .inactive
            }
        }
    }

    private struct Shell: View {
        let showsTabs: Bool
        let showsWorkspace: Bool

        var body: some View {
            ZStack {
                if showsTabs { MobileTabShellLayer() } else { Color.black }
                if showsWorkspace { WorkspaceLayer() }
            }
        }
    }

    private func transcript(turns: Int) -> Data {
        var lines: [String] = []
        for turn in 0 ..< turns {
            lines.append(F.user("第 \(turn) 个问题：部署脚本在第 \(turn % 7 + 1) 步报错，日志里说权限不够，该怎么查？", uuid: "u-\(turn)"))
            var answer = "## 第 \(turn) 轮排查\n\n先确认是哪一步失败的。"
            for paragraph in 0 ..< (turn % 4 + 1) {
                answer += "\n\n第 \(paragraph + 1) 段：" + String(repeating: "检查服务账号的权限、目录的属主和挂载选项，再看审计日志。",
                                                                  count: turn % 3 + 2)
            }
            answer += "\n\n- 看 `journalctl -u deploy`\n- 看 `/var/log/audit/audit.log`\n- 对一下 `id deploy`"
            lines.append(F.assistant(F.text(answer) + "," + F.toolUse(id: "t-\(turn)", name: "Bash",
                                                                      input: #"{"command":"ls -la /srv/app"}"#),
                                     uuid: "a-\(turn)"))
            lines.append(F.toolResult(id: "t-\(turn)", text: "drwxr-xr-x  5 deploy deploy 160 Nov 20 10:00 release"))
        }
        lines.append(F.title("一段很长的排查"))
        return F.file(lines)
    }

    private func tree(sessions: Int, turns: Int) -> MobileFakeClaudeTree {
        let now = Date()
        var files: [(path: String, data: Data, mtime: Date)] = [
            (F.projectPath + "/" + F.sessionID(1) + ".jsonl", transcript(turns: turns), now.addingTimeInterval(-60)),
        ]
        for index in 2 ..< max(2, sessions + 1) {
            let project = F.projectsRoot + "/" + ClaudeProjectPath.encode("/home/user/projects/svc-\(index % 9)")
            files.append((project + "/" + F.sessionID(index) + ".jsonl",
                          F.simple(title: "第 \(index) 个会话：排查 \(index % 13) 号服务的超时", ask: "看看这个"),
                          now.addingTimeInterval(-Double(index) * 3600)))
        }
        return MobileFakeClaudeTree(home: F.home, files: files)
    }

    private struct Reading {
        var cpuMS: Double
        var longestMS: Double
    }

    /// 触发一次变化，之后 `window` 秒里：主线程用了多少 CPU、最长一次连续忙了多久（20 ms 的心跳隔了多久才回来）。
    private func measure(window: Double = 3, _ trigger: () -> Void) async -> Reading {
        let cpu = ProbeMetrics.threadCPUSeconds()
        let start = CACurrentMediaTime()
        var last = start, longest = 0.0
        trigger()
        while CACurrentMediaTime() - start < window {
            try? await Task.sleep(for: .milliseconds(20))
            let now = CACurrentMediaTime()
            longest = max(longest, now - last - 0.02)
            last = now
        }
        return Reading(cpuMS: (ProbeMetrics.threadCPUSeconds() - cpu) * 1000, longestMS: longest * 1000)
    }

    private static func tabController(under root: UIViewController) -> UITabBarController? {
        var queue = root.children
        while !queue.isEmpty {
            let controller = queue.removeFirst()
            if let tabs = controller as? UITabBarController { return tabs }
            queue.append(contentsOf: controller.children)
        }
        return nil
    }

    /// 挂好的外壳：宿主主窗口换上了和 App 一样的那一层层，用完调 `restore`。
    private struct Mounted {
        let scene: UIWindowScene
        let window: UIWindow
        let host: Host
        let tag: String
        let container: ModelContainer
        let terminals: [TermTab]
        let restore: () -> Void
    }

    private func mount(_ environment: [String: String]) async throws -> Mounted {
        let parts = Set((environment["UTERM_PASS_PARTS"] ?? "tabs,workspace,code,terminals").split(separator: ",").map(String.init))
        let seed: MobileFixtures.Seed = environment["UTERM_PASS_SEED"] == "smoke" ? .smoke : .realistic
        let suite = "ScenePassProbeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let container = try MobileFixtures.modelContainer(seed: seed)
        // `agent`：配了模型服务——每个终端标签页里藏着的 Agent 对话带着输入区（没配时只是一块空状态）。
        if parts.contains("agent") {
            container.mainContext.insert(MobileFakeAgent.provider())
            try container.mainContext.save()
        }
        let hosts = Array(try container.mainContext.fetch(
            FetchDescriptor<ServerProfile>(sortBy: [SortDescriptor(\.sortOrder)])).filter { !$0.sftpOnly }.prefix(3))
        let relay = HostKeyChallengeRelay()
        let directory = RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()),
                                           defaults: defaults)
        let lan = LANSyncCoordinator(role: .receiver, preferences: SharedPreferencesSync(),
                                     dataStore: LANSyncDataStore(container: container))

        let workspace = MobileWorkspace()
        var terminals: [TermTab] = []
        if parts.contains("terminals") {
            let output = (0 ..< 200).map { "\u{1B}[32m•\u{1B}[0m 第 \($0) 行输出：go test ./internal/order/... ok 1.42s" }
                .joined(separator: "\r\n")
            for index in 0 ..< (Int(environment["UTERM_PASS_TERMINALS"] ?? "") ?? 2) {
                let (tab, _) = MobileFakeTerminal.tab(host: hosts[index % hosts.count], .transcript(output))
                tab.controller.start(profile: hosts[index % hosts.count], container: container, relay: relay)
                workspace.open(.terminal(tab))
                terminals.append(tab)
            }
            for tab in terminals { await MobileFakeTerminal.waitUntilConnected(tab.controller) }
        }
        var history: ClaudeHistoryTab?
        if parts.contains("code") {
            let tab = workspace.openHistory(MobileFakeClaudeHistory.tab(host: hosts[0], tree: tree(sessions: 300, turns: 300)))
            _ = await MobileFakeClaudeHistory.settle(tab, timeout: .seconds(20))
            let model = try XCTUnwrap(tab.connection.history)
            if let file = model.visibleFiles.first(where: { $0.sessionID == F.sessionID(1) }) {
                model.select(file)
                _ = await MobileFakeTerminal.waitUntil(timeout: .seconds(10)) { !(model.transcript?.items.isEmpty ?? true) }
            }
            // `run`：继续这个会话——右边换成终端，记录压在下面（Duo 上卡住时就是这个样子）。
            if parts.contains("run"), let file = model.transcript?.file, let plan = model.resumeCommand(for: file) {
                tab.runTerminalFactory = { MobileFakeTerminal.tab(host: $0, MobileFakeTerminalScript.transcript("working\r\n")).0 }
                tab.resumeInPlace(file, command: plan.command, directory: plan.directory, container: container, relay: relay)
                if let run = tab.runs.focused {
                    _ = await MobileFakeTerminal.waitUntilConnected(run.terminal.controller)
                }
                print("[scene-pass] 记录压在终端下面：\(tab.runs.focused?.showsTerminal == true)")
            } else if parts.contains("run") {
                print("[scene-pass] 没法继续这个会话，记录没被盖住")
            }
            history = tab
        }
        let store = MobileStore()
        // Code 在底部标签栏的 Code 页上：开了 Code 就停在 Code 页（工作区盖上来时它被盖住）。
        store.tab = parts.contains("code") ? .code : .hosts
        store.showWorkspace = parts.contains("workspace") && !workspace.isEmpty

        // 宿主刚起来时场景可能还没连上：等一等。
        var connected: UIWindowScene?
        for _ in 0 ..< 100 {
            connected = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            if connected != nil { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        let scene = try XCTUnwrap(connected, "等了 20 秒宿主的窗口场景还没连上")
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController
        let originalStyle = window.overrideUserInterfaceStyle
        let mountStart = CACurrentMediaTime()
        let host = Host(rootView: AnyView(
            Shell(showsTabs: parts.contains("tabs"), showsWorkspace: parts.contains("workspace"))
                .environment(store)
                .environment(workspace)
                .environment(relay)
                .environment(TerminalActivityCenter())
                .environment(lan)
                .environment(directory)
                .environment(CloudKitSyncMonitor())
                .modelContainer(container)
                .defaultAppStorage(defaults)
                .environment(\.mAccent, M.accentInk)
                .tint(M.accentInk)
                .mMeasuresChrome()
                .modifier(AppRoot(holdsAppearance: environment["UTERM_PASS_HOLD"] != "0"))))
        window.rootViewController = host
        host.view.layoutIfNeeded()
        CATransaction.flush()
        let tag = "[scene-pass] parts=\(parts.sorted().joined(separator: "+"))"
        print(String(format: "%@ 挂载同步部分 %.0fms，屏幕 %.0f×%.0f，会话 %d 个", tag, (CACurrentMediaTime() - mountStart) * 1000,
                     window.bounds.width, window.bounds.height, history?.connection.history?.files.count ?? 0))
        try await Task.sleep(for: .seconds(3))
        window.endEditing(true)
        try await Task.sleep(for: .seconds(1))
        return Mounted(scene: scene, window: window, host: host, tag: tag, container: container, terminals: terminals) {
            window.rootViewController = original
            window.overrideUserInterfaceStyle = originalStyle
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
            for tab in terminals { tab.controller.close() }
            history?.close()
            defaults.removePersistentDomain(forName: suite)
        }
    }

    func testScenePassCost() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["UTERM_MEASURE"] == "1" else {
            throw XCTSkip("测量探针：设 UTERM_MEASURE=1 才跑（会换掉宿主主窗口的根视图、真的转屏，单独跑）")
        }
        let mounted = try await mount(environment)
        defer { mounted.restore() }
        let (scene, window, host, tag) = (mounted.scene, mounted.window, mounted.host, mounted.tag)

        let sampler = MainThreadStallSampler(threshold: 0.03, interval: 0.003)
        sampler.start()
        let origin = CACurrentMediaTime()
        func rotate(_ mask: UIInterfaceOrientationMask) {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
                print("[scene-pass] 转向被拒：\(error.localizedDescription)")
            }
            host.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        let steps: [(String, () -> Void)] = [
            ("换深色", { window.overrideUserInterfaceStyle = .dark }),
            ("换浅色", { window.overrideUserInterfaceStyle = .light }),
            ("转横屏", { rotate(.landscapeRight) }),
            ("横屏换深色", { window.overrideUserInterfaceStyle = .dark }),
            ("横屏换浅色", { window.overrideUserInterfaceStyle = .light }),
            ("转竖屏", { rotate(.portrait) }),
            ("再转横屏", { rotate(.landscapeRight) }),
            ("再转竖屏", { rotate(.portrait) }),
        ]
        // `UTERM_PASS_BGHOLD=1`：当成刚进后台（`MFreezableHostController`），量两层外壳定住时每一遍还剩多少。
        // 每一步前重新起算，免得量到一半到点放开。
        let holdsInBackground = environment["UTERM_PASS_BGHOLD"] == "1"
        func holdAsBackgrounded() {
            guard holdsInBackground else { return }
            var queue: [UIView] = [host.view]
            while !queue.isEmpty {
                let view = queue.removeFirst()
                (view.next as? MobileTabShellController)?.setBackgroundHold(true)
                (view.next as? WorkspaceSlideController)?.setBackgroundHold(true)
                queue.append(contentsOf: view.subviews)
            }
        }
        for (name, trigger) in steps {
            holdAsBackgrounded()
            let reading = await measure(trigger)
            print(String(format: "%@ %@：之后 3s 主线程 CPU %.0fms，最长一次连续忙 %.0fms，窗口 %.0f×%.0f", tag, name,
                         reading.cpuMS, reading.longestMS, window.bounds.width, window.bounds.height))
            // 底下的标签页此刻的样子：被工作区盖住时应该一直是被盖住那一刻的尺寸、外观、安全区。
            if let tabs = Self.tabController(under: host) {
                let insets = tabs.view.safeAreaInsets
                print(String(format: "%@ 　标签页 %.0f×%.0f 外观 %ld 安全区 上%.0f 左%.0f 下%.0f 右%.0f", tag,
                             tabs.view.bounds.width, tabs.view.bounds.height, tabs.traitCollection.userInterfaceStyle.rawValue,
                             insets.top, insets.left, insets.bottom, insets.right))
            }
        }
        sampler.stop()
        // 抄到的栈合起来看：每个符号出现在多少份栈里（一份栈里只算一次）。
        let samples = sampler.drain()
        var inclusive: [UInt: Int] = [:]
        var leaves: [UInt: Int] = [:]
        for sample in samples {
            for address in Set(sample.frames) { inclusive[address, default: 0] += 1 }
            if let leaf = sample.frames.first { leaves[leaf, default: 0] += 1 }
        }
        func bySymbol(_ counts: [UInt: Int]) -> [(String, Int)] {
            var merged: [String: Int] = [:]
            for (address, count) in counts { merged[MainThreadStallSampler.symbol(address), default: 0] = max(merged[MainThreadStallSampler.symbol(address), default: 0], count) }
            return merged.sorted { $0.value > $1.value }
        }
        print("\(tag) 抄到 \(samples.count) 份栈")
        for (symbol, count) in bySymbol(inclusive).prefix(260) { print("\(tag) 包含 \(count) \(symbol)") }
        var leafMerged: [String: Int] = [:]
        for (address, count) in leaves { leafMerged[MainThreadStallSampler.symbol(address), default: 0] += count }
        for (symbol, count) in leafMerged.sorted(by: { $0.value > $1.value }).prefix(40) { print("\(tag) 叶子 \(count) \(symbol)") }
    }

    /// 贴在窗口上、跟着窗口变尺寸的一块透明视图：系统每把窗口转一次、换一次外观，记一笔。
    /// 不能用 `isHidden`：藏起来的视图 UIKit 不给它更新 trait、也不排它。
    private final class PassWitness: UIView {
        private(set) var sizes = 0
        private(set) var styles = 0
        private var lastSize = CGSize.zero

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
            autoresizingMask = [.flexibleWidth, .flexibleHeight]
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: PassWitness, _: UITraitCollection) in
                view.styles += 1
                view.setNeedsLayout()
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != lastSize {
                if lastSize != .zero { sizes += 1 }
                lastSize = bounds.size
            }
        }
    }

    /// 进后台 / 回前台的时刻，和那一刻见证视图的计数。通知是在主线程上同步发的，那一刻就记下——
    /// 系统那一串操作紧跟着就来，等用例自己的轮询醒过来再记就晚了。
    private final class Marks: @unchecked Sendable {
        var background: Double?
        var foreground: Double?
        var counts: (sizes: Int, styles: Int) = (0, 0)
        /// 那一刻主线程已经用掉的 CPU（秒）。机器忙的时候「晚回来多久」会虚高，CPU 时间稳得多。
        var cpu = 0.0
    }

    /// 主线程的心跳：每 5 ms 醒一次，晚回来多少记一笔（什么时候回来的、晚了多久）。
    @MainActor
    private final class Heartbeat {
        private(set) var beats: [(time: Double, late: Double)] = []
        private var task: Task<Void, Never>?

        func start() {
            task = Task { [weak self] in
                var last = CACurrentMediaTime()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(5))
                    let now = CACurrentMediaTime()
                    let late = now - last - 0.005
                    if late > 0.008 { self?.beats.append((now, late)) }
                    last = now
                }
            }
        }

        func stop() { task?.cancel() }

        /// `from` 之后 `seconds` 秒里主线程一共忙了多久、最长一次多久（ms）。跨着 `from` 的那一次整段算进来。
        func busy(from: Double, seconds: Double) -> (totalMS: Double, longestMS: Double) {
            let inside = beats.filter { $0.time > from && $0.time - $0.late < from + seconds }
            return (inside.reduce(0) { $0 + $1.late } * 1000, (inside.map(\.late).max() ?? 0) * 1000)
        }
    }

    /// 这一段里抄到的栈：我们自己的符号各出现在多少份里（一份栈里只算一次），取最多的那些；再把卡得最久的那一次从根列出来。
    private static func printHotSpots(_ sampler: MainThreadStallSampler, tag: String, label: String) {
        let samples = sampler.drain()
        var counts: [String: Int] = [:]
        for sample in samples {
            for symbol in Set(sample.frames.map(MainThreadStallSampler.symbol)) where symbol.hasPrefix("uTermMobile.") {
                counts[symbol, default: 0] += 1
            }
        }
        print("\(tag) \(label)：抄到 \(samples.count) 份栈")
        for (symbol, count) in counts.sorted(by: { $0.value > $1.value }).prefix(40) where !symbol.contains("entry_point") {
            print("\(tag) 　\(count) \(symbol.prefix(210))")
        }
        // 卡得最久的那一次：从根往叶子列出来，看是谁起的头（系统的 scene 更新、我们自己改了状态……）。
        if let worst = samples.max(by: { $0.busyMS < $1.busyMS }) {
            print(String(format: "%@ %@：最长一次卡到 %.0fms 时的栈（根在前）", tag, label, worst.busyMS))
            let names = worst.frames.reversed().map(MainThreadStallSampler.symbol)
                .filter { !$0.hasPrefix("XCTestCore") && !$0.hasPrefix("libXCTest") }
            for name in names.prefix(70) { print("\(tag) 　· \(name.prefix(170))") }
        }
    }

    /// App 在后台（和前台）时界面上没人动、但还在发生的事，各要多少主线程、是谁在重算：
    /// - iCloud 导入数据：SwiftData 把读过模型的视图叫醒。用另一个上下文存盘来模拟（改一台主机、每台主机原样再存一遍、
    ///   存一条和界面无关的记录）；
    /// - 开着的会话：终端里的程序报状态（OSC 7501）、改标题。
    /// 实机（iPhone Duo，2026-12-05）离开 App 后的 30–41 秒里主线程断续忙了约 2.7 秒，就是这两类。
    /// 开关：`UTERM_MEASURE=1` + `UTERM_PASS_UPDATES=1`。
    func testQuietUpdateCost() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["UTERM_MEASURE"] == "1", environment["UTERM_PASS_UPDATES"] == "1" else {
            throw XCTSkip("测量探针：设 UTERM_MEASURE=1、UTERM_PASS_UPDATES=1 才跑")
        }
        let mounted = try await mount(environment)
        defer { mounted.restore() }
        let (tag, container, terminals) = (mounted.tag, mounted.container, mounted.terminals)
        let sampler = MainThreadStallSampler(threshold: 0.012, interval: 0.003)
        sampler.start()
        defer { sampler.stop() }

        /// 在别的线程、别的上下文里改完存盘，等它存完。
        func elsewhere(_ edit: @escaping @Sendable (ModelContext) throws -> Void) async {
            await Task.detached {
                let context = ModelContext(container)
                do {
                    try edit(context)
                    try context.save()
                } catch {
                    print("[scene-pass] 另一个上下文存盘失败：\(error)")
                }
            }.value
        }
        /// 像后端输出一样喂给这个标签页的终端。
        func feed(_ tab: TermTab?, _ sequence: String) {
            tab?.controller.terminal.feed(Data(sequence.utf8))
        }
        func status(_ tab: TermTab?, _ state: String) { feed(tab, "\u{1b}]7501;state=\(state):app=claude-code\u{1b}\\") }
        let steps: [(String, () async -> Void)] = [
            ("什么都不做", {}),
            ("改一台主机的上次连接时间", {
                await elsewhere { context in
                    let hosts = try context.fetch(FetchDescriptor<ServerProfile>(sortBy: [SortDescriptor(\.sortOrder)]))
                    hosts.last?.lastConnectedAt = Date()
                }
            }),
            ("每台主机原样再存一遍", {
                await elsewhere { context in
                    for host in try context.fetch(FetchDescriptor<ServerProfile>()) { host.name = host.name }
                }
            }),
            ("存一条主机密钥记录（界面上没人看）", { await elsewhere { $0.insert(KnownHost()) } }),
            ("不在屏上的终端标签页：程序开始工作", { status(terminals.last, "working") }),
            ("不在屏上的终端标签页：程序做完了", { status(terminals.last, "done") }),
            ("不在屏上的终端标签页：状态来回变 10 次", {
                for round in 0 ..< 10 {
                    status(terminals.last, round % 2 == 0 ? "working" : "idle")
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }),
            ("不在屏上的终端标签页：改标题", { feed(terminals.last, "\u{1b}]2;claude — deploy\u{07}") }),
            ("在屏上的终端标签页：程序开始工作", { status(terminals.first, "working") }),
        ]
        for (name, step) in steps {
            _ = sampler.drain()
            let cpu = ProbeMetrics.threadCPUSeconds()
            let start = CACurrentMediaTime()
            var last = start, longest = 0.0
            await step()
            while CACurrentMediaTime() - start < 3 {
                try? await Task.sleep(for: .milliseconds(20))
                let now = CACurrentMediaTime()
                longest = max(longest, now - last - 0.02)
                last = now
            }
            print(String(format: "%@ %@：之后 3s 主线程 CPU %.0fms，最长一次连续忙 %.0fms", tag, name,
                         (ProbeMetrics.threadCPUSeconds() - cpu) * 1000, longest * 1000))
            Self.printHotSpots(sampler, tag: tag, label: name)
        }
    }

    /// 真的把 App 切到后台再切回来，量系统那一串操作（拍切换器快照：换外观、转向，各做一遍再改回来）期间主线程忙了多久。
    ///
    /// 用例自己切不了后台，由外面的脚本切：打印 `[bg-pass] ready` 之后，脚本在模拟器上打开「设置」
    ///（`simctl launch <sim> com.apple.Preferences`），等用例打印 `[bg-pass] background-done` 再把 App 开回来。
    /// 这些都在 `scripts/mobile-background-probe.sh <模拟器 UDID>` 里。测试会话里系统不挂起宿主，所以能一直量到系统做完。
    /// 模拟器（iPhone 18 Pro Max，iOS 27.2）上系统做的是把外观翻过去再翻回来（2 次），不转向；实机 iPhone Duo 两样都做。
    func testBackgroundingCost() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["UTERM_MEASURE"] == "1", environment["UTERM_PASS_BACKGROUND"] == "1" else {
            throw XCTSkip("测量探针：设 UTERM_MEASURE=1、UTERM_PASS_BACKGROUND=1，并由外面的脚本切后台")
        }
        let mounted = try await mount(environment)
        defer { mounted.restore() }
        let (window, tag) = (mounted.window, mounted.tag.replacingOccurrences(of: "[scene-pass]", with: "[bg-pass]"))
        let witness = PassWitness(frame: window.bounds)
        window.addSubview(witness)
        defer { witness.removeFromSuperview() }
        witness.layoutIfNeeded()

        let marks = Marks()
        let center = NotificationCenter.default
        let tokens = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated {
                    marks.background = CACurrentMediaTime()
                    marks.counts = (witness.sizes, witness.styles)
                    marks.cpu = ProbeMetrics.threadCPUSeconds()
                }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated {
                    marks.foreground = CACurrentMediaTime()
                    marks.counts = (witness.sizes, witness.styles)
                    marks.cpu = ProbeMetrics.threadCPUSeconds()
                }
            },
        ]
        defer { tokens.forEach(center.removeObserver) }
        let heartbeat = Heartbeat()
        heartbeat.start()
        defer { heartbeat.stop() }

        /// 等到 `mark` 记下了时刻、并且过了 `seconds` 秒。
        func wait(_ mark: @autoclosure () -> Double?, plus seconds: Double, timeout: Double = 120) async -> Double? {
            let deadline = CACurrentMediaTime() + timeout
            while CACurrentMediaTime() < deadline {
                if let at = mark(), CACurrentMediaTime() > at + seconds { return at }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return nil
        }
        func report(_ label: String, round: Int, from: Double, seconds: Double) {
            let reading = heartbeat.busy(from: from, seconds: seconds)
            print(String(format: "%@ 第 %d 轮 %@之后 %.0fs：主线程 CPU %.0fms，忙 %.0fms（最长一次 %.0fms），窗口变尺寸 %d 次、换外观 %d 次",
                         tag, round, label, seconds, (ProbeMetrics.threadCPUSeconds() - marks.cpu) * 1000,
                         reading.totalMS, reading.longestMS,
                         witness.sizes - marks.counts.sizes, witness.styles - marks.counts.styles))
        }
        let sampler = MainThreadStallSampler(threshold: 0.012, interval: 0.003)
        sampler.start()
        defer { sampler.stop() }
        func hotSpots(_ label: String) { Self.printHotSpots(sampler, tag: tag, label: label) }
        // 对照：什么都不做的 8 秒（心跳、抄栈线程、界面自己的定时器各占多少）。
        do {
            let (start, cpu) = (CACurrentMediaTime(), ProbeMetrics.threadCPUSeconds())
            try await Task.sleep(for: .seconds(8))
            let idle = heartbeat.busy(from: start, seconds: 8)
            print(String(format: "%@ 空转 8s：主线程 CPU %.0fms，忙 %.0fms（最长一次 %.0fms）", tag,
                         (ProbeMetrics.threadCPUSeconds() - cpu) * 1000, idle.totalMS, idle.longestMS))
        }
        for round in 1 ... (Int(environment["UTERM_PASS_ROUNDS"] ?? "") ?? 2) {
            _ = sampler.drain()
            marks.background = nil
            marks.foreground = nil
            print("[bg-pass] ready \(round)")
            guard let left = await wait(marks.background, plus: 8) else {
                XCTFail("等了 120 秒 App 还没进后台（外面的脚本没切？）")
                return
            }
            report("进后台", round: round, from: left, seconds: 8)
            hotSpots("第 \(round) 轮进后台")
            print("[bg-pass] background-done \(round)")
            guard let back = await wait(marks.foreground, plus: 5) else {
                XCTFail("等了 120 秒 App 还没回到前台")
                return
            }
            report("回前台", round: round, from: back, seconds: 5)
            hotSpots("第 \(round) 轮回前台")
        }
    }
}
