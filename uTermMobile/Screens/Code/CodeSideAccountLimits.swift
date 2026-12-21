import SwiftUI
import UIKit
import UDesignKit

// MARK: - 摆在哪

/// iPhone Duo 横握时状态栏那一列（宽约 84pt）里放账号额度的那一块：时间、信号下面，系统竖排的标签栏上面。
///
/// Code 还是工作区标签页时额度就放在这一列（`WorkspaceSideAccountLimits`，2026-12-18 Code 挪到底部标签栏时删了）；
/// 之后挪到了会话列表底部，2026-12-21 用户要求改回这一列。不同的是这一列现在下半截是系统的标签栏（Duo 展开横握实测：
/// 列宽 84、时间区到 124pt、标签栏胶囊 383–644pt），只能用中间那一截（合上横握只剩七十来点，放得下一个圆环）；
/// 连一个圆环都放不下就照旧放列表底部。
///
/// 胶囊在哪 App 读不到：`UITabBar` 只是占着整列的空占位，胶囊是系统在 `FloatingBarHostingView` 里用 SwiftUI 画的，
/// 视图树里没有它的框，App 内也读不到它的辅助功能框（2026-12-21 真机逐一试过）。所以按真机量的尺寸估：
/// 胶囊贴着占位的底边、离底 `verticalBarBottomInset`，高 `verticalBarHeight(tabs:)`。
nonisolated enum CodeSideLimitsPlacement {
    static let ringSize: CGFloat = 34
    static let itemSpacing: CGFloat = 10
    /// 离上面的时间多远。
    static let topGap: CGFloat = 10
    /// 离下面的标签栏多远。
    static let bottomGap: CGFloat = 14
    /// 上面没有状态栏要让时（反过来横握）离顶多远，同标签条的按钮。
    static let topWithoutStatus: CGFloat = 12
    /// 竖排标签栏胶囊离屏幕底多远（Duo 展开横握实测 25）。
    static let verticalBarBottomInset: CGFloat = 25

    /// 竖排标签栏胶囊多高：5 个标签实测 261pt。
    static func verticalBarHeight(tabs: Int) -> CGFloat {
        CGFloat(max(tabs, 1)) * 50 + 11
    }

    /// 最省地方的摆法（只有额度那一个圆环，不写名字、不放上下文）要多高。
    static var minimumHeight: CGFloat { ringSize }

    /// 额度那一块的矩形（全局坐标）；这一列放不下为 nil。
    /// - Parameters:
    ///   - column: 侧列（`MChromeGeometry.sideColumn`）。
    ///   - center: 这一块的横向中心离那一侧屏幕边多远（`MChromeGeometry.sideLimitsCenter`）。
    ///   - screen: 整块屏幕。`root`：安全区内的根视图（顶边、底边按它算）。
    ///   - tabBar: 系统标签栏 `UITabBar` 的框（全局坐标，没有或藏着时为 nil）；不在这一列里的不算。竖条（比宽高）是 Duo
    ///     横握时的整列占位，胶囊按 `verticalBarHeight` 估；横条就是它自己。
    ///   - tabs: 标签栏里有几个标签。
    static func frame(column: (edge: HorizontalEdge, width: CGFloat, statusBottom: CGFloat), center: CGFloat,
                      screen: CGRect, root: CGRect, tabBar: CGRect?, tabs: Int) -> CGRect? {
        let columnMinX = column.edge == .leading ? screen.minX : screen.maxX - column.width
        let columnRange = columnMinX...(columnMinX + column.width)
        let top = root.minY + (column.statusBottom > 0 ? column.statusBottom + topGap : topWithoutStatus)
        var bottom = root.maxY
        if let tabBar, columnRange.contains(tabBar.midX) {
            let barTop = tabBar.height > tabBar.width
                ? tabBar.maxY - verticalBarBottomInset - verticalBarHeight(tabs: tabs)
                : tabBar.minY
            // 标签栏从时间下面就开始了：中间没有空。
            guard barTop > top else { return nil }
            bottom = min(bottom, barTop)
        }
        let height = bottom - bottomGap - top
        guard height >= minimumHeight else { return nil }
        let midX = column.edge == .leading ? screen.minX + center : screen.maxX - center
        return CGRect(x: midX - column.width / 2, y: top, width: column.width, height: height)
    }
}

// MARK: - 那一块

