import SwiftUI
import UDesignKit

/// iPhone Duo 横握时状态栏那一列（宽约 84pt）里的账号额度：Agent / 分屏开关下面，先放正在看的会话的上下文，
/// 再每种工具放一个圆环——最紧的那个时间窗（`AgentAccountLimits.headline`），工具标叠在圆环右下角，环下写时间窗短名，
/// 颜色按程度蓝 / 黄 / 红（`AgentUsageLevel`）。点一下弹出全部工具、全部时间窗的明细（同侧栏底部那一行点开的）。
/// 数据与侧栏底部同一份（`AgentHistoryModel.accountLimits`）；这一列接走了列表底部的重读（`agentUsageRefresh`）。
struct WorkspaceSideAccountLimits: View {
    let history: AgentHistoryModel
    let width: CGFloat

    @State private var showsDetail = false

    var body: some View {
        let rows = history.accountLimits()
        VStack(spacing: 14) {
            // 先放正在看的会话的上下文（知道窗口多大画占了几成，不知道只写 token 数），额度排在后面：Duo 合上横握时
            // 这一列只有约 466pt 高，上下文比额度常看。
            if let usage = history.currentContextUsage {
                VStack(spacing: 4) {
                    WorkspaceQuotaRing(usedPercent: usage.contextFraction.map { $0 * 100 },
                                       level: usage.contextFraction.map { AgentUsageLevel.of(percent: $0 * 100) } ?? .normal,
                                       text: usage.contextFraction == nil
                                           ? AgentHistoryText.tokenCount(usage.contextTokens) : nil)
                    Text(AgentHistoryText.usageContext)
                        .font(M.sans(10)).foregroundStyle(M.text3)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    // 用了多少 / 窗口多大（不知道窗口时圆环里已经写了用了多少）。
                    if let window = usage.contextWindow {
                        Text(verbatim: AgentHistoryText.tokenCount(usage.contextTokens) + "/" + AgentHistoryText.tokenCount(window))
                            .font(M.mono(9.5)).foregroundStyle(M.text3)
                            .lineLimit(1).minimumScaleFactor(0.6)
                            .padding(.horizontal, 4)
                    }
                }
                .frame(width: width)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text(AgentHistoryText.usageBadge(usage)))
            }
            if !rows.isEmpty { limits(rows) }
        }
        // 这一列接走了列表底部那一行（那一行不再读），这里隔一会儿重读，缺着上下文时很快再读。
        .agentUsageRefresh(history)
    }

    private func limits(_ rows: [AgentAccountLimits]) -> some View {
        Button { showsDetail.toggle() } label: {
            VStack(spacing: 14) {
                ForEach(rows, id: \.tool) { row in
                    if let window = row.headline {
                        VStack(spacing: 5) {
                            WorkspaceQuotaRing(usedPercent: window.usedPercent, level: AgentUsageLevel.of(window),
                                               tool: row.tool)
                            Text(AgentHistoryText.rateLimitShortName(window))
                                .font(M.sans(10)).foregroundStyle(M.text3)
                                .lineLimit(1).minimumScaleFactor(0.7)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .frame(width: width)
            .contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
        .accessibilityLabel(Text(rows.map { AgentHistoryText.accountLimitsTitle($0.tool) }.joined(separator: ", ")))
        .accessibilityValue(Text(rows.compactMap { row in
            row.headline.map { "\(row.tool.displayName) \(AgentHistoryText.rateLimitShortName($0)) \(Int($0.usedPercent.rounded()))%" }
        }.joined(separator: ", ")))
        .popover(isPresented: $showsDetail) {
            WorkspaceAccountLimitsPopover(rows: rows)
                .presentationCompactAdaptation(.popover)
        }
    }
}

/// 一个圆环（时间窗的额度、会话的上下文）：从 12 点顺时针填到用了几成，正中写数字；颜色按程度：正常是强调色，
/// 快满了黄、满了红（`AgentUsageLevel`）。不知道占了几成（上下文窗口多大不知道）时只画底环，正中写 `text`。
/// 账号额度带 `tool`：把工具标叠在右下角，用 `destinationOut` 在环上挖一圈透明留白，浅深外观和任意底色都干干净净。
private struct WorkspaceQuotaRing: View {
    let usedPercent: Double?
    var level: AgentUsageLevel = .normal
    var text: String? = nil
    var tool: AgentHistoryTool? = nil
    @Environment(\.mAccent) private var accent

    private static let size: CGFloat = 40
    private static let lineWidth: CGFloat = 4
    private static let badgeSize: CGFloat = 14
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
                Text(verbatim: text ?? "\(Int(percent.rounded()))")
                    .font(M.mono(text == nil ? 12 : 9.5, weight: .semibold))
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
/// 弹出框收矮，内容在里面滚，不再被顶边切掉、被键盘盖住（实机反馈）。
private struct WorkspaceAccountLimitsPopover: View {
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
