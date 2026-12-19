import SwiftUI
import UDesignKit

/// 历史会话里两端共用的几块：对话页顶上的横条、加载控件、标题块、拷贝菜单项；列表的读取 / 空 / 失败状态与列表底部。
/// 两端的标题行、列表本身仍各写（布局不同：手机上放不下要折两行、留 44pt 点按）。
///
/// 两端各有一份同名的小件（控件出处不同）：`AgentHistoryActionButton`、`AgentHistorySpinner`、`AgentHistoryProgressView`、
/// `AgentHistoryStateView`、`AgentHistoryWarningNote`。

/// 横条、加载控件上按钮的图标（两端的图标出处不同，`AgentHistoryActionButton` 各自对应）。
enum AgentHistoryActionIcon {
    case up, down, toLatest, retry
}

extension AgentHistoryContinuation.Link {
    /// 要翻过去的那一份。
    var file: AgentHistorySessionFile {
        switch self {
        case .previous(let file), .next(let file): return file
        }
    }

    var isPrevious: Bool {
        if case .previous = self { return true }
        return false
    }
}

// MARK: - 对话页

/// 标题行下面的横条：从命中处打开（后面还没读到末尾）、「接着往下聊」串起来的另一段。各带一条分隔线。
struct AgentTranscriptBanners: View {
    let transcript: AgentTranscriptModel
    let continuation: AgentHistoryContinuation.Link?
    /// 从搜索命中处打开的：换回从末尾打开。
    let onJumpToLatest: () -> Void
    let onOpenPart: (AgentHistorySessionFile) -> Void

    var body: some View {
        if transcript.opensAtHit, !transcript.reachedEnd {
            AgentTranscriptBanner(systemImage: "text.magnifyingglass", text: AgentHistoryText.openedAtHit,
                                  actionTitle: AgentHistoryText.jumpToLatest, actionIcon: .toLatest,
                                  action: onJumpToLatest)
            Rectangle().fill(UD.border).frame(height: 1)
        }
        if let continuation {
            AgentTranscriptBanner(systemImage: "arrow.triangle.branch",
                                  text: AgentHistoryText.continuationNotice(continuation),
                                  actionTitle: AgentHistoryText.continuationAction(continuation),
                                  actionIcon: continuation.isPrevious ? .up : .down) { onOpenPart(continuation.file) }
            Rectangle().fill(UD.border).frame(height: 1)
        }
    }
}

/// 一条横条：说一句，右边一个按钮。Mac 前面带图标、一行；手机上字多折两行。
private struct AgentTranscriptBanner: View {
    let systemImage: String
    let text: String
    let actionTitle: String
    let actionIcon: AgentHistoryActionIcon
    let action: () -> Void

    var body: some View {
        let style = AgentTranscriptStyle.platform
        HStack(spacing: 8) {
            if style.bannerShowsIcon {
                Image(systemName: systemImage)
                    .font(style.font(11))
                    .foregroundStyle(UD.text3)
            }
            Text(text)
                .font(style.font(11.5))
                .foregroundStyle(UD.text2)
                .lineLimit(style.bannerShowsIcon ? 1 : 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            AgentHistoryActionButton(title: actionTitle, icon: actionIcon, action: action)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(style.surface)
    }
}

/// 标题行里的标题块：标题（子代理的记录是它的任务）、「正在更新」、目录 · 分支 · 时间。
struct AgentTranscriptTitleBlock: View {
    let transcript: AgentTranscriptModel
    let metadata: AgentHistorySessionMetadata?

    /// 标题和「正在更新」「上下文」放得下一行就一行；放不下时标题独占第一行，两个标记挪到第二行开头、跟着目录与时间：
    /// 标记是定宽的，挤在一行里标题会被压得只剩一两个字（iPhone 竖屏、英文界面，2026-11-29 用户反馈）。
    var body: some View {
        ViewThatFits(in: .horizontal) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    title.fixedSize(horizontal: true, vertical: false)
                    badges
                }
                detail
            }
            VStack(alignment: .leading, spacing: 3) {
                title
                HStack(spacing: 6) {
                    badges
                    detail
                }
            }
        }
    }

    private var title: some View {
        Text(transcript.subagent.map(AgentHistoryText.subagentTitle) ?? AgentHistoryText.transcriptTitle(metadata))
            .font(.scaledSystem(size: AgentTranscriptStyle.platform.titleSize, weight: .semibold))
            .foregroundStyle(UD.text)
            .lineLimit(1)
    }

    @ViewBuilder private var badges: some View {
        if transcript.isUpdating { AgentUpdatingBadge() }
        if let reading = transcript.latestUsage {
            AgentTranscriptUsageBadge(usage: reading.usage, at: reading.at)
        }
    }

    private var detail: some View {
        AgentTranscriptDetailText(transcript: transcript, metadata: metadata)
            .font(AgentTranscriptStyle.platform.font(11))
            .foregroundStyle(UD.text3)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            // 理想宽度不算它：整行路径 · 分支 · 时间常常三百来点，算进去哪一种都放不下。放下之后自己截断。
            .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}

