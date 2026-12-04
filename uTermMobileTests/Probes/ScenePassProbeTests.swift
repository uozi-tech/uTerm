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
/// `run`（配 `code`：继续选中的会话，右边换成终端、记录压在下面；默认不带）。
/// `UTERM_PASS_SEED`：主机页的数据规模（`smoke` / `realistic`，默认 `realistic`）。
/// 默认跳过（测量门）：`TEST_RUNNER_UTERM_MEASURE=1` 打开，单独跑。
///
/// 模拟器（iPhone 18 Pro Max，2026-12-05，100 台主机、300 个会话、长记录压在终端下面，全挂 + `run`），
/// 每一遍「最长一次连续忙」：被盖住的层不定住时换外观 199–244 ms、转向 426–512 ms；
/// 定住后（`MobileTabShellLayer` + `mFreezesWhenCovered`）换外观 57–75 ms、转向 93–141 ms。
/// 只挂 `tabs,workspace,terminals`：换外观 103–160 → 3–15 ms，转向 158–272 → 19–26 ms。
@MainActor
final class ScenePassProbeTests: XCTestCase {
    private typealias F = MobileClaudeFixture

    private final class Host: UIHostingController<AnyView> {
        override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }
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

    func testScenePassCost() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["UTERM_MEASURE"] == "1" else {
            throw XCTSkip("测量探针：设 UTERM_MEASURE=1 才跑（会换掉宿主主窗口的根视图、真的转屏，单独跑）")
        }
        let parts = Set((environment["UTERM_PASS_PARTS"] ?? "tabs,workspace,code,terminals").split(separator: ",").map(String.init))
        let seed: MobileFixtures.Seed = environment["UTERM_PASS_SEED"] == "smoke" ? .smoke : .realistic
        let suite = "ScenePassProbeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try MobileFixtures.modelContainer(seed: seed)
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
            for index in 0 ..< 2 {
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
                    tab.finishCover(run.id)
                }
                print("[scene-pass] 记录压在终端下面：\(tab.runs.focused?.showsTerminal == true)")
            } else if parts.contains("run") {
                print("[scene-pass] 没法继续这个会话，记录没被盖住")
            }
            history = tab
        }
        let store = MobileStore()
        store.tab = .hosts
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
        defer {
            window.rootViewController = original
            window.overrideUserInterfaceStyle = originalStyle
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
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
                .environment(\.mAccent, M.accent)
                .tint(M.accent)
                .mMeasuresChrome()))
        window.rootViewController = host
        host.view.layoutIfNeeded()
        CATransaction.flush()
        let tag = "[scene-pass] parts=\(parts.sorted().joined(separator: "+"))"
        print(String(format: "%@ 挂载同步部分 %.0fms，屏幕 %.0f×%.0f，会话 %d 个", tag, (CACurrentMediaTime() - mountStart) * 1000,
                     window.bounds.width, window.bounds.height, history?.connection.history?.files.count ?? 0))
        try await Task.sleep(for: .seconds(3))
        window.endEditing(true)
        try await Task.sleep(for: .seconds(1))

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
        for (name, trigger) in steps {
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
        for tab in terminals { tab.controller.close() }
        history?.close()
    }
}
