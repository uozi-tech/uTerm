import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// iOS 上几处「内容会变长」的界面，每一步占主线程多少：输入框按键、长文件预览、主机页、命令面板搜索。
///
/// 读数是主线程 CPU 时间（`ProbeMetrics.threadCPUSeconds`），不是墙钟：SwiftUI 的更新分在好几轮主循环里做，
/// 机器上别的编译也会把墙钟拉长。绝对值只打印；闸门只看「随内容长度涨不涨」。
@MainActor
final class NativeSurfaceCostProbeTests: XCTestCase {

    /// 做一件事、把它引起的主循环都转完，返回主线程 CPU 毫秒。
    private func cost(settle: Double = 0.05, _ action: () -> Void) -> Double {
        let start = ProbeMetrics.threadCPUSeconds()
        action()
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        CATransaction.flush()
        return (ProbeMetrics.threadCPUSeconds() - start) * 1000
    }

    private func views<V: UIView>(_ type: V.Type, in root: UIView) -> [V] {
        ((root as? V).map { [$0] } ?? []) + root.subviews.flatMap { views(type, in: $0) }
    }

    private func script(_ bytes: Int) -> String {
        var text = ""
        var line = 0
        while text.utf8.count < bytes {
            text += "echo \"step \(line)\" && systemctl restart worker-\(line)@prod.service || exit 1\n"
            line += 1
        }
        return String(text.prefix(bytes))
    }

    // MARK: - 输入框

    @Observable final class Draft { var text = "" }

    private struct Growing: View {
        @Bindable var draft: Draft
        var body: some View {
            TextField("消息", text: $draft.text, axis: .vertical)
                .font(M.sans(16)).lineLimit(1...6).padding(16)
        }
    }

    private struct Composer: View {
        @Bindable var draft: Draft
        @State private var focused = false
        var body: some View {
            MComposerField(placeholder: "消息", text: $draft.text, isFocused: $focused,
                           accessibilityName: "消息", onReturn: {}, onEscape: nil).padding(16)
        }
    }

    private struct Area: View {
        @Bindable var draft: Draft
        var body: some View { MTextArea(text: $draft.text, minHeight: 160).padding(16) }
    }

    private func keystroke(_ label: String, bytes: Int, _ view: (Draft) -> AnyView) async throws -> Double {
        let draft = Draft()
        draft.text = script(bytes)
        let rig = MobileProbeRig(label: label)
        rig.mount(VStack { view(draft); Spacer() })
        try await Task.sleep(for: .milliseconds(300))
        let field = try XCTUnwrap(views(UITextView.self, in: rig.requireHost()).first)
        XCTAssertEqual(field.text.utf8.count, bytes, "\(label)：预置的文字没进输入框")
        var samples: [Double] = []
        for _ in 0..<12 { samples.append(cost { field.insertText("a") }) }
        XCTAssertEqual(draft.text.utf8.count, bytes + 12, "\(label)：按键没回到绑定")
        let p50 = ProbeMetrics.percentile(samples, 0.5)
        print(String(format: "[ios-key] %@ bytes=%d cpu-p50=%.2fms max=%.2fms", label, bytes, p50, samples.max() ?? 0))
        await rig.close()
        return p50
    }

    func testKeystrokeCost() async throws {
        defer { MobileProbeWindow.closeAll() }
        for bytes in [0, 10_000, 100_000] {
            _ = try await keystroke("textfield-vertical", bytes: bytes) { AnyView(Growing(draft: $0)) }
            _ = try await keystroke("composer", bytes: bytes) { AnyView(Composer(draft: $0)) }
            _ = try await keystroke("text-area", bytes: bytes) { AnyView(Area(draft: $0)) }
        }
    }

    // MARK: - 文件预览

    private func preview(_ label: String, path: String, data: Data) async throws {
        let provider = MobileFakeSFTPProvider(entries: 0)
        try await provider.seedFile(path, data: data)
        let controller = MobileFilePreviewController(path: path) { provider }
        controller.reload()
        for _ in 0..<400 {
            if case .loading = controller.phase { try await Task.sleep(for: .milliseconds(25)) } else { break }
        }
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        let host = try XCTUnwrap(MobileFixtures.firstServer(in: container))
        let tab = FilePreviewTab(host: host, controller: controller)
        let rig = MobileProbeRig(label: label)
        let mount = cost(settle: 0.4) { _ = rig.mount(FilePreviewSessionBody(tab: tab) {}) }
        let scroll = try XCTUnwrap(views(UIScrollView.self, in: rig.requireHost())
            .max { $0.contentSize.height < $1.contentSize.height })
        var steps: [Double] = []
        for step in 1...60 {
            let slack = max(0, scroll.contentSize.height - scroll.bounds.height)
            steps.append(cost(settle: 0.012) {
                scroll.setContentOffset(CGPoint(x: 0, y: min(slack, CGFloat(step) * 180)), animated: false)
                rig.layout()
            })
        }
        print(String(format: "[ios-preview] %@ bytes=%d mount-cpu=%.1fms scroll-p50=%.2fms scroll-p95=%.2fms content=%.0fx%.0f rss=%.0fMB",
                     label, data.count, mount, ProbeMetrics.percentile(steps, 0.5), ProbeMetrics.percentile(steps, 0.95),
                     scroll.contentSize.width, scroll.contentSize.height, ProbeMetrics.footprintMB()))
        attachProbePNG(rig.capturePNG(), name: label)
        await rig.close()
    }

