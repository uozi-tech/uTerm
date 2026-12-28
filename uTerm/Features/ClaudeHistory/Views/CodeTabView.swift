import AppKit
import SwiftUI
import UDesignKit

/// Code 标签页的尺寸。
enum CodeTabLayout {
    /// 列表的宽度范围；窗口窄时上限再收，给右边留出 `minimumDetailWidth`。
    static let sidebarRange = 220.0...420.0
    /// 右边至少留这么宽：终端排得下一行像样的命令，对话也不至于一行几个字。
    static let minimumDetailWidth = 380.0
    /// 窄过这个宽度侧栏就不和右边并排：收成一条窄轨，点开时占满整个标签页（右边先让开，选了会话再回来）。
    static let compactWidth = sidebarRange.lowerBound + minimumDetailWidth
    /// 收起时左边那条窄轨的宽度。
    static let railWidth: CGFloat = 36
}

/// 一个 Code 标签页的内容：左边会话侧栏（置顶、分组、筛选、搜索；跑着的会话就在它那一行上，标着此刻的状态），右边看选中那份记录，
/// 或者那个会话在这个标签页里跑着的终端。SSH 的终端区（`TerminalArea`）和本机终端窗口都用它，各自给终端面板怎么画。
///
/// 这个外壳给测试用，窗口直接用 `CodeTabPage`。
struct CodeTabView: View {
    let code: CodeTabModel
    let makeConnection: () -> AgentHistoryConnection
    let actions: CodeTabActions
    @Environment(\.preferencesStore) private var store

    var body: some View { AppKitHost { CodeTabPage(code: code, makeConnection: makeConnection, actions: actions, store: store) }.id(ObjectIdentifier(code)) }
}

/// 宿主给的几样。
struct CodeTabActions {
    /// 右边那个终端的面板。`isEnded`：程序已经退出、留着最后的画面（只画终端本身，不要连接状态那几页）。
    let terminal: (any CodeTabTerminal, _ isEnded: Bool) -> NSView
    /// 「移到新标签页」；nil = 不出这个按钮。
    var moveToTab: ((UUID) -> Void)?
    /// 「结束会话」：宿主先问前台程序（`TerminalCloseGuard.requestEndSession`），再结束。nil = 不出这个按钮。
    var end: ((UUID) -> Void)?
    /// 侧栏顶上的「控制台」一组（只有本机的 Code 标签页给）。
    var consoles: CodeTabConsoles?
    /// 控制台里点的 Markdown、图片（附件、消息里的路径）开在哪（`ConsoleFileOpening`）。
    var openFile: ConsoleFileOpener?
}

/// 连接状态，连上之后是 `CodeTabBrowser`。
final class CodeTabPage: SettingsSectionView {
    private let code: CodeTabModel
    private let makeConnection: () -> AgentHistoryConnection
    private weak var browser: CodeTabBrowser?
    private var hasOpened = false

    /// - Parameters:
    ///   - makeConnection: 第一次显示时建文件通道。
    ///   - onSessionShown: 右边显示的会话换了（刚打开时也调一次）：旁边开着的文件跟着换，不跨会话。
    init(code: CodeTabModel, makeConnection: @escaping () -> AgentHistoryConnection, actions: CodeTabActions, store: UserDefaults, onSessionShown: @escaping () -> Void = {}) {
        self.code = code
        self.makeConnection = makeConnection
        super.init()
        let slot = PageSlot()
        fill(with: FillView(UDNSColor.card))
        fill(with: slot)
        observe({ code.connection?.phase }, apply: { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .ready(let history):
                guard browser?.history !== history else { return }
                let browser = CodeTabBrowser(code: code, history: history, actions: actions, store: store)
                self.browser = browser
                slot.show(browser)
            case .failed(let message):
                slot.show(StatusMessage.view(symbol: "exclamationmark.triangle", title: String(localized: "无法读取历史会话"), detail: message,
                                             buttons: [UDButtonView(String(localized: "重试")) { Task { await code.connection?.open() } }]))
            case .connecting, nil: slot.show(RemoteMacProgress(String(localized: "正在连接…")))
            }
        })
        observe(distinct: { code.displayedSessionID }, apply: { _ in onSessionShown() })
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !hasOpened else { return }
        hasOpened = true
        Task { [code, makeConnection] in await code.open(makeConnection) }
    }
}

