import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// Code 侧栏最底下的账号额度与上下文那一条：在哪、长什么样。
@MainActor
final class ClaudeHistoryUsageDockTests: XCTestCase {
    private typealias Session = MobileFakeAgentSource.Session

    /// Duo 展开横屏实测的底部安全区（见 `MobileConsoleView.composerBottomPadding`）。
    private static let duoBottomSafeArea: CGFloat = 38
    private static let listWidth: CGFloat = 300

    // MARK: - 位置

    /// 底下只有 Home 指示条（或者什么都没有）时，卡片和右边对话的输入框一样压进去、底边齐平
    ///（原来停在安全区上沿，比输入框高一截、下面还露着一行会话，2026-12-21 用户报）。
    func test_card_sits_level_with_the_composer_above_the_home_indicator() {
        for safeArea: CGFloat in [0, 20, 34, Self.duoBottomSafeArea, AgentHistoryUsageDock.homeIndicatorMaxInset] {
            XCTAssertEqual(AgentHistoryUsageDock.bottomPadding(safeArea: safeArea),
                           MobileConsoleView.composerBottomPadding(safeArea: safeArea),
                           "安全区 \(safeArea)：和输入框一个位置")
        }
        XCTAssertEqual(Self.duoBottomSafeArea + AgentHistoryUsageDock.bottomPadding(safeArea: Self.duoBottomSafeArea), 25,
                       "Duo 横屏：底边离屏幕底 25pt，同输入框")
    }

    /// 底下还有标签栏（窄屏 iPhone 上列表露着时）或者键盘：不往里压，离它们 8pt。
    func test_card_stays_clear_of_tab_bar_and_keyboard() {
        for safeArea: CGFloat in [83, 102, 336] {
            XCTAssertEqual(AgentHistoryUsageDock.bottomPadding(safeArea: safeArea), 8, "安全区 \(safeArea)")
        }
    }

    // MARK: - Duo 横握：状态栏那一列

    /// Duo 展开横握（2026-12-21 真机）：右边一列宽 84，时间区到 124；`UITabBar` 是占着整列的占位 (882, 0, 69×669)，
    /// 看得见的胶囊在 383–644（截图量的，App 读不到）。额度放在时间下面、胶囊上面，中心跟着时间（离右沿 48）。
    func test_side_column_block_sits_between_the_time_and_the_tab_bar() throws {
        let screen = CGRect(x: 0, y: 0, width: 951, height: 669)
        XCTAssertEqual(669 - CodeSideLimitsPlacement.verticalBarBottomInset
                       - CodeSideLimitsPlacement.verticalBarHeight(tabs: 5), 383, "5 个标签的胶囊上沿")
        let frame = try XCTUnwrap(CodeSideLimitsPlacement.frame(
            column: (.trailing, 84, 124), center: 48, screen: screen,
            root: CGRect(x: 0, y: 0, width: 867, height: 649),
            tabBar: CGRect(x: 882, y: 0, width: 69, height: 669), tabs: 5))
        XCTAssertEqual(frame.minY, 124 + CodeSideLimitsPlacement.topGap, "时间下面")
        XCTAssertEqual(frame.maxY, 383 - CodeSideLimitsPlacement.bottomGap, "标签栏上面")
        XCTAssertEqual(frame.midX, 951 - 48, "跟着时间对齐")
        XCTAssertEqual(frame.width, 84)
    }

    /// Duo 合上横握（左边一列，466pt 高）：标签栏上面只剩七十来点，按需只放一种工具的额度，放得下一个圆环。
    /// 连一个圆环都放不下（标签多到胶囊顶到时间下面）就照旧放列表底部。
    func test_side_column_fits_one_ring_when_folded_and_falls_back_when_too_short() throws {
        let column: (edge: HorizontalEdge, width: CGFloat, statusBottom: CGFloat) = (.leading, 84, 82)
        let screen = CGRect(x: 0, y: 0, width: 678, height: 466)
        let root = CGRect(x: 84, y: 0, width: 594, height: 446)
        let bar = CGRect(x: 0, y: 0, width: 69, height: 466)
        let folded = try XCTUnwrap(CodeSideLimitsPlacement.frame(
            column: column, center: 42, screen: screen, root: root, tabBar: bar, tabs: 5))
        XCTAssertGreaterThanOrEqual(folded.height, CodeSideLimitsPlacement.minimumHeight)
        XCTAssertEqual(folded.midX, 42, "左边一列按列宽居中")
        XCTAssertNil(CodeSideLimitsPlacement.frame(
            column: column, center: 42, screen: screen, root: root, tabBar: bar, tabs: 7))
    }

