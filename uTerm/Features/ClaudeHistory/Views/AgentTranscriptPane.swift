import AppKit
import SwiftUI
import UDesignKit

/// 选中会话的只读对话：主对话与点进去的一层层子代理记录都挂着，只露出最里面那层（返回上一层时滚动位置、展开的块都还在）。
/// 还挂在 SwiftUI 里的地方（测试、画廊）用它，内容是 `AgentTranscriptStackPage`。
struct AgentHistoryTranscriptStack: View {
    let history: AgentHistoryModel
    let onResume: (AgentHistorySessionFile) -> Void
    var isRunning: (AgentHistorySessionFile) -> Bool = { _ in false }

    var body: some View {
        AppKitHost { AgentTranscriptStackPage(history: history, showsDivider: true, isRunning: isRunning, onResume: onResume) }.id(ObjectIdentifier(history))
    }

    /// 新的一份最多等这么久。
    static var holdLimit: Duration { .milliseconds(150) }

    /// 要不要接着画上一份：换了主对话、新的第一页还没回来也没出错、还没等过头。
    static func holds(presented: AgentTranscriptModel?, current: AgentTranscriptModel, waitedOut: ObjectIdentifier?) -> Bool {
        guard let presented, presented !== current else { return false }
        return awaitsFirstPage(current, waitedOut: waitedOut)
    }

    /// 这一份还值得等：第一页没回来、没出错、还没等过头。Code 标签页从终端 / 控制台切到记录时也按它等（`CodeTabDetailHold`）。
    static func awaitsFirstPage(_ transcript: AgentTranscriptModel, waitedOut: ObjectIdentifier?) -> Bool {
        !transcript.hasFirstPage && transcript.errorMessage == nil && waitedOut != ObjectIdentifier(transcript)
    }
}

final class AgentTranscriptStackPage: SettingsSectionView {
    private let history: AgentHistoryModel
    private let make: (AgentTranscriptModel) -> NSView
    /// 上一次画出来的那几层。换了一份对话、新的第一页还没读回来时接着画它，不先换成「读取中」那一行再换成内容
    ///（本机读第一页只要二三十毫秒，中间那一下看着就是闪）。
    private var presented: [AgentTranscriptModel] = []
    private var panes: [ObjectIdentifier: NSView] = [:]
    /// 等过头了的那一份：读得慢（SSH 主机、断线）就照常露出「读取中」，不一直停在旧的上面。
    private var waitedOut: ObjectIdentifier?
    private var waiting: ObjectIdentifier?
    private var isHolding = false

    init(history: AgentHistoryModel, showsDivider: Bool, isRunning: @escaping (AgentHistorySessionFile) -> Bool, onResume: @escaping (AgentHistorySessionFile) -> Void) {
        self.history = history
        make = { AgentTranscriptPane(transcript: $0, history: history, showsDivider: showsDivider, isRunning: isRunning, onResume: onResume) }
        super.init()
        observe { [weak self] in self?.show() }
    }

    /// 旧的那份只是垫着：不接点按（「继续这个会话」会开错会话）。
    override func hitTest(_ point: NSPoint) -> NSView? { isHolding ? nil : super.hitTest(point) }

    private func show() {
        guard let current = history.transcript else {
            // 没有选中的了：垫着的那份不留，之后再选一份时不拿它出来垫。
            presented = []
            isHolding = false
            return place([])
        }
        isHolding = AgentHistoryTranscriptStack.holds(presented: presented.first, current: current, waitedOut: waitedOut)
        if isHolding {
            wait(for: current)
        } else {
            presented = [current] + history.subagentStack
        }
        place(presented)
    }

    private func wait(for transcript: AgentTranscriptModel) {
        let id = ObjectIdentifier(transcript)
        guard waiting != id else { return }
        waiting = id
        Task { [weak self, weak transcript] in
            try? await Task.sleep(for: AgentHistoryTranscriptStack.holdLimit)
            guard let self, let transcript, history.transcript === transcript, !transcript.hasFirstPage else { return }
            waitedOut = id
            show()
        }
    }

    /// 换了一份对话（含「跳到最新」把从命中处打开的换成从末尾打开的）就是新的一块：滚动位置、展开的块重来。
    private func place(_ levels: [AgentTranscriptModel]) {
        let ids = Set(levels.map(ObjectIdentifier.init))
        for (id, pane) in panes where !ids.contains(id) {
            pane.removeFromSuperview()
            panes[id] = nil
        }
        for level in levels {
            let id = ObjectIdentifier(level)
            if panes[id] == nil {
                let pane = make(level)
                panes[id] = pane
                fill(with: pane)
            }
            panes[id]?.isHidden = level !== levels.last
        }
    }
}

/// 一份记录：标题行、横条、整份画成一个 Metal 文档的对话（读取中、出错、没有可显示的消息是文档最上最下那一行）。
final class AgentTranscriptPane: SettingsSectionView {
    private let transcript: AgentTranscriptModel
    private let history: AgentHistoryModel