/// 列表 + 右边。宽的时候并排（侧栏可拖宽、可收起），窄的时候侧栏收成一条窄轨，点开时占满、右边让开。
///
/// 窄的时候侧栏不盖在右边上面，也不并排挤窄右边：终端会跟着重排。占满再回来，终端的尺寸不变。
private final class CodeTabBrowser: SettingsSectionView {
    @MainActor @Observable
    final class State {
        var width: CGFloat = 0
        var isCompact: Bool { width > 0 && width < CodeTabLayout.compactWidth }
        var isPresent = false
        /// 等过头了的那份记录（见 `CodeTabDetailHold`）。
        var waitedOut: ObjectIdentifier?
    }

    let history: AgentHistoryModel
    private let code: CodeTabModel
    private let actions: CodeTabActions
    private let store: UserDefaults
    private let state = State()
    private let detail = NSView()
    private var sidebarWidth: NSLayoutConstraint!
    /// 右边上一次画的是什么；nil = 还没画过（刚打开时不垫任何东西）。
    private var presented: CodeTabModel.Detail?
    private weak var editor: SheetPage?

    init(code: CodeTabModel, history: AgentHistoryModel, actions: CodeTabActions, store: UserDefaults) {
        self.code = code
        self.history = history
        self.actions = actions
        self.store = store
        super.init()
        let sidebar = sessionList()
        let range = CodeTabLayout.sidebarRange
        let divider = ColumnDivider(range: range.lowerBound...range.upperBound, sign: 1, width: { [weak self] in self?.clampedWidth ?? 0 }, resize: { code.sidebarWidth = $0 })
        let rail = CodeTabRail(code: code) { [state] in
            if state.isCompact { code.sidebarOverlayShown = true } else { code.sidebarHidden = false }
        }
        let railLine = FillView.hairline(vertical: true)
        detail.setContentHuggingPriority(.init(1), for: .horizontal)
        detail.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        fill(with: NSStackView.columns([rail, railLine, sidebar, divider, detail]))
        sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: clampedWidth)