    func testFilePreviewCost() async throws {
        defer { MobileProbeWindow.closeAll() }
        try await preview("small-log", path: "/a.txt", data: Data(script(4_000).utf8))
        try await preview("1900-lines", path: "/b.txt", data: Data(script(150_000).utf8))
        try await preview("1900-lines-sh", path: "/b.sh", data: Data(script(150_000).utf8))
        try await preview("2MB-log", path: "/c.log", data: Data(script(2_000_000).utf8))
    }

    /// 一整行的压缩 JSON。单列：换写法之前要好几秒。
    func testFilePreviewOneLineCost() async throws {
        defer { MobileProbeWindow.closeAll() }
        let json = "[" + (0..<4_000).map { "{\"id\":\($0),\"name\":\"worker-\($0)\"}" }.joined(separator: ",") + "]"
        try await preview("one-line-json", path: "/d.dat", data: Data(json.utf8))
    }

    // MARK: - 主机页

    func testHostsScreenCost() async throws {
        defer { MobileProbeWindow.closeAll() }
        for servers in [20, 100, 120, 600] {
            let seed = MobileFixtures.Seed(servers: servers, groups: 8, keys: 4, commands: 0, runs: 0, sessions: 0)
            let container = try MobileFixtures.modelContainer(seed: seed)
            let rig = MobileProbeRig(label: "hosts-\(servers)")
            let mount = cost(settle: 0.6) {
                _ = rig.mount(HomeScreen()
                    .environment(MobileStore())
                    .environment(CloudKitSyncMonitor())
                    .environment(RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())))
                    .modelContainer(container))
            }
            let host = try XCTUnwrap(MobileFixtures.firstServer(in: container))
            var edits: [Double] = []
            for i in 0..<8 { edits.append(cost(settle: 0.1) { host.name = "renamed-\(i)" }) }
            let scroll = try XCTUnwrap(views(UIScrollView.self, in: rig.requireHost())
                .max { $0.contentSize.height < $1.contentSize.height })
            var steps: [Double] = []
            for step in 1...80 {
                let slack = max(0, scroll.contentSize.height - scroll.bounds.height)
                steps.append(cost(settle: 0.012) {
                    scroll.setContentOffset(CGPoint(x: 0, y: min(slack, CGFloat(step) * 120)), animated: false)
                    rig.layout()
                })
            }
            print(String(format: "[ios-hosts] n=%d mount-cpu=%.1fms edit-one-cpu=%.1fms scroll-p50=%.2fms scroll-p95=%.2fms",
                         servers, mount, ProbeMetrics.percentile(edits, 0.5),
                         ProbeMetrics.percentile(steps, 0.5), ProbeMetrics.percentile(steps, 0.95)))
            await rig.close()
        }
    }

    // MARK: - 命令面板

    func testPaletteSearchCost() throws {
        for servers in [100, 2_000] {
            let seed = MobileFixtures.Seed(servers: servers, groups: 20, keys: 20, commands: 50, runs: 0, sessions: 0)
            let container = try MobileFixtures.modelContainer(seed: seed)
            let hosts = try container.mainContext.fetch(FetchDescriptor<ServerProfile>())
            let commands = try container.mainContext.fetch(FetchDescriptor<QuickCommand>())
            let keys = try container.mainContext.fetch(FetchDescriptor<SSHKey>())
            let groups = try container.mainContext.fetch(FetchDescriptor<ServerGroup>())
            let memo = PaletteMemo()
            var samples: [Double] = []
            for query in ["w", "we", "web", "web-", "web-1", "web-12", "x", "xy", "10", "10."] {
                let start = CFAbsoluteTimeGetCurrent()
                _ = memo.results(query: query, hosts: hosts, commands: commands, keys: keys, groups: groups)
                samples.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            }
            print(String(format: "[ios-palette] hosts=%d first=%.2fms p50=%.2fms max=%.2fms", servers, samples[0],
                         ProbeMetrics.percentile(samples, 0.5), samples.max() ?? 0))
        }
    }
}
