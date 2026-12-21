import SwiftUI
import UDesignKit

/// 历史会话里两端共用的几块：对话页顶上的横条、加载控件、标题块、拷贝菜单项；列表的读取 / 空 / 失败状态与列表底部。
/// 两端的标题行、列表本身仍各写（布局不同：手机上放不下要折两行、留 44pt 点按）。
///
/// 两端各有一份同名的小件（控件出处不同）：`AgentHistoryActionButton`、`AgentHistoryProgressView`、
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
    /// 怎么摆由 `AgentTranscriptTitleLayout` 定，每一块只有一份（原来用 `ViewThatFits` 写两种排法，「上下文」点开的
    /// 「用量」弹框在两种排法里各存一份开关，排法一换可能留下一份过期的「开着」）。
    var body: some View {
        AgentTranscriptTitleLayout {
            title
            HStack(spacing: AgentTranscriptTitleLayout.badgeSpacing) { badges }
            detail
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
                // 换了一份记录就是新的标记：「用量」弹框不带到下一个会话。
                .id(transcript.file.path)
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

/// 标题块的两种摆法（子视图依次是标题、标记、目录 · 分支 · 时间）：
/// - 标题按自己的宽度加上标记放得下一行：标题、标记同一行，下面一行是目录与时间；
/// - 放不下：标题独占一行（放不下的截断），下面一行开头是标记，后面跟目录与时间。
/// 两行之内都按竖直方向居中对齐（同 `HStack` 的默认）。目录与时间的理想宽度是 0，不参与「放不放得下」。
struct AgentTranscriptTitleLayout: Layout {
    static let badgeSpacing: CGFloat = 6
    /// 一行里标题与标记之间。
    static let titleBadgeSpacing: CGFloat = 8
    /// 第二行里标记与目录之间。
    static let badgeDetailSpacing: CGFloat = 6
    static let oneLineRowSpacing: CGFloat = 2
    static let twoLineRowSpacing: CGFloat = 3

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(width: bounds.width, subviews: subviews)
        for (index, frame) in arrangement.frames.enumerated() where index < subviews.count {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                                  proposal: ProposedViewSize(frame.size))
        }
    }

    /// 标题和标记按理想宽度放进一行要多宽（没有标记时就是标题）。
    static func oneLineWidth(title: CGFloat, badges: CGFloat) -> CGFloat {
        badges > 0 ? title + titleBadgeSpacing + badges : title
    }

    private func arrange(width proposed: CGFloat?, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        guard subviews.count == 3 else { return (.zero, []) }
        let (title, badges, detail) = (subviews[0], subviews[1], subviews[2])
        let titleIdeal = title.sizeThatFits(.unspecified)
        let badgesSize = badges.sizeThatFits(.unspecified)
        let oneLine = Self.oneLineWidth(title: titleIdeal.width, badges: badgesSize.width)
        let width = proposed ?? oneLine
        if oneLine <= width {
            let rowHeight = max(titleIdeal.height, badgesSize.height)
            let detailSize = detail.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let top = rowHeight + Self.oneLineRowSpacing
            return (CGSize(width: width, height: top + detailSize.height), [
                CGRect(x: 0, y: (rowHeight - titleIdeal.height) / 2, width: titleIdeal.width, height: titleIdeal.height),
                CGRect(x: titleIdeal.width + Self.titleBadgeSpacing, y: (rowHeight - badgesSize.height) / 2,
                       width: badgesSize.width, height: badgesSize.height),
                CGRect(x: 0, y: top, width: detailSize.width, height: detailSize.height),
            ])
        }
        let titleSize = title.sizeThatFits(ProposedViewSize(width: width, height: nil))
        let lead = badgesSize.width > 0 ? badgesSize.width + Self.badgeDetailSpacing : 0
        let detailSize = detail.sizeThatFits(ProposedViewSize(width: max(0, width - lead), height: nil))
        let rowHeight = max(badgesSize.height, detailSize.height)
        let top = titleSize.height + Self.twoLineRowSpacing
        return (CGSize(width: width, height: top + rowHeight), [
            CGRect(x: 0, y: 0, width: min(titleSize.width, width), height: titleSize.height),
            CGRect(x: 0, y: top + (rowHeight - badgesSize.height) / 2, width: badgesSize.width, height: badgesSize.height),
            CGRect(x: lead, y: top + (rowHeight - detailSize.height) / 2, width: detailSize.width, height: detailSize.height),
        ])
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
        // 标记不在了（换会话时记录重读、用量还没读到）弹框跟着收掉，再出来时不自己弹。
        .onDisappear { showsDetail = false }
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

/// 侧栏最底下一条：账号额度 + 正在看的会话的上下文。两端都按需只放一个额度：正在看的会话那种工具的，它没有额度时放
/// 几种里用得最多的那个时间窗（`AgentAccountLimits.headline(of:preferring:)`；不用把每种工具都摆出来，2026-12-21 用户定），
/// 点开看全部工具、全部时间窗的明细（Mac 悬停这一行也看得到全部）。
/// 每一项是小圆环（颜色按程度蓝 / 黄 / 红）+ 名字 + 用了几成，字不上色；只有一种工具有额度时不放工具图标。
/// 这一条贴在哪、自己的底是什么样两端各管（`agentHistoryBottomBar` / `agentHistoryBottomBarCard`）。
/// 露着时按 `AgentUsageRefresh` 重读状态栏的数据。平台把额度放到了别处时（`agentHistoryHidesAccountLimits`）不列、也不读。
private struct AgentHistoryAccountLimits: View {
    let history: AgentHistoryModel
    @Environment(\.agentHistoryHidesAccountLimits) private var hidden
    /// 明细开着。整条只有这一份：iOS 的几种排法（`ViewThatFits`）里各有一份按钮，开关要是各存各的，换会话时排法一换，
    /// 可能留下一份过期的「开着」又弹出来。
    @State private var showsDetail = false

    var body: some View {
        let rows = hidden ? [] : history.accountLimits()
        // 标题旁那个标记滚不到、或者右边露着终端时也看得到上下文。
        let context = hidden ? nil : history.currentContextUsage
        let style = AgentHistoryListStyle.platform
        // 外面这一层一直在（什么都没有时也在）：重读的任务挂在它上面，没读到数据时也照样去读。
        VStack(spacing: 0) {
            if !rows.isEmpty || context != nil {
                #if os(macOS)
                // Mac：只一行——额度里最紧的那一个（带名字）+ 上下文；悬停这一行看全部，点开看明细。
                macLine(rows, context: context)
                    .font(.scaledSystem(size: style.noteSize))
                    .agentHistoryBottomBarCard()
                #else
                // 一行放得下就一行；放不下先去掉额度的名字（点开看得到），再放不下额度一行、上下文一行。
                // 上下文一直带名字：只写个数（「13.6万」）看不出是什么。
                let headline = AgentAccountLimits.headline(of: rows, preferring: history.currentSessionTool)
                ViewThatFits(in: .horizontal) {
                    line(headline, showsTool: rows.count > 1, context: context, labeled: true)
                    line(headline, showsTool: rows.count > 1, context: context, labeled: false)
                    stacked(headline, showsTool: rows.count > 1, context: context, labeled: true)
                    stacked(headline, showsTool: rows.count > 1, context: context, labeled: false)
                }
                .font(.scaledSystem(size: style.noteSize))
                .popover(isPresented: $showsDetail) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows, id: \.tool) { row in
                            AgentAccountLimitsDetail(row: row)
                        }
                    }
                    .presentationCompactAdaptation(.popover)
                }
                // 这一条不在了（挪去了侧边那一列、没有数据了）明细跟着收掉，再出来时不自己弹。
                .onDisappear { showsDetail = false }
                .agentHistoryBottomBarCard()
                #endif
            }
        }
        // 被别处接走时（`hidden`）由那里重读，这里不再读一份。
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
    #else
    private typealias Headline = (row: AgentAccountLimits, window: AgentRateLimits.Window)

    /// 一行：额度靠左，上下文靠右（它说的是正在看的那个会话，不是账号）。
    private func line(_ headline: Headline?, showsTool: Bool, context: AgentTurnUsage?, labeled: Bool) -> some View {
        HStack(spacing: Self.groupSpacing) {
            if let headline { group(headline.row, showsTool: showsTool, labeled: labeled) }
            if let context {
                if headline != nil { Spacer(minLength: 0) }
                contextItem(context)
            }
        }
    }

    /// 额度一行、上下文一行。
    private func stacked(_ headline: Headline?, showsTool: Bool, context: AgentTurnUsage?, labeled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let headline { group(headline.row, showsTool: showsTool, labeled: labeled) }
            if let context { contextItem(context) }
        }
    }

    /// 这种工具最紧的那一项：有几种工具时前面放工具图标，看得出是哪一种的。点开是全部工具的明细。
    /// 按自己的宽度摆（`fixedSize`）：放不下由外面的 `ViewThatFits` 换一种排法，不截成「31…」。
    private func group(_ row: AgentAccountLimits, showsTool: Bool, labeled: Bool) -> some View {
        AgentAccountLimitsGroup(row: row, showsTool: showsTool, labeled: labeled, height: Self.lineHeight) {
            showsDetail = true
        }
        .fixedSize()
    }

    private func contextItem(_ usage: AgentTurnUsage) -> some View {
        AgentContextUsageItem(usage: usage, labeled: true)
            .frame(minHeight: Self.lineHeight)
            .fixedSize()
    }

    /// 一行的高度：额度那几项点开看明细，整行高都能点。
    private static let lineHeight: CGFloat = 32
    private static let groupSpacing: CGFloat = 14
    #endif
}