        observe { [weak self, state] in
            guard let self else { return }
            let isCompact = state.isCompact, isOverlay = isCompact && code.sidebarOverlayShown, isInline = !isCompact && !code.sidebarHidden
            sidebar.isHidden = !isOverlay && !isInline
            rail.isHidden = isOverlay || isInline
            railLine.isHidden = rail.isHidden
            divider.isHidden = !isInline
            detail.isHidden = isOverlay
            sidebarWidth.isActive = isInline
            sidebarWidth.constant = clampedWidth
        }
        observe(distinct: { [state] in state.isCompact }, apply: { if !$0 { code.sidebarOverlayShown = false } })
        connect()
        addSubview(WindowPresenceView { [state] in state.isPresent = $0 })
    }

    private var clampedWidth: CGFloat {
        let range = CodeTabLayout.sidebarRange
        let upper = max(range.lowerBound, min(range.upperBound, Double(state.width) - CodeTabLayout.minimumDetailWidth))
        return min(max(code.sidebarWidth, range.lowerBound), state.width == 0 ? range.upperBound : upper)
    }

    override func layout() {
        super.layout()
        if state.width != bounds.width { state.width = bounds.width }
    }

    // MARK: - 接线

    private func connect() {
        let code = code, history = history, consoles = actions.consoles
        observe({ [weak self] in self?.shownDetail }, apply: { [weak self] in if let self, let next = $0 { show(next) } })
        // 实时跟随只在看得见记录时查：右边是终端、侧栏占满了、标签页切走了、App 进了后台都停。
        observe(distinct: { [state] in code.detail == .transcript && !(state.isCompact && code.sidebarOverlayShown) && state.isPresent }, apply: { history.setTranscriptVisible($0) })
        var selected = history.selectedFile?.path
        observe(distinct: { history.selectedFile?.path }, apply: { path in
            guard path != selected else { return }
            selected = path
            // 用户点了列表里的一行：不再看那个没对上记录的新会话；盖着的侧栏收回去。
            code.historySelectionChanged()
            code.sidebarOverlayShown = false
        })
        observe(distinct: { history.transcript.map(ObjectIdentifier.init) }, apply: { [state] id in
            guard let id, let transcript = history.transcript else { return }
            Task { [weak transcript] in
                try? await Task.sleep(for: AgentHistoryTranscriptStack.holdLimit)
                if let transcript, !transcript.hasFirstPage { state.waitedOut = id }
            }
        })
        code.allowsConsoles = consoles != nil
        observe(distinct: { code.consoleEditor }, apply: { [weak self] in self?.editConsole($0) })
        // 控制台自己的会话不在历史列表里重复出现（控制台在侧栏顶上单独一组）。
        observe(distinct: { consoles?.sessionIDs ?? [] }, apply: { history.hiddenSessionIDs = $0 })
        // 跑着的会话已对上记录但因活跃时间较早落出当前分页窗口时，按真实时间保底留在列表里（不掉进 `leading` 强行提到第一）。
        observe(distinct: { Set(code.runs.compactMap(\.path)) }, apply: { history.activeRunPaths = $0 })
        // 看着控制台、跑着的会话的终端时，侧栏底部的「上下文」是那个会话的（记录不一定开着；同 iOS）。
        observe(distinct: { () -> String? in
            switch code.detail {
            case .console(let id): consoles?.runtime.hub(for: id)?.sessionIDs.last.flatMap(history.path(forSessionID:))
            case .terminal(let id): code.runs.first { $0.id == id }?.path
            case .empty, .transcript: nil
            }
        }, apply: { history.contextSessionPath = $0 })
        // 记录还没写出来（新会话还没发过话）时底部的额度靠它放对工具。控制台跑的是 Claude Code。
        observe(distinct: { () -> AgentHistoryTool? in
            switch code.detail {
            case .console: .claude
            case .terminal(let id): code.runs.first { $0.id == id }?.tool
            case .empty, .transcript: nil
            }
        }, apply: { history.contextSessionTool = $0 })
    }

    private func editConsole(_ profile: ConsoleProfile?) {
        guard let profile, let consoles = actions.consoles else { return editor?.dismiss() ?? () }
        let sheet = ConsoleProfileSheet(profile: profile, isNew: consoles.store.profile(profile.id) == nil) { [code] saved in
            consoles.store.upsert(saved)
            code.selectConsole(saved.id)
        }
        sheet.onDismiss = { [code] in code.consoleEditor = nil }
        editor = sheet
        sheet.present(on: window)
    }

    private func sessionList() -> NSView {
        let code = code, end = actions.end, move = actions.moveToTab, consoles = actions.consoles
        let running = AgentHistoryRunning(rows: {
            let selected = code.displayedRun?.id, showsRecord = code.detail == .transcript
            return code.runs.map { run in
                AgentHistoryRunRow(id: run.id, title: code.title(of: run), tool: run.tool, directory: run.directory, isSelected: run.id == selected, path: run.path,
                                   status: AgentHistoryRunStatus { run.status }, showsRecord: showsRecord && run.id == selected, canShowRecord: code.canShowRecord(run))
            }
        }, onSelect: { id in
            code.selectRun(id)
            code.sidebarOverlayShown = false
        }, actions: end.map { end in
            AgentHistoryRunActions(end: end, showRecord: { id in
                code.showRecord(of: id)
                code.sidebarOverlayShown = false
            }, showTerminal: { id in
                code.selectRun(id)
                code.sidebarOverlayShown = false
            }, moveToTab: move)
        })
        return AgentHistoryListPage(
            history: history, store: store,
            // 「＋」不直接开：右边换成起始页，在那里选目录和工具。
            newSession: AgentHistoryNewSession(presenting: { code.showNewSessionPage() }), reveal: { code.reveal }, running: running,
            // 侧栏、终端、对话记录顶上那一行下面都不画横线（同 iOS 的 Code 标签页）。
            showsDivider: false,
            onCollapse: { [state] in if state.isCompact { code.sidebarOverlayShown = false } else { code.sidebarHidden = true } },
            onResume: { code.resume($0) },
            // 有控制台才出这一组；新建在「＋」起始页与「≡」菜单里（不在这一组上再放一个「＋」）。
            topSection: consoles.map { ConsoleSidebarGroup(consoles: $0, code: code) }, onNewConsole: consoles == nil ? nil : { code.newConsole() })
    }

    // MARK: - 右边

    /// 右边此刻画什么：从终端、控制台、起始页点到一份记录，它的第一页还没读回来时接着画原来那一页。
    private var shownDetail: CodeTabModel.Detail {
        CodeTabDetailHold.shown(target: code.detail, presented: presented, transcript: history.transcript, waitedOut: state.waitedOut, canStillDraw: canStillDraw)
    }

    /// 原来那一页还画得出来（终端、控制台还在）。
    private func canStillDraw(_ detail: CodeTabModel.Detail) -> Bool {
        switch detail {
        case .empty: true
        case .transcript: false
        case .terminal(let id): code.runs.contains { $0.id == id }
        case .console(let id): console(id) != nil
        }
    }

    private func console(_ id: UUID) -> (profile: ConsoleProfile, hub: ConsoleChatHub, consoles: CodeTabConsoles)? {
        guard let consoles = actions.consoles, let profile = consoles.store.profile(id), let hub = consoles.runtime.hub(for: id) else { return nil }
        return (profile, hub, consoles)
    }

    private func show(_ next: CodeTabModel.Detail) {
        // 控制台、终端可能比选中晚一步才在：没画成的下次再试。
        guard next != presented || detail.subviews.isEmpty else { return }
        presented = next
        detail.subviews.forEach { $0.removeFromSuperview() }
        let code = code
        let content: NSView? = switch next {
        // 什么都没选（刚打开、点了「＋」、跑着的会话结束了）：起始页。
        case .empty: CodeTabNewSessionPage(code: code, history: history, store: store)
        // 看着一个仍在跑的会话的记录：不另加一条，记录标题行上「继续这个会话」换成「返回终端」。
        case .transcript: AgentTranscriptStackPage(history: history, showsDivider: false, isRunning: { code.run(for: $0.path) != nil }, onResume: { code.resume($0) })
        case .console(let id):
            if let (profile, hub, consoles) = console(id) {
                ConsoleDetailPage(profile: profile, hub: hub, store: consoles.store, runtime: consoles.runtime, openFile: actions.openFile, onRemoved: { code.consoleRemoved(id) })
            } else {
                CodeTabNewSessionPage(code: code, history: history, store: store)
            }
        case .terminal(let id): code.runs.first { $0.id == id }.map(terminal)
        }
        if let content { detail.fill(with: content) }
    }

    /// 每个会话一个面板：换会话就是换一个终端，不复用同一个视图。
    private func terminal(_ run: CodeTabModel.Run) -> NSView { CodeTabTerminalPane(run: run, code: code, actions: actions) }
}