/// 标题旁的「正在更新」：这份对话最近还在变（会话开着）。
private struct AgentUpdatingBadge: View {
    var body: some View {
        let style = AgentTranscriptStyle.platform
        HStack(spacing: 4) {
            Circle().fill(UD.success).frame(width: 6, height: 6)
            Text(AgentHistoryText.updating)
                .font(style.font(10.5, weight: .medium))
                .foregroundStyle(UD.success)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background { Capsule().fill(UD.success.opacity(0.12)) }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// 标题旁的用量：最后一次回答时的上下文（知道窗口多大画一圈占了几成）。点开是明细：模型、上下文、最后一次输出，
/// 记录里有账号额度的（Codex）再列各个时间窗用了几成、几时重置。
private struct AgentTranscriptUsageBadge: View {
    let usage: AgentTurnUsage
    let at: Date?

    @State private var showsDetail = false

    var body: some View {
        let style = AgentTranscriptStyle.platform
        Button { showsDetail.toggle() } label: {
            let level = usage.contextFraction.map { AgentUsageLevel.of(percent: $0 * 100) } ?? .normal
            HStack(spacing: 4) {
                if let fraction = usage.contextFraction {
                    AgentUsageRing(fraction: fraction)
                } else {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                        .font(style.font(9.5))
                }
                Text(AgentHistoryText.usageBadge(usage))
                    .font(style.font(10.5, weight: .medium))
                    .monospacedDigit()
            }
            .foregroundStyle(level == .normal ? UD.text3 : level.color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background { Capsule().fill(UD.fillSoft) }
            .fixedSize()
            .contentShape(Capsule())
        }
        .agentHistoryPressStyle()
        .help(AgentHistoryText.usageTitle)
        .popover(isPresented: $showsDetail) {
            AgentUsageDetail(usage: usage, at: at)
                .presentationCompactAdaptation(.popover)
        }
        .accessibilityLabel(Text(AgentHistoryText.usageBadge(usage)))
    }
}

/// 用了几成的小圆环（标题旁的上下文、侧栏底部那一行）。底环中性，进度弧的颜色按程度（`AgentUsageLevel`）。
struct AgentUsageRing: View {
    let fraction: Double
    var level: AgentUsageLevel? = nil
    var size: CGFloat = 9
    var lineWidth: CGFloat = 1.5

    var body: some View {
        let level = level ?? AgentUsageLevel.of(percent: fraction * 100)
        ZStack {
            Circle().stroke(UD.fillSoft, lineWidth: lineWidth)
            Circle().trim(from: 0, to: min(1, max(0, fraction)))
                .stroke(level.color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(lineWidth / 2)
        .frame(width: size, height: size)
    }
}

private struct AgentUsageDetail: View {
    let usage: AgentTurnUsage
    let at: Date?

    var body: some View {
        let style = AgentTranscriptStyle.platform
        VStack(alignment: .leading, spacing: 8) {
            Text(AgentHistoryText.usageTitle)
                .font(style.font(12, weight: .semibold))
                .foregroundStyle(UD.text)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                if let model = usage.model {
                    row(AgentHistoryText.usageModel, model)
                }
                row(AgentHistoryText.usageContext, AgentHistoryText.usageContextValue(usage))
                row(AgentHistoryText.usageOutput, AgentHistoryText.tokenCount(usage.outputTokens))
            }
            if usage.contextWindow == nil {
                Text(AgentHistoryText.usageNoWindow)
                    .font(style.font(10.5))
                    .foregroundStyle(UD.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let limits = usage.rateLimits {
                Divider()
                Text(AgentHistoryText.usageRateLimits)
                    .font(style.font(11, weight: .semibold))
                    .foregroundStyle(UD.text2)
                ForEach(Array(limits.windows.enumerated()), id: \.offset) { _, window in
                    AgentRateLimitRow(window: window)
                }
                if let plan = limits.plan {
                    Text(AgentHistoryText.rateLimitPlan(plan))
                        .font(style.font(10.5))
                        .foregroundStyle(UD.text3)
                }
            }
            if let at {
                Text(AgentHistoryText.usageAsOf(at))
                    .font(style.font(10.5))
                    .foregroundStyle(UD.text4)
            }
        }
        .padding(12)
        .frame(width: 260, alignment: .leading)
    }

    private func row(_ label: String, _ value: String) -> some View {
        let style = AgentTranscriptStyle.platform
        return GridRow {
            Text(label)
                .font(style.font(11))
                .foregroundStyle(UD.text3)
            Text(verbatim: value)
                .font(style.font(11))
                .foregroundStyle(UD.text)
                .monospacedDigit()
                .textSelection(.enabled)
        }
    }
}

/// 额度的一个时间窗：名字、用了几成（一根条）、还有多久重置、几时重置。
struct AgentRateLimitRow: View {
    let window: AgentRateLimits.Window
    /// 这一行的读数比整份的「截至」旧不少时它自己的时间（`AgentAccountLimits.staleReadingTime`）；一样新不写。
    var readAt: Date? = nil

    var body: some View {
        let style = AgentTranscriptStyle.platform
        let level = AgentUsageLevel.of(window)
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(AgentHistoryText.rateLimitWindow(window))
                    .font(style.font(11))
                    .foregroundStyle(UD.text2)
                Spacer(minLength: 8)
                Text(AgentHistoryText.rateLimitUsed(window.usedPercent))
                    .font(style.font(11))
                    .foregroundStyle(level == .normal ? UD.text : level.color)
                    .monospacedDigit()
            }
            AgentRateLimitBar(usedPercent: window.usedPercent, level: level)
                .frame(height: 4)
            if window.didReset {
                Text(AgentHistoryText.rateLimitDidReset)
                    .font(style.font(10.5))
                    .foregroundStyle(UD.text3)
            } else if let resets = window.resetsAt {
                // 写的是还有多久：开着时每分钟跟着走。
                TimelineView(.everyMinute) { context in
                    Text(AgentHistoryText.rateLimitResets(resets, now: context.date))
                        .font(style.font(10.5))
                        .foregroundStyle(UD.text3)
                }
            }
            if let readAt {
                Text(AgentHistoryText.rateLimitReadAt(readAt))
                    .font(style.font(10.5))
                    .foregroundStyle(UD.text4)
            }
        }
    }
}

/// 标题行「拷贝」菜单里的几项（菜单本身两端各画：Mac 是图标按钮的 `Menu`，手机是 `MMenu`）。
struct AgentTranscriptCopyItems: View {
    let transcript: AgentTranscriptModel

    var body: some View {
        if transcript.subagent == nil {
            Button { AgentHistoryPasteboard.copy(transcript.file.sessionID) } label: {
                Label("拷贝会话 ID", systemImage: "number")
            }
        }
        Button { AgentHistoryPasteboard.copy(transcript.plainText) } label: {
            Label("拷贝已加载的对话", systemImage: "doc.on.doc")
        }
    }
}

/// 对话列表最顶上：出错重试、读取中、「加载更早的消息」。
struct AgentTranscriptLoadEarlier: View {
    let transcript: AgentTranscriptModel
    let loadEarlier: () -> Void

    var body: some View {
        if let error = transcript.errorMessage {
            HStack(spacing: 8) {
                AgentHistoryWarningNote(text: error)
                AgentHistoryActionButton(title: String(localized: "重试"), icon: .retry, action: loadEarlier)
            }
        } else if transcript.isLoading {
            AgentHistorySpinner()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        } else if !transcript.reachedStart {
            AgentHistoryActionButton(title: String(localized: "加载更早的消息"), icon: .up, action: loadEarlier)
                .frame(maxWidth: .infinity)
        }
    }
}

/// 从命中处打开的：后面还有，「加载更晚的消息」（滚到底也会读，见 `AgentTranscriptMetalMessages` 的 `userScrolled`）。
struct AgentTranscriptLoadLater: View {
    let transcript: AgentTranscriptModel

    var body: some View {
        if !transcript.reachedEnd {
            VStack(spacing: 8) {
                if let error = transcript.laterErrorMessage {
                    AgentHistoryWarningNote(text: error)
                }
                if transcript.isLoadingLater {
                    AgentHistorySpinner().padding(.vertical, 8)
                } else {
                    AgentHistoryActionButton(title: AgentHistoryText.loadLater, icon: .down) {
                        Task { await transcript.loadLater() }
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - 列表

/// 会话列表区：读取中、没有记录、读不出来，有会话时交给各端的列表（`list`）。
struct AgentHistoryListContent<List: View>: View {
    let history: AgentHistoryModel
    /// 有跑着的会话（列表里会有它们那几行，不能说「没有」）。
    let hasRuns: Bool
    @ViewBuilder let list: () -> List

    var body: some View {
        switch history.phase {
        case .loading:
            AgentHistoryProgressView(text: String(localized: "正在读取会话列表…"))
        case .empty:
            AgentHistoryStateView(icon: .empty, title: String(localized: "没有历史会话"),
                                  detail: AgentHistoryText.noHistoryDetail(tools: history.configuredTools))
        case .failed(let message):
            AgentHistoryStateView(icon: .warning, title: String(localized: "无法读取会话列表"), detail: message,
                                  actionTitle: String(localized: "重试")) { Task { await history.reload() } }
        case .ready:
            let isEmpty = history.visibleFiles.isEmpty && history.pinnedFiles.isEmpty && !hasRuns
            // 还在列目录，或者读过的那几份都不用列、后面还有没读的：接着等，别急着说「没有」。
            if isEmpty, history.isListing || history.hasMore {
                AgentHistoryProgressView(text: String(localized: "正在读取会话列表…"))
            } else if isEmpty {
                AgentHistoryStateView(icon: .empty, title: String(localized: "没有命令行会话"),
                                      detail: AgentHistoryText.emptyListDetail(hidden: history.hiddenCount))
            } else {
                list()
                    .agentHistoryBottomBar { AgentHistoryAccountLimits(history: history) }
            }
        }
    }
}

/// 侧栏最底下一行：账号额度 + 正在看的会话的上下文。Mac 只放一个额度（正在看的会话那种工具的，没有时放全局最紧的）+ 上下文（悬停看全部、点开看明细）；
/// iOS 列表底部每种工具放最紧的一个时间窗（`AgentAccountLimits.headline`，点开看这种工具的全部明细）。
/// 每一项是小圆环（颜色按程度蓝 / 黄 / 红）+ 名字 + 用了几成，字不上色；只有一种工具有额度时不放工具图标。
/// 放不下时额度与上下文分两行、再放不下才去掉名字。露着时按 `AgentUsageRefresh` 重读状态栏的数据。
private struct AgentHistoryAccountLimits: View {
    let history: AgentHistoryModel
    @Environment(\.agentHistoryHidesAccountLimits) private var hidden
    @State private var showsDetail = false

    var body: some View {
        let rows = hidden ? [] : history.accountLimits()
        // 标题旁那个标记滚不到、或者右边露着终端时也看得到上下文。
        let context = hidden ? nil : history.currentContextUsage
        let style = AgentHistoryListStyle.platform
        // 上面不画分割线：贴在列表底部的条（`agentHistoryBottomBar`），列表从它下面滚过时系统做滚动边缘效果，
        // 没东西在下面时它和列表是同一块底（同 Apple 的做法、也同「填充即边界」）。
        VStack(spacing: 0) {
            if !rows.isEmpty || context != nil {
                #if os(macOS)
                // Mac：只一行——额度里最紧的那一个（带名字）+ 上下文；悬停这一行看全部，点开看明细。
                macLine(rows, context: context)
                    .font(.scaledSystem(size: style.noteSize))
                    .padding(style.accountLimitsPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                #else
                // 一行放得下就一行；放不下额度一行、上下文一行（都带名字）；再放不下才去掉名字。
                ViewThatFits(in: .horizontal) {
                    items(rows, context: context, labeled: true)
                    stacked(rows, context: context, labeled: true)
                    items(rows, context: context, labeled: false)
                    stacked(rows, context: context, labeled: false)
                }
                .font(.scaledSystem(size: style.noteSize))
                .padding(style.accountLimitsPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                #endif
            }
        }
        // 被 iOS 侧边那一列接走时（`hidden`）由那一列重读，这里不再读一份。
        .agentUsageRefresh(history, active: !hidden)
    }

    #if os(macOS)
    private func macLine(_ rows: [AgentAccountLimits], context: AgentTurnUsage?) -> some View {
        // 正在看的会话那种工具的额度；它没有额度时放几种工具里用得最多的那个时间窗。
        let tightest = AgentAccountLimits.headline(of: rows, preferring: history.currentSessionTool)
        return Button { showsDetail.toggle() } label: {
            ViewThatFits(in: .horizontal) {
                macItems(tightest, showsTool: rows.count > 1, context: context, labeled: true)
                macItems(tightest, showsTool: rows.count > 1, context: context, labeled: false)
            }
            .contentShape(Rectangle())
        }
        .agentHistoryPressStyle()
        .help(AgentHistoryText.accountLimitsSummary(rows, context: context))
        .popover(isPresented: $showsDetail) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows, id: \.tool) { row in
                    AgentAccountLimitsDetail(row: row)
                }
            }
        }
        .disabled(rows.isEmpty)
    }

    private func macItems(_ tightest: (row: AgentAccountLimits, window: AgentRateLimits.Window)?, showsTool: Bool,
                          context: AgentTurnUsage?, labeled: Bool) -> some View {
        let style = AgentHistoryListStyle.platform
        return HStack(spacing: 12) {
            if let tightest {
                HStack(spacing: 5) {
                    if showsTool { AgentHistoryToolBadge(tool: tightest.row.tool, size: style.toolBadgeSize - 2) }
                    AgentUsageItem(fraction: tightest.window.usedPercent / 100, level: AgentUsageLevel.of(tightest.window),
                                   label: labeled ? AgentHistoryText.rateLimitShortName(tightest.window) : nil,
                                   value: "\(Int(tightest.window.usedPercent.rounded()))%")
                }
            }
            if let context {
                AgentUsageItem(fraction: context.contextFraction,
                               level: context.contextFraction.map { AgentUsageLevel.of(percent: $0 * 100) } ?? .normal,
                               label: labeled ? AgentHistoryText.usageContext : nil,
                               value: context.contextFraction.map { "\(Int(($0 * 100).rounded()))%" }
                                   ?? AgentHistoryText.tokenCount(context.contextTokens))
            }
        }
        .fixedSize()
    }
    #endif

    private func items(_ rows: [AgentAccountLimits], context: AgentTurnUsage?, labeled: Bool) -> some View {
        HStack(spacing: 12) {
            ForEach(rows, id: \.tool) { row in
                group(row, showsTool: rows.count > 1, labeled: labeled)
            }
            if let context { AgentContextUsageItem(usage: context, labeled: labeled) }
        }
        .fixedSize()
    }

    /// 额度一行、上下文一行。
    private func stacked(_ rows: [AgentAccountLimits], context: AgentTurnUsage?, labeled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !rows.isEmpty {
                HStack(spacing: 12) {
                    ForEach(rows, id: \.tool) { row in
                        group(row, showsTool: rows.count > 1, labeled: labeled)
                    }
                }
            }
            if let context { AgentContextUsageItem(usage: context, labeled: labeled) }
        }
        .fixedSize()
    }

    /// 一种工具最紧的那一项：几种工具都有额度时前面放工具图标分开它们。点开是这种工具的全部额度。
    private func group(_ row: AgentAccountLimits, showsTool: Bool, labeled: Bool) -> some View {
        AgentAccountLimitsGroup(row: row, showsTool: showsTool, labeled: labeled)
    }
}

private struct AgentAccountLimitsGroup: View {
    let row: AgentAccountLimits
    let showsTool: Bool
    let labeled: Bool

    @State private var showsDetail = false

    var body: some View {
        if let window = row.headline {
            let style = AgentHistoryListStyle.platform
            Button { showsDetail.toggle() } label: {
                HStack(spacing: 6) {
                    if showsTool {
                        AgentHistoryToolBadge(tool: row.tool, size: style.toolBadgeSize - 2)
                    }
                    AgentUsageItem(fraction: window.usedPercent / 100, level: AgentUsageLevel.of(window),
                                   label: labeled ? AgentHistoryText.rateLimitShortName(window) : nil,
                                   value: "\(Int(window.usedPercent.rounded()))%")
                        .help(AgentHistoryText.rateLimitHelp(window, tool: row.tool))
                }
                .contentShape(Rectangle())
            }
            .agentHistoryPressStyle()
            .popover(isPresented: $showsDetail) {
                AgentAccountLimitsDetail(row: row)
                    .presentationCompactAdaptation(.popover)
            }
        }
    }
}

/// 侧栏底部最后一项：正在看的会话的上下文。知道窗口多大画圆环写百分比，不知道只写用了多少。
private struct AgentContextUsageItem: View {
    let usage: AgentTurnUsage
    let labeled: Bool

    var body: some View {
        AgentUsageItem(fraction: usage.contextFraction,
                       level: usage.contextFraction.map { AgentUsageLevel.of(percent: $0 * 100) } ?? .normal,
                       label: labeled ? AgentHistoryText.usageContext : nil,
                       value: usage.contextFraction.map { "\(Int(($0 * 100).rounded()))%" }
                           ?? AgentHistoryText.tokenCount(usage.contextTokens))
            .help(AgentHistoryText.usageContext + " · " + AgentHistoryText.usageContextValue(usage))
    }
}

/// 一项：小圆环、名字、数字。圆环按程度上色，字不上色。
private struct AgentUsageItem: View {
    let fraction: Double?
    let level: AgentUsageLevel
    let label: String?
    let value: String

    var body: some View {
        let style = AgentHistoryListStyle.platform
        HStack(spacing: 5) {
            if let fraction {
                AgentUsageRing(fraction: fraction, level: level, size: style.noteSize + 2, lineWidth: 2)
            }
            if let label {
                Text(label)
                    .lineLimit(1)
                    .foregroundStyle(UD.text3)
            }
            Text(verbatim: value)
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(UD.text2)
        }
        .accessibilityElement(children: .combine)
    }
}

/// 一种工具的额度明细（侧栏底部、iOS 状态栏那一列点开的都是它）。
struct AgentAccountLimitsDetail: View {
    let row: AgentAccountLimits

    var body: some View {
        let style = AgentTranscriptStyle.platform
        VStack(alignment: .leading, spacing: 8) {
            Text(AgentHistoryText.accountLimitsTitle(row.tool))
                .font(style.font(12, weight: .semibold))
                .foregroundStyle(UD.text)
            ForEach(Array(row.windows.enumerated()), id: \.offset) { _, window in
                AgentRateLimitRow(window: window, readAt: row.staleReadingTime(of: window))
            }
            if let plan = row.limits.plan {
                Text(AgentHistoryText.rateLimitPlan(plan))
                    .font(style.font(10.5))
                    .foregroundStyle(UD.text3)
            }
            if let at = row.at {
                Text(AgentHistoryText.usageAsOf(at))
                    .font(style.font(10.5))
                    .foregroundStyle(UD.text4)
            }
        }
        .padding(12)
        .frame(width: 260, alignment: .leading)
    }
}

/// 额度用了几成的一根细条，颜色按程度（`AgentUsageLevel`）。
struct AgentRateLimitBar: View {
    let usedPercent: Double
    let level: AgentUsageLevel

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(UD.fillSoft)
                Capsule().fill(level.color)
                    .frame(width: proxy.size.width * min(1, max(0, usedPercent / 100)))
            }
        }
    }
}

/// 列表底部：滚到底露出来就再读一批；读完了说一句隐藏了几份；某种工具的记录读不出来（别的照常列着）。
struct AgentHistoryListFooter: View {
    let history: AgentHistoryModel
    /// 已经列出的份数：变了（且底部仍露着）就重新调一次 `loadMore`，格子高、读完一批它还露着时也会接着读
    ///（上一批没读够时 `loadMore` 自己不起作用，不会一露出来就一路读下去）。
    let listedCount: Int

    var body: some View {
        let style = AgentHistoryListStyle.platform
        if history.hasMore {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在读取…")
                    .font(.scaledSystem(size: style.noteSize))
                    .foregroundStyle(UD.text4)
            }
            .padding(style.footerPadding)
            // 用 `.task(id: listedCount)` 而非 `.id(listedCount).onAppear`：`.onAppear` 挂在 `.id` 外层时，
            // 冷启动前几行在视口里触发过一次（被节流）后，涨到满一页时不会再触发，高窗口或滚到底会一直卡在转圈。
            .task(id: listedCount) { history.loadMore() }
        } else if history.hiddenCount > 0 {
            Text(AgentHistoryText.hiddenNote(history.hiddenCount))
                .font(.scaledSystem(size: style.noteSize))
                .foregroundStyle(UD.text4)
                .padding(style.footerPadding)
        }
        ForEach(AgentHistoryTool.allCases.filter { history.toolFailures[$0] != nil }) { tool in
            AgentHistoryWarningNote(text: AgentHistoryText.toolFailure(tool, message: history.toolFailures[tool] ?? ""))
        }
    }
}

extension EnvironmentValues {
    /// 侧栏底部不列账号额度：平台把它放到了别处（iPhone Duo 横握时放进状态栏那一列，`WorkspaceSideAccountLimits`）。
    /// 列表照旧每分钟重读一次状态栏的数据。
    @Entry var agentHistoryHidesAccountLimits = false
}

extension AgentUsageLevel {
    /// 蓝（强调色）、黄、红。
    var color: Color {
        switch self {
        case .normal: return UD.accent
        case .warning: return UD.warning
        case .critical: return UD.danger
        }
    }
}

private extension View {
    /// 贴在会话列表底部的条（账号额度、上下文），不画常驻的分割线。Mac 上铺一层不透明的底（同列表的卡片色）、列表在它
    /// 上面截止：Mac 的柔和边缘效果几乎是透明的，后面会话的标题会从这一行后面透出来（实机反馈）。iOS 26 起用
    /// `safeAreaBar`，列表滚到它下面时系统做柔和的滚动边缘效果；iOS 26 以前退回 `safeAreaInset`（同样不画线）。
    @ViewBuilder
    func agentHistoryBottomBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        #if os(macOS)
        safeAreaInset(edge: .bottom, spacing: 0) { bar().background(UD.card) }
        #else
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .bottom, spacing: 0, content: bar)
                .scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            safeAreaInset(edge: .bottom, spacing: 0, content: bar)
        }
        #endif
    }
}

/// 隔多久重读一次额度与上下文：缺着上下文（读失败、会话刚开还没有回应）时 5 秒，否则 10 秒（跑着的会话每轮都在变；
/// 每次读的是状态栏那个小文件和会话记录末尾一页，`~/.claude.json` 隔一分钟才重读，见 `ClaudeHistorySource`）。原来只在列表底部那一行露着时
/// 每 60 秒读一次，Duo 侧边那一列不读、读失败也不补，实机「获取不到、卡住，换个会话才出来」。
nonisolated enum AgentUsageRefresh {
    static let retryDelay: Duration = .seconds(5)
    static let refreshDelay: Duration = .seconds(10)

    static func delay(contextMissing: Bool) -> Duration {
        contextMissing ? retryDelay : refreshDelay
    }
}

extension View {
    /// 露着额度 / 上下文的视图挂上它：露着时按 `AgentUsageRefresh.delay` 重读。`active` 为 false 时不读（同一份数据另有视图在读）。
    func agentUsageRefresh(_ history: AgentHistoryModel, active: Bool = true) -> some View {
        task(id: AgentUsageRefreshID(history: ObjectIdentifier(history), active: active)) {
            guard active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: AgentUsageRefresh.delay(contextMissing: history.contextUsageMissing))
                guard !Task.isCancelled else { return }
                await history.refreshUsage()
            }
        }
    }
}

private struct AgentUsageRefreshID: Equatable {
    let history: ObjectIdentifier
    let active: Bool
}