/// 侧列里的额度：先放正在看的会话的上下文，再放一个额度圆环——按需只放一种工具的（正在看的会话那种工具；它没有额度时放
/// 几种里用得最多的，`AgentAccountLimits.headline(of:preferring:)`，同 Mac；不用把每种工具都摆出来，2026-12-21 用户定），
/// 有几种工具时工具标叠在圆环右下角，环下写时间窗短名；颜色按程度蓝 / 黄 / 红（`AgentUsageLevel`）。放不下先去掉环下的字，
/// 再去掉上下文（对话标题旁也有）。点一下弹出全部工具、全部时间窗的明细。
/// 数据与列表底部同一份（`AgentHistoryModel.accountLimits`）；它在这里时列表底部不列也不读（`agentHistoryHidesAccountLimits`），
/// 由这里隔一会儿重读（`agentUsageRefresh`）。
struct CodeSideAccountLimits: View {
    let history: AgentHistoryModel
    let width: CGFloat
    /// 能用的高度（`CodeSideLimitsPlacement.frame`）。
    let height: CGFloat

    /// 明细开着。整块只有这一份：几种摆法（`ViewThatFits`）里不各存一份，换摆法不会留下一份过期的「开着」。
    @State private var showsDetail = false

    var body: some View {
        let rows = history.accountLimits()
        let headline = AgentAccountLimits.headline(of: rows, preferring: history.currentSessionTool)
        let showsTool = rows.count > 1
        let context = history.currentContextUsage
        Button { if !rows.isEmpty { showsDetail = true } } label: {
            ViewThatFits(in: .vertical) {
                column(headline, showsTool: showsTool, context: context, labeled: true)
                column(headline, showsTool: showsTool, context: context, labeled: false)
                column(headline, showsTool: showsTool, context: nil, labeled: false)
            }
            .frame(width: width, height: height, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
        .disabled(rows.isEmpty)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(rows.map { AgentHistoryText.accountLimitsTitle($0.tool) }
            .joined(separator: String(localized: "、", comment: "并列项之间的分隔符"))))
        .accessibilityValue(Text(Self.accessibilityValue(rows, context: context)))
        .popover(isPresented: $showsDetail) {
            CodeSideAccountLimitsPopover(rows: rows)
                .presentationCompactAdaptation(.popover)
        }
        // 这一块不在了（转了屏、换了页）明细跟着收掉，再出来时不自己弹。
        .onDisappear { showsDetail = false }
        .agentUsageRefresh(history)
    }

    private func column(_ headline: (row: AgentAccountLimits, window: AgentRateLimits.Window)?, showsTool: Bool,
                        context: AgentTurnUsage?, labeled: Bool) -> some View {
        VStack(spacing: CodeSideLimitsPlacement.itemSpacing) {
            if let context {
                item(labeled ? AgentHistoryText.usageContext : nil) {
                    CodeQuotaRing(usedPercent: context.contextFraction.map { $0 * 100 },
                                  level: context.contextFraction.map { AgentUsageLevel.of(percent: $0 * 100) } ?? .normal,
                                  text: context.contextFraction == nil ? AgentHistoryText.tokenCount(context.contextTokens) : nil)
                }
            }
            if let headline {
                item(labeled ? AgentHistoryText.rateLimitShortName(headline.window) : nil) {
                    CodeQuotaRing(usedPercent: headline.window.usedPercent, level: AgentUsageLevel.of(headline.window),
                                  tool: showsTool ? headline.row.tool : nil)
                }
            }
        }
        .frame(width: width)
    }

    private func item<Ring: View>(_ label: String?, @ViewBuilder ring: () -> Ring) -> some View {
        // 工具标压在圆环右下角、往外伸出 3pt：名字再往下让一点。
        VStack(spacing: 5) {
            ring()
            if let label {
                Text(verbatim: label)
                    .font(M.sans(10)).foregroundStyle(M.text3)
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .padding(.horizontal, 4)
            }
        }
    }

    private static func accessibilityValue(_ rows: [AgentAccountLimits], context: AgentTurnUsage?) -> String {
        var parts = rows.compactMap { row in
            row.headline.map { "\(row.tool.displayName) \(AgentHistoryText.rateLimitShortName($0)) \(Int($0.usedPercent.rounded()))%" }
        }
        if let context { parts.insert(AgentHistoryText.usageBadge(context), at: 0) }
        return parts.joined(separator: String(localized: "、", comment: "并列项之间的分隔符"))
    }
}

/// 一个圆环（时间窗的额度、会话的上下文）：从 12 点顺时针填到用了几成，正中写数字；颜色按程度：正常是强调色，
/// 快满了黄、满了红（`AgentUsageLevel`）。不知道占了几成（上下文窗口多大不知道）时只画底环，正中写 `text`。
/// 账号额度带 `tool`：把工具标叠在右下角，用 `destinationOut` 在环上挖一圈透明留白，浅深外观和任意底色都干干净净。
private struct CodeQuotaRing: View {
    let usedPercent: Double?
    var level: AgentUsageLevel = .normal
    var text: String? = nil
    var tool: AgentHistoryTool? = nil
    @Environment(\.mAccent) private var accent