    init(transcript: AgentTranscriptModel, history: AgentHistoryModel, showsDivider: Bool, isRunning: @escaping (AgentHistorySessionFile) -> Bool = { _ in false },
         onResume: @escaping (AgentHistorySessionFile) -> Void) {
        self.transcript = transcript
        self.history = history
        super.init()
        let document = NSHostingView(rootView: AgentTranscriptMetalMessages(transcript: transcript, onOpenSubagent: { [history] in history.openSubagent($0) }))
        document.sizingOptions = []
        document.setContentHuggingPriority(.init(1), for: .vertical)
        let rows: [NSView?] = [header(isRunning: isRunning, onResume: onResume), showsDivider ? FillView.hairline() : nil, banners(), document]
        fill(with: UDDialogStack.group(rows.compactMap { $0 }, spacing: 0))
    }

    // MARK: - 标题行

    private func header(isRunning: @escaping (AgentHistorySessionFile) -> Bool, onResume: @escaping (AgentHistorySessionFile) -> Void) -> NSView {
        let file = transcript.file, isSubagent = transcript.subagent != nil
        var views: [NSView] = []
        if isSubagent {
            let back = AgentHistoryListPage.iconButton("chevron.backward", AgentHistoryText.backToParent)
            back.onPress = { [history] in history.closeSubagent() }
            views.append(back)
        }
        let title = AgentTranscriptTitleView(transcript: transcript, metadata: { [history] in history.metadata[file.path] })
        views.append(title)
        let copy = AgentHistoryListPage.iconButton("doc.on.doc", String(localized: "拷贝"))
        let menu = UDDropdownMenu(width: 200, alignment: .trailing) { [transcript] in
            (isSubagent ? [] : [UDMenuItem(label: String(localized: "拷贝会话 ID"), systemImage: "number") { AgentHistoryPasteboard.copy(file.sessionID) }])
                + [UDMenuItem(label: String(localized: "拷贝已加载的对话"), systemImage: "doc.on.doc") { AgentHistoryPasteboard.copy(transcript.plainText) }]
        }
        copy.onPress = { [weak copy] in copy.map(menu.toggle(from:)) }
        views.append(copy)
        // 子代理的记录只读：不能单独继续。
        if !isSubagent {
            let resume = UDButtonView("", height: 28) { onResume(file) }
            observe { [history] in
                let isRunning = isRunning(file), canResume = history.resumeCommand(for: file) != nil
                resume.title = isRunning ? AgentHistoryText.backToTerminal : String(localized: "继续这个会话")
                resume.systemImage = isRunning ? "terminal" : "play.fill"
                resume.isEnabled = isRunning || canResume
                resume.toolTip = isRunning ? String(localized: "这个会话正在这个标签页里运行，回到它的终端", comment: "Code 标签页：看记录时回到正在跑的那个终端")
                    : AgentHistoryText.resumeHelp(file.tool, canResume: canResume)
            }
            views.append(resume)
        }
        let bar = NSView()
        bar.fill(with: UDDialogStack.row(views, spacing: 10), insets: NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 14))
        return bar.pinned(height: 52)
    }

    // MARK: - 横条

    /// 从命中处打开的（后面还没读到末尾）、「接着往下聊」串起来的另一段。
    private func banners() -> NSView {
        let hit = SlotView(), continued = SlotView()
        observe(distinct: { [transcript] in transcript.opensAtHit && !transcript.reachedEnd }, apply: { [history] isShown in
            hit.show(isShown ? Self.banner("text.magnifyingglass", AgentHistoryText.openedAtHit, AgentHistoryText.jumpToLatest, "arrow.down.to.line") { history.jumpToLatest() } : nil)
        })
        if transcript.subagent == nil {
            observe({ [history, transcript] in history.continuationLink(of: transcript.file) }, apply: { [history] link in
                continued.show(link.map { link in
                    Self.banner("arrow.triangle.branch", AgentHistoryText.continuationNotice(link), AgentHistoryText.continuationAction(link), link.isPrevious ? "arrow.up" : "arrow.down") { history.select(link.file) }
                })
            })
        }
        return UDDialogStack.group([hit, continued], spacing: 0)
    }

    private static func banner(_ symbol: String, _ text: String, _ action: String, _ actionSymbol: String, _ onPress: @escaping () -> Void) -> NSView {
        let bar = NSView()
        bar.fill(with: UDDialogStack.row([UDSymbolView(symbol, size: 12, color: UDNSColor.text3), UDLabel(text, style: .note, color: UDNSColor.text2, lines: 1, yieldsWidth: true),
                                          UDButtonView(action, style: .secondary, systemImage: actionSymbol, height: 26, onPress: onPress)], spacing: 8), insets: NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 14))
        return UDDialogStack.group([bar, FillView.hairline()], spacing: 0)
    }
}