/// 跑着的会话：顶上一条标题，程序退出后多一条「会话已结束」，下面是终端。
private final class CodeTabTerminalPane: SettingsSectionView {
    init(run: CodeTabModel.Run, code: CodeTabModel, actions: CodeTabActions) {
        super.init()
        let ended = SlotView(), content = PageSlot()
        fill(with: UDDialogStack.group([header(run, code, actions), ended, content], spacing: 0))
        observe(distinct: { run.isEnded }, apply: { isEnded in
            ended.show(isEnded ? CodeTabEndedBanner(code: code, runID: run.id) : nil)
            content.show(actions.terminal(run.terminal, isEnded))
        })
    }

    /// 工具标记、标题，右端一个「⋯」菜单（移到新标签页、结束会话）。右边显示着终端本身就说明在跑，不再写「运行中」。
    /// 与侧栏顶部那一行等高，中间的竖线上下贯通。看记录在侧栏那一行的右键菜单里，看记录时回终端的按钮在记录的标题行上。
    private func header(_ run: CodeTabModel.Run, _ code: CodeTabModel, _ actions: CodeTabActions) -> NSView {
        let badge = NSImageView(image: AgentHistoryToolMark.image(run.tool, size: 15) ?? NSImage()).pinned(width: 15, height: 15)
        badge.toolTip = run.tool.displayName
        let title = UDLabel(style: .emphasis, lines: 1, yieldsWidth: true)
        observe { title.text = code.title(of: run) }
        var views: [NSView] = [badge, title]
        if actions.moveToTab != nil || actions.end != nil {
            let more = AgentHistoryListPage.iconButton("ellipsis", String(localized: "更多"))
            let menu = UDDropdownMenu(width: 168, alignment: .trailing) {
                let move = actions.moveToTab.map { move in UDMenuItem(label: AgentHistoryText.moveToTerminalWindow) { move(run.id) } }
                let end = actions.end.map { end in UDMenuItem(label: AgentHistoryText.endSession, danger: true) { end(run.id) } }
                return [move, move != nil && end != nil ? .divider() : nil, end].compactMap { $0 }
            }
            more.onPress = { [weak more] in more.map(menu.toggle(from:)) }
            views.append(more)
        }
        let bar = NSView()
        bar.fill(with: UDDialogStack.row(views, spacing: 8), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 8))
        return bar.pinned(height: AgentHistorySessionListMetrics.headerHeight)
    }
}