    private static let size = CodeSideLimitsPlacement.ringSize
    private static let lineWidth: CGFloat = 3.5
    private static let badgeSize: CGFloat = 13
    private static let badgeHalo: CGFloat = 1.5
    private static let badgeOffset: CGFloat = 3

    var body: some View {
        let percent = usedPercent ?? 0
        let fraction = min(1, max(0, percent / 100))
        let tint = level == .normal ? accent : level.color
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                Circle().stroke(UD.fillSoft, lineWidth: Self.lineWidth)
                if usedPercent != nil {
                    Circle().trim(from: 0, to: fraction)
                        .stroke(tint, style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                Text(verbatim: text ?? String(Int(percent.rounded())))
                    .font(M.mono(text == nil ? 11 : 9, weight: .semibold))
                    .foregroundStyle(level == .normal ? M.text : level.color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, Self.lineWidth + 1)
            }
            .padding(Self.lineWidth / 2)
            .frame(width: Self.size, height: Self.size)
            .overlay(alignment: .bottomTrailing) {
                if tool != nil {
                    RoundedRectangle(cornerRadius: Self.badgeSize * 0.28 + Self.badgeHalo, style: .continuous)
                        .frame(width: Self.badgeSize + Self.badgeHalo * 2, height: Self.badgeSize + Self.badgeHalo * 2)
                        .offset(x: Self.badgeOffset + Self.badgeHalo, y: Self.badgeOffset + Self.badgeHalo)
                        .blendMode(.destinationOut)
                }
            }
            .compositingGroup()

            if let tool {
                AgentHistoryToolBadge(tool: tool, size: Self.badgeSize)
                    .offset(x: Self.badgeOffset, y: Self.badgeOffset)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// 点额度弹出的明细。按内容的高度要（`idealHeight`），放不下时（Duo 横握、键盘弹起，屏幕顶和键盘之间只剩一点）系统把
/// 弹出框收矮，内容在里面滚，不会被顶边切掉、被键盘盖住（实机反馈）。
private struct CodeSideAccountLimitsPopover: View {
    let rows: [AgentAccountLimits]
    @State private var contentHeight: CGFloat?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows, id: \.tool) { row in
                    AgentAccountLimitsDetail(row: row)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(idealHeight: contentHeight)
    }
}

// MARK: - 系统标签栏在哪

/// 系统标签栏 `UITabBar` 在屏幕上的矩形（全局坐标），没有或藏着时为 nil。SwiftUI 读不到它，沿 UIKit 的响应链找到
/// `UITabBarController` 去读。转屏、标签栏进出场后位置要过一会儿才稳定，布局一变就在 0.4 s、1.2 s
/// 各补读一次（同 `MChromeMeasurer`）。
struct MTabBarFrameProbe: UIViewRepresentable {
    let onChange: (CGRect?) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onChange = onChange
        view.read()
    }

    final class ProbeView: UIView {
        var onChange: ((CGRect?) -> Void)?
        /// 上一次报的（外层 nil = 还没报过）。
        private var reported: CGRect??
        private var followUp: DispatchWorkItem?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            readNowAndLater()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            readNowAndLater()
        }

        private func readNowAndLater() {
            read()
            followUp?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.read()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.read() }
            }
            followUp = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }

        func read() {
            let frame = Self.tabBarFrame(from: self)
            if let reported, reported == frame { return }
            reported = .some(frame)
            // 不在视图更新的中途改 SwiftUI 的状态。
            DispatchQueue.main.async { [weak self] in self?.onChange?(frame) }
        }

        /// `UITabBar` 的框（窗口坐标）。Duo 横握时它是占着整列的空占位，胶囊在哪读不到，由 `CodeSideLimitsPlacement` 估。
        static func tabBarFrame(from view: UIView) -> CGRect? {
            guard let window = view.window else { return nil }
            var responder: UIResponder? = view
            while let current = responder {
                if let controller = current as? UITabBarController {
                    let bar = controller.tabBar
                    guard !bar.isHidden, bar.alpha > 0.01, bar.window != nil, !bar.bounds.isEmpty else { return nil }
                    return bar.convert(bar.bounds, to: window)
                }
                responder = current.next
            }
            return nil
        }
    }
}