/// 一种工具最紧的那一项。点开明细的开关不在这里（见 `AgentHistoryAccountLimits.showsDetail`）。
private struct AgentAccountLimitsGroup: View {
    let row: AgentAccountLimits
    let showsTool: Bool
    let labeled: Bool
    /// 能点的高度（整行高）。
    var height: CGFloat? = nil
    let onOpen: () -> Void

    var body: some View {
        if let window = row.headline {
            let style = AgentHistoryListStyle.platform
            Button(action: onOpen) {
                HStack(spacing: 6) {
                    if showsTool {
                        AgentHistoryToolBadge(tool: row.tool, size: style.toolBadgeSize - 2)
                    }
                    AgentUsageItem(fraction: window.usedPercent / 100, level: AgentUsageLevel.of(window),
                                   label: labeled ? AgentHistoryText.rateLimitShortName(window) : nil,
                                   value: "\(Int(window.usedPercent.rounded()))%")
                        .help(AgentHistoryText.rateLimitHelp(window, tool: row.tool))
                }
                .frame(minHeight: height)
                .contentShape(Rectangle())
            }
            .agentHistoryPressStyle()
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

extension EnvironmentValues {
    /// 侧栏底部不列账号额度：平台把它放到了别处（iPhone Duo 横握时放进状态栏那一列，`CodeSideAccountLimits`）。
    @Entry var agentHistoryHidesAccountLimits = false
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