    /// 标签栏不在这一列里（横在屏幕底部、藏起来了）就不管它，一直用到安全区底边。
    func test_tab_bar_outside_the_column_does_not_limit_the_block() throws {
        let frame = try XCTUnwrap(CodeSideLimitsPlacement.frame(
            column: (.trailing, 84, 124), center: 48, screen: CGRect(x: 0, y: 0, width: 951, height: 669),
            root: CGRect(x: 0, y: 0, width: 867, height: 649),
            tabBar: CGRect(x: 0, y: 600, width: 867, height: 49), tabs: 5))
        XCTAssertEqual(frame.maxY, 649 - CodeSideLimitsPlacement.bottomGap)
        XCTAssertNotNil(CodeSideLimitsPlacement.frame(
            column: (.trailing, 84, 124), center: 48, screen: CGRect(x: 0, y: 0, width: 951, height: 669),
            root: CGRect(x: 0, y: 0, width: 867, height: 649), tabBar: nil, tabs: 5))
    }

    // MARK: - 标题块

    /// 标题块改用 `AgentTranscriptTitleLayout`（「上下文」标记只有一份，「用量」弹框的开关不再在两种排法里各存一份）：
    /// 摆法照旧——标题加标记放得下一行就一行，放不下标记挪到第二行开头。
    func test_title_layout_keeps_one_line_until_the_title_and_badges_do_not_fit() {
        let font = Font.system(size: 15)
        let titleHeight = UIHostingController(rootView: Text(verbatim: "标题").font(font))
            .sizeThatFits(in: CGSize(width: 1000, height: 1000)).height
        func height(_ title: String, width: CGFloat) -> CGFloat {
            let block = AgentTranscriptTitleLayout {
                Text(verbatim: title).font(font).lineLimit(1)
                Color.clear.frame(width: 60, height: 16)
                Color.clear.frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity).frame(height: 14)
            }
            return UIHostingController(rootView: block).sizeThatFits(in: CGSize(width: width, height: 1000)).height
        }
        XCTAssertEqual(height("短标题", width: 300), max(titleHeight, 16) + AgentTranscriptTitleLayout.oneLineRowSpacing + 14,
                       accuracy: 0.5, "一行：标题、标记同一行，下面是目录")
        XCTAssertEqual(height(String(repeating: "很长的标题", count: 12), width: 300),
                       titleHeight + AgentTranscriptTitleLayout.twoLineRowSpacing + 16,
                       accuracy: 0.5, "两行：标题独占一行，标记挪到第二行开头")
    }

    // MARK: - 截图（给人看）

    /// 截图给人看（按需）：`TEST_RUNNER_UTERM_STYLE_SHOTS_DIR=/path`。左边是侧栏（三种工具都有额度、上下文不知道窗口多大；
    /// 只有一种工具、上下文知道窗口），右边是按输入框的公式摆的一块替身，看两栏底边齐不齐。浅色、深色各一张。
    func test_snapshot() async throws {
        guard let dir = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"], !dir.isEmpty else {
            throw XCTSkip("未设置 UTERM_STYLE_SHOTS_DIR")
        }
        defer { MobileProbeWindow.closeAll() }
        let now = Date()
        let cases: [(name: String, tools: [AgentHistoryTool], context: AgentTurnUsage)] = [
            ("multi", [.claude, .codex, .antigravity],
             AgentTurnUsage(model: nil, contextTokens: 136_000, outputTokens: 900, contextWindow: nil, rateLimits: nil)),
            ("single", [.claude],
             AgentTurnUsage(model: nil, contextTokens: 84_000, outputTokens: 900, contextWindow: 200_000, rateLimits: nil)),
        ]
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for item in cases {
            let history = await makeHistory(tools: item.tools, now: now)
            history.statusLines = Dictionary(uniqueKeysWithValues: item.tools.enumerated().map { index, tool in
                (tool, AgentStatusLineSnapshot(rateLimits: Self.limits(used: [38, 31, 52][index], tool: tool, now: now),
                                               at: now))
            })
            // 看着的会话不在列表里：不去读它的记录末尾，上下文用这里给的。
            history.contextSessionPath = "/fake/context.jsonl"
            try? await Task.sleep(for: .milliseconds(50))
            history.contextUsage = ("/fake/context.jsonl", item.context, now)

            // 状态栏那一列里的那一块（Duo 展开横握：84 宽，时间与标签栏之间约 235 高）。
            for scheme in [ColorScheme.light, .dark] {
                let column = CodeSideAccountLimits(history: history, width: 84, height: 235)
                    .background(M.surface)
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: column)
                renderer.scale = 3
                let data = try XCTUnwrap(renderer.uiImage?.pngData())
                try data.write(to: URL(fileURLWithPath: dir)
                    .appendingPathComponent("usage-side-\(item.name)-\(scheme == .dark ? "dark" : "light").png"))
            }

            for style in [UIUserInterfaceStyle.light, .dark] {
                let size = CGSize(width: Self.listWidth + 1 + 360, height: 560)
                let rig = MobileProbeRig(label: "usage-dock-\(item.name)", size: size, placement: .offScreen)
                rig.mount(page(history))
                rig.window?.overrideUserInterfaceStyle = style
                try? await Task.sleep(for: .milliseconds(600))
                let png = try XCTUnwrap(rig.capturePNG())
                let suffix = style == .dark ? "dark" : "light"
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("usage-dock-\(item.name)-\(suffix).png"))
                await rig.close()
            }
        }
    }

    /// 侧栏 + 右边一栏（底下一块按输入框公式摆的替身），底部留出 Duo 的安全区。
    private func page(_ history: AgentHistoryModel) -> some View {
        HStack(spacing: 0) {
            ClaudeHistoryList(history: history, newSession: nil, reveal: .constant(nil))
                .frame(width: Self.listWidth)
            Rectangle().fill(M.border).frame(width: 1)
            ComposerStandIn()
        }
        .background(M.surface)
        .safeAreaPadding(.bottom, Self.duoBottomSafeArea)
    }

    /// 右边那一栏：空白，底下一块和输入框一样大小、一样位置的玻璃卡片。
    private struct ComposerStandIn: View {
        @State private var bottomSafeArea: CGFloat = 0

        var body: some View {
            Color.clear
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    let shape = RoundedRectangle(cornerRadius: MRadius.concentric(34 / 2, inset: 8), style: .continuous)
                    Color.clear
                        .frame(height: 92)
                        .mComposerSurface(shape)
                        .padding(.horizontal, 10)
                        .padding(.bottom, MobileConsoleView.composerBottomPadding(safeArea: bottomSafeArea))
                }
                .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomSafeArea = $0 }
        }
    }

    // MARK: - 假数据

    private static func limits(used: Double, tool: AgentHistoryTool, now: Date) -> AgentRateLimits {
        AgentRateLimits(
            primary: .init(usedPercent: used, windowMinutes: 5 * 60, resetsAt: now.addingTimeInterval(2 * 3600)),
            secondary: .init(usedPercent: used / 2, windowMinutes: 7 * 24 * 60,
                             resetsAt: now.addingTimeInterval(3 * 86_400)))
    }

    private func makeHistory(tools: [AgentHistoryTool], now: Date) async -> AgentHistoryModel {
        let titles = ["整理侧栏底部额度的位置", "预约信息修改同步异常", "排查电源服务进程占用", "跨设备拖动窗口",
                      "补齐日志轮转", "重写搜索结果高亮", "升级终端引擎", "修复分屏焦点", "清理旧的缓存目录",
                      "核对发布日志", "补充多语言文案", "整理测试夹具"]
        let sources = tools.map { tool -> any AgentHistorySource in
            let sessions = (0..<36).map { i in
                Session(id: String(format: "%08x-1111-4222-8333-%012x", i + 1, i + 1 + tools.firstIndex(of: tool)! * 100),
                        projectID: ClaudeProjectPath.encode("/srv/demo"),
                        projectDirectory: "/srv/demo", resumeDirectory: "/srv/demo",
                        title: titles[i % titles.count],
                        modifiedAt: now.addingTimeInterval(-TimeInterval(i * 600 + (tools.firstIndex(of: tool) ?? 0) * 60)))
            }
            return MobileFakeAgentSource(tool: tool, sessions: sessions)
        }
        let history = AgentHistoryModel(source: AgentHistoryCompositeSource(sources, patience: nil),
                                        preferredDirectory: nil, followsCurrentProject: false)
        await history.start()
        for _ in 0..<200 {
            if !history.hasMore && !history.isListing { break }
            if history.hasMore { history.loadMore() }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return history
    }
}