/// 标题行里的标题块：标题（子代理的记录是它的任务）、「正在更新」、用量，下面一行目录 · 分支 · 时间。
///
/// 标题和两个标记放得下一行就一行；放不下时标题独占第一行，标记挪到第二行开头：标记是定宽的，挤在一行里标题会被压得
/// 只剩一两个字。
final class AgentTranscriptTitleView: SettingsSectionView {
    private let title = UDLabel(style: .emphasis, lines: 1), detail = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle)
    private let badges: NSStackView
    private var holdsClock = false

    init(transcript: AgentTranscriptModel, metadata: @escaping () -> AgentHistorySessionMetadata?) {
        let updating = AgentTranscriptBadge(), usage = AgentTranscriptBadge()
        badges = UDDialogStack.row([updating, usage], spacing: 6)
        super.init()
        for view in [title, detail, badges] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        title.markAsHeading()
        detail.isSelectable = true
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        _ = pinned(height: 36)
        updating.show(AgentHistoryText.updating, color: UDNSColor.success, fill: UDNSColor.success.withAlphaComponent(0.12), dot: true)
        let panel = UDDropdownPanel(width: AgentUsageDetails.width) { _ in transcript.latestUsage.map { AgentUsageDetails.session($0.usage, at: $0.at) } ?? NSView() }
        usage.toolTip = AgentHistoryText.usageTitle
        usage.onPress = { [weak usage] in usage.map(panel.toggle(from:)) }
        observe { [weak self] in
            guard let self else { return }
            _ = AgentSessionTimeClock.shared.tick
            let metadata = metadata()
            title.text = transcript.subagent.map(AgentHistoryText.subagentTitle) ?? AgentHistoryText.transcriptTitle(metadata)
            detail.text = AgentHistoryText.transcriptDetail(transcript, metadata: metadata)
            updating.isHidden = !transcript.isUpdating
            usage.isHidden = transcript.latestUsage == nil
            if let reading = transcript.latestUsage?.usage {
                let level = reading.contextFraction.map { AgentUsageLevel.of(percent: $0 * 100) } ?? .normal
                usage.show(AgentHistoryText.usageBadge(reading), color: level == .normal ? UDNSColor.text3 : level.nsColor, fill: NSColor(UD.fillSoft), fraction: reading.contextFraction, level: level)
            } else {
                panel.close()
            }
            needsLayout = true
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard holdsClock != (window != nil) else { return }
        holdsClock.toggle()
        if holdsClock { AgentSessionTimeClock.shared.acquire() } else { AgentSessionTimeClock.shared.release() }
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        // 文字框左右各有 2 的内边距，`intrinsicContentSize` 对中英混排有时少算：差一点就会截成省略号。
        let width = bounds.width, name = NSSize(width: ceil(max(title.intrinsicContentSize.width, title.attributedStringValue.size().width + 4)) + 2, height: 18)
        let badge = badges.arrangedSubviews.contains { !$0.isHidden } ? badges.fittingSize : .zero
        let inline = name.width + (badge.width > 0 ? badge.width + 8 : 0) <= width
        let lead = !inline && badge.width > 0 ? badge.width + 6 : 0
        func place(_ view: NSView, _ x: CGFloat, _ midY: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            view.frame = NSRect(x: userInterfaceLayoutDirection == .rightToLeft ? bounds.width - x - width : x, y: midY - height / 2, width: max(0, width), height: height)
        }
        place(title, 0, 9, min(width, name.width), 18)
        place(badges, inline ? name.width + 8 : 0, inline ? 9 : 27.5, badge.width, badge.height)
        place(detail, lead, 27.5, width - lead, 15)
    }
}

/// 标题旁的小标记：「正在更新」、用量（知道窗口多大画一圈占了几成，点开是明细）。
private final class AgentTranscriptBadge: HoverRow {
    private let icon = SlotView(), label = UDLabel(style: UDTextStyle(size: 11, line: 15, weight: .medium), lines: 1)
    private let ring = AgentUsageRingView(side: 9, lineWidth: 1.5)
    private var fill = NSColor.clear

    init() {
        super.init("")
        radius = 9
        label.setAccessibilityElement(false)
        _ = pinned(height: 18)
        fill(with: UDDialogStack.row([icon, label], spacing: 4), insets: NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6))
        setContentHuggingPriority(.required, for: .horizontal)
    }

    func show(_ text: String, color: NSColor, fill: NSColor, dot: Bool = false, fraction: Double? = nil, level: AgentUsageLevel = .normal) {
        label.text = text
        label.color = color
        self.fill = fill
        if let fraction { ring.show(fraction, level) }
        icon.show(dot ? UDStatusDotView(color: color, diameter: 6) : fraction == nil ? UDSymbolView("gauge.with.dots.needle.33percent", size: 10, color: color) : ring)
        setAccessibilityLabel(text)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        if onPress != nil { super.draw(dirtyRect) }
    }
}