/// Code 标签页右边要换成一份记录、它的第一页还没读回来时，接着画原来那一页（终端、控制台、起始页），不先换成
/// 只有标题和「读取中」的一页再换成内容。记录之间互相切换由 `AgentTranscriptStackPage` 自己垫着。
enum CodeTabDetailHold {
    /// - Parameters:
    ///   - presented: 上一次画的；nil = 还没画过。
    ///   - canStillDraw: 原来那一页还画得出来（它的终端、控制台没被拿掉）。
    static func shown(target: CodeTabModel.Detail, presented: CodeTabModel.Detail?, transcript: AgentTranscriptModel?,
                      waitedOut: ObjectIdentifier?, canStillDraw: (CodeTabModel.Detail) -> Bool) -> CodeTabModel.Detail {
        guard target == .transcript, let presented, presented != .transcript, let transcript,
              AgentHistoryTranscriptStack.awaitsFirstPage(transcript, waitedOut: waitedOut),
              canStillDraw(presented) else { return target }
        return presented
    }
}

/// 程序已经退出、没有对话记录可看的会话：右边终端顶上一条「会话已结束」，带「重新开始」「关闭」。下面是终端最后的画面。
/// 不自己跳走：用户看完了再决定。
final class CodeTabEndedBanner: SettingsSectionView {
    init(code: CodeTabModel, runID: UUID) {
        super.init()
        let texts = UDDialogStack.group([UDLabel(AgentHistoryText.sessionEndedBanner, style: .emphasis, lines: 1, yieldsWidth: true),
                                         UDLabel(AgentHistoryText.sessionEndedDetail, style: .label, color: UDNSColor.text3, yieldsWidth: true)], spacing: 1)
        // 镜像另一台 Mac 的会话，那台 Mac 太旧、不能在它的 Code 标签页里重新开始：不给这个按钮。
        let restart = UDButtonView(AgentHistoryText.restartSession, systemImage: "arrow.clockwise", height: 28) { code.restart(runID) }
        observe { restart.isHidden = !code.canRestart(runID) }
        let bar = NSView()
        bar.fill(with: UDDialogStack.row([UDSymbolView("checkmark.circle", size: 13, color: UDNSColor.text3), texts, restart,
                                          UDButtonView(AgentHistoryText.closeEndedSession, style: .secondary, height: 28) { code.dismissEnded(runID) }], spacing: 10),
                 insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12))
        fill(with: UDDialogStack.group([FillView.hairline(), bar, FillView.hairline()], spacing: 0))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(AgentHistoryText.sessionEndedBanner)
    }
}

/// 侧栏收起时左边那条窄轨：展开按钮；有会话在跑时下面一个绿点带个数，一眼看得到。
private final class CodeTabRail: SettingsSectionView {
    init(code: CodeTabModel, expand: @escaping () -> Void) {
        super.init()
        let help = String(localized: "展开侧栏", comment: "Code 标签页：展开左边的会话列表")
        let button = AgentHistoryListPage.iconButton("sidebar.left", help)
        button.onPress = expand
        let count = UDLabel(style: UDTextStyle(size: 11, line: 15, weight: .semibold), color: UDNSColor.success, lines: 1)
        let running = HoverRow("", onPress: expand)
        count.setAccessibilityElement(false)
        let column = NSStackView(views: [UDStatusDotView(color: UDNSColor.success, diameter: 7), count])
        column.orientation = .vertical
        column.spacing = 3
        column.translatesAutoresizingMaskIntoConstraints = false
        running.addSubview(column)
        _ = running.pinned(width: 26, height: 38)
        NSLayoutConstraint.activate([column.centerXAnchor.constraint(equalTo: running.centerXAnchor), column.centerYAnchor.constraint(equalTo: running.centerYAnchor)])
        observe {
            let number = code.runningCount
            count.text = "\(number)"
            running.isHidden = number == 0
            running.toolTip = String(localized: "\(number) 个会话正在运行", comment: "Code 标签页收起的侧栏上：在跑的会话个数")
            running.setAccessibilityLabel(running.toolTip)
        }
        _ = pinned(width: CodeTabLayout.railWidth)
        for (view, top) in [(button, (AgentHistorySessionListMetrics.headerHeight - 26) / 2), (running, AgentHistorySessionListMetrics.headerHeight + 6)] as [(NSView, CGFloat)] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([view.centerXAnchor.constraint(equalTo: centerXAnchor), view.topAnchor.constraint(equalTo: topAnchor, constant: top)])
        }
    }
}
