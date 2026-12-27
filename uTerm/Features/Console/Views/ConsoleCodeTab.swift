import AppKit
import SwiftUI
import UDesignKit

/// 本机 Code 标签页里的控制台：侧栏顶上「控制台」一组（`ConsoleCodeSidebarSection`），选中后右边是它的聊天
///（`ConsoleDetailView`）。只有本机的 Code 标签页带它（SSH 主机、镜像别的 Mac 的没有：控制台跑在这台 Mac 的 holder 里）。
struct CodeTabConsoles {
    let store: ConsoleProfileStore
    let runtime: ConsoleRuntime

    static var live: CodeTabConsoles { catalog ?? CodeTabConsoles(store: .shared, runtime: .shared) }

    /// 界面画廊换成假的（`UICatalog+Console`）：测试宿主和正式版共用一份偏好，不能读到用户真的控制台。App 里永远是 nil。
    static var catalog: CodeTabConsoles?

    /// 控制台自己用过的 Claude Code 会话：历史列表里藏掉，不和侧栏顶上的控制台重复（`AgentHistoryModel.hiddenSessionIDs`）。
    var sessionIDs: Set<String> {
        Set(store.profiles.flatMap { runtime.hub(for: $0.id)?.sessionIDs ?? [] })
    }
}

/// 侧栏顶上「控制台」那一组（有控制台才出）：组名，下面一个控制台一行（状态点、名字、状态）。点一行右边换成它的聊天，
/// 右键编辑 / 删除。新建在「＋」起始页与「≡」菜单里（`CodeTabModel.newConsole`）。
final class ConsoleSidebarGroup: SettingsSectionView {
    init(consoles: CodeTabConsoles, code: CodeTabModel) {
        super.init()
        let title = UDLabel(String(localized: "控制台"), style: UDTextStyle(size: 12, line: 16, weight: .semibold), color: UDNSColor.text2, lines: 1)
        title.markAsHeading()
        let head = NSView().pinned(height: 24), rows = NSView(), line = NSView()
        head.fill(with: UDDialogStack.row([title]), insets: NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10))
        line.fill(with: FillView.hairline(), insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
        let column = UDDialogStack.group([head, rows, line], spacing: 1)
        column.setCustomSpacing(6, after: rows)
        fill(with: column, insets: NSEdgeInsets(top: 6, left: 6, bottom: 0, right: 6))
        observe(distinct: { consoles.store.profiles.map(\.id) }, apply: { [weak self] ids in
            self?.isHidden = ids.isEmpty
            rows.subviews.forEach { $0.removeFromSuperview() }
            rows.fill(with: UDDialogStack.group(ids.map { Row($0, consoles, code) { self?.confirmDelete($0, consoles, code) } }, spacing: 1))
        })
    }

    private func confirmDelete(_ profile: ConsoleProfile, _ consoles: CodeTabConsoles, _ code: CodeTabModel) {
        confirm(String(localized: "删除控制台「\(profile.name)」？"), String(localized: "会结束里面的 Claude，并删掉这个控制台的聊天记录。项目目录里的文件不受影响。"), action: String(localized: "删除"), destructive: true) {
            consoles.runtime.remove(profile.id)
            code.consoleRemoved(profile.id)
        }
    }

    private final class Row: HoverRow {
        private var observation: UDObservation?
        private let menuItems: () -> [NSMenuItem]

        init(_ id: UUID, _ consoles: CodeTabConsoles, _ code: CodeTabModel, onDelete: @escaping (ConsoleProfile) -> Void) {
            menuItems = {
                guard let profile = consoles.store.profile(id) else { return [] }
                return [.run(String(localized: "编辑控制台…")) { code.consoleEditor = profile }, .separator(), .run(String(localized: "删除控制台…")) { onDelete(profile) }]
            }
            super.init("") { code.selectConsole(id) }
            radius = AgentHistoryRowView.radius
            // 同历史列表的行：选中是中性的灰，不用跟着强调色的。
            selectedFill = { NSColor(UD.fillSoft) }
            let dot = UDStatusDotView(color: .clear, diameter: 7)
            let name = UDLabel(style: .body, lines: 1, yieldsWidth: true), status = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
            for view in [name, status] { view.setAccessibilityElement(false) }
            fill(with: UDDialogStack.row([dot, UDDialogStack.group([name, status], spacing: 1)], spacing: 8), insets: NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10))
            observation = UDObservation { [weak self] in
                guard let self, let profile = consoles.store.profile(id) else { return }
                let state = consoles.runtime.state(for: id), isConnected = consoles.runtime.hub(for: id)?.isBridgeConnected == true
                name.text = profile.name
                status.text = ConsoleStatePresentation.title(state, connected: isConnected)
                dot.color = NSColor(ConsoleStatePresentation.color(state, connected: isConnected))
                setAccessibilityLabel(profile.name)
                setAccessibilityValue(status.text)
                isSelected = code.detail == .console(id)
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = NSMenu()
            menu.items = menuItems()
            return menu
        }
    }
}

/// 控制台状态在界面上的说法。
enum ConsoleStatePresentation {
    static func title(_ state: ConsoleRuntime.State, connected: Bool) -> String {
        ConsoleCopy.state(ConsoleRemote.stateName(state), connected: connected)
    }

    static func color(_ state: ConsoleRuntime.State, connected: Bool) -> Color {
        ConsoleCopy.stateTone(ConsoleRemote.stateName(state), connected: connected).color
    }

    /// 顶栏右边的操作。
    enum HeaderActions: Equatable {
        /// 一个带字的「启动」/「重新启动」按钮（没在跑、Claude 退出了、启动失败）。
        case start(restart: Bool)
        /// 只放图标的「重新启动」「停止」。`busy` = 正在启动：重新启动的位置转圈、停止灰掉。启动中也用这一排，
        /// 重新启动时（运行中 → 启动中 → 运行中）顶栏不会换掉按钮再换回来、一闪而过。
        case running(busy: Bool)
    }

    static func headerActions(_ state: ConsoleRuntime.State) -> HeaderActions {
        switch state {
        case .stopped: .start(restart: false)
        case .ended, .failed: .start(restart: true)
        case .starting: .running(busy: true)
        case .running: .running(busy: false)
        }
    }
}

extension ConsoleCopy.Tone {
    var color: Color {
        switch self {
        case .accent: UD.accentInk
        case .success: UD.success
        case .warning: UD.warning
        case .danger: UD.danger
        case .neutral: UD.text2
        case .secondary: UD.text3
        case .muted: UD.text4
        }
    }
}

/// 一个控制台：顶栏（状态与操作）、聊天、可选的终端。还挂在 SwiftUI 里的地方（测试、画廊）用它。
struct ConsoleDetailView: View {
    let profile: ConsoleProfile
    let hub: ConsoleChatHub
    let store: ConsoleProfileStore
    let runtime: ConsoleRuntime
    let onRemoved: () -> Void
    @Environment(\.consoleOpenFile) private var openFile

    var body: some View {
        AppKitHost { ConsoleDetailPage(profile: profile, hub: hub, store: store, runtime: runtime, openFile: openFile, onRemoved: onRemoved) }.id(profile.id)
    }
}

/// - Parameter onRemoved: 删掉之后（Code 标签页回到起始页）。
final class ConsoleDetailPage: SettingsSectionView, NSSplitViewDelegate {
    @MainActor @Observable
    fileprivate final class State {
        var showsTerminal = false
        var width: CGFloat = 0
    }

    private static let chatMinWidth: CGFloat = 300, terminalMinWidth: CGFloat = 300

    private let id: UUID
    private let hub: ConsoleChatHub
    private let store: ConsoleProfileStore
    private let runtime: ConsoleRuntime
    private let onRemoved: () -> Void
    private let state = State()
    private let split = ChatSplit(minWidths: (ConsoleDetailPage.chatMinWidth, ConsoleDetailPage.terminalMinWidth))
    private let initial: ConsoleProfile

    private var profile: ConsoleProfile { store.profiles.first { $0.id == id } ?? initial }
    private var status: ConsoleRuntime.State { runtime.state(for: id) }

    init(profile: ConsoleProfile, hub: ConsoleChatHub, store: ConsoleProfileStore, runtime: ConsoleRuntime, openFile: ConsoleFileOpener?,
         onRemoved: @escaping () -> Void) {
        initial = profile
        id = profile.id
        self.hub = hub
        self.store = store
        self.runtime = runtime
        self.onRemoved = onRemoved
        super.init()
        let chat = ConsoleChatPage(hub: hub, isRunning: { [runtime, id] in [.running, .starting].contains(runtime.state(for: id)) }, directory: profile.directory, openFile: openFile,
                                   onShowTerminal: { [state] in state.showsTerminal = true }, onRestart: { [runtime, id] in Task { await runtime.restart(id) } })
        let terminal = terminalPane()
        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        split.setContentHuggingPriority(.init(1), for: .vertical)
        for pane in [chat, terminal] { split.addArrangedSubview(pane) }
        fill(with: UDDialogStack.group([header(), FillView.hairline(), split], spacing: 0))

        // 摆不下聊天 + 终端（Code 标签页右边可能很窄）：只显示一个，终端打开时是终端，顶栏的按钮切回聊天。
        observe { [state, split] in
            let fits = state.width >= Self.chatMinWidth + 1 + Self.terminalMinWidth
            terminal.isHidden = !state.showsTerminal
            chat.isHidden = state.showsTerminal && !fits
            split.needsLayout = true
        }
        observe(distinct: { [weak self] in self?.status }, apply: { [state, hub] now in
            // 刚启动、Claude 还没连上聊天时把终端打开：第一次加载开发中的 channel 要在终端里确认。
            if now == .starting || (now == .running && !hub.isBridgeConnected) { state.showsTerminal = true }
        })
        // 正看着它：它的新消息不发系统通知（`ConsoleNotifier`）。
        addSubview(WindowPresenceView { [id] in ConsoleNotifier.shared.setVisible(id, $0) })
    }

    override func layout() {
        super.layout()
        if state.width != bounds.width { state.width = bounds.width }
    }

    /// 两栏刚并排时对半分：`NSSplitView` 按原来的宽度比例分，一栏藏着的时候宽是 0，露出来还是 0。
    private final class ChatSplit: NSSplitView {
        private let minWidths: (CGFloat, CGFloat)

        init(minWidths: (CGFloat, CGFloat)) {
            self.minWidths = minWidths
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            let panes = arrangedSubviews
            guard panes.count == 2, panes.allSatisfy({ !$0.isHidden }), bounds.width >= minWidths.0 + minWidths.1 + dividerThickness,
                  panes[0].frame.width < minWidths.0 || panes[1].frame.width < minWidths.1 else { return }
            // 有一栏宽是 0 时 `setPosition` 会把两栏都压成 0，直接摆。
            let half = (bounds.width / 2).rounded(), rest = half + dividerThickness
            panes[0].frame = NSRect(x: 0, y: 0, width: half, height: bounds.height)
            panes[1].frame = NSRect(x: rest, y: 0, width: bounds.width - rest, height: bounds.height)
            adjustSubviews()
        }
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat { Self.chatMinWidth }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat { splitView.bounds.width - Self.terminalMinWidth }

    // MARK: - 顶栏

    private func header() -> NSView {
        let dot = UDStatusDotView(color: .clear, diameter: 8)
        let name = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .semibold), lines: 1, yieldsWidth: true)
        let detail = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        let problem = FormParts.problem()
        observe { [weak self, hub] in
            guard let self else { return }
            let status = status, profile = profile, isConnected = hub.isBridgeConnected
            dot.color = NSColor(ConsoleStatePresentation.color(status, connected: isConnected))
            name.text = profile.name
            detail.text = "\(ConsoleStatePresentation.title(status, connected: isConnected)) · \(RemoteLocalWorkspaces.displayPath(profile.directory, home: LocalShellWorkspaces.home))"
            let failure: String? = if case .failed(let message) = status { message } else { nil }
            FormParts.show(failure, in: problem)
        }
        let actions = SlotView()
        actions.setHuggingPriority(.required, for: .horizontal)
        observe(distinct: { [weak self] in self.map { ConsoleStatePresentation.headerActions($0.status) } }, apply: { [runtime, id] state in
            switch state {
            case .start(let restart):
                actions.show(UDButtonView(restart ? String(localized: "重新启动") : String(localized: "启动"), systemImage: "play.fill", height: 26) { Task { await runtime.start(id) } })
            case .running(let isBusy):
                // 跑着时这两个是次要操作，只放图标，名字在悬停提示里。启动中同一排：重新启动的位置转圈，停止先灰掉（起到一半停不干净）。
                let restart = UDRefreshButtonView(isRefreshing: isBusy, side: 26, accessibilityName: isBusy ? String(localized: "正在启动…") : String(localized: "重新启动")) { Task { await runtime.restart(id) } }
                restart.toolTip = isBusy ? String(localized: "正在启动…") : String(localized: "重新启动")
                let stop = Self.iconButton("stop.fill", String(localized: "停止")) { runtime.stop(id) }
                stop.isEnabled = !isBusy
                actions.show(UDDialogStack.row([restart, stop], spacing: 4))
            case nil: actions.show(nil)
            }
        })
        let terminal = Self.iconButton("terminal", String(localized: "显示终端")) { [state] in state.showsTerminal.toggle() }
        observe { [state] in
            terminal.systemImage = state.showsTerminal ? "terminal.fill" : "terminal"
            terminal.toolTip = state.showsTerminal ? String(localized: "隐藏终端") : String(localized: "显示终端")
        }
        let menu = UDDropdownMenu(width: 176, alignment: .trailing) { [weak self] in [
            UDMenuItem(label: String(localized: "编辑控制台…")) { self?.edit() },
            UDMenuItem(label: String(localized: "清空聊天记录")) { self?.hub.clearHistory() },
            .divider(),
            UDMenuItem(label: String(localized: "删除控制台…"), danger: true) { self?.confirmDelete() },
        ] }
        let more = Self.iconButton("ellipsis", String(localized: "更多")) {}
        more.onPress = { [weak more] in more.map(menu.toggle(from:)) }
        let bar = NSView()
        bar.fill(with: UDDialogStack.row([dot, UDDialogStack.group([name, detail, problem], spacing: 1), actions, terminal, more], spacing: 8), insets: NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 8))
        bar.heightAnchor.constraint(greaterThanOrEqualToConstant: AgentHistorySessionListMetrics.headerHeight).isActive = true
        return bar
    }

    private static func iconButton(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> UDIconButtonView {
        let button = UDIconButtonView(systemImage: symbol, side: 26, accessibilityName: help, onPress: action)
        button.toolTip = help
        return button
    }

    private func edit() {
        ConsoleProfileSheet(profile: profile, isNew: false) { [store] in store.upsert($0) }.present(on: window)
    }

    private func confirmDelete() {
        confirm(String(localized: "删除控制台「\(profile.name)」？"), String(localized: "会结束里面的 Claude，并删掉这个控制台的聊天记录。项目目录里的文件不受影响。"), action: String(localized: "删除"),
                destructive: true) { [runtime, id, onRemoved] in
            runtime.remove(id)
            onRemoved()
        }
    }

    // MARK: - 终端

    private func terminalPane() -> NSView {
        let pane = NSView()
        pane.fill(with: FillView(NSColor(UD.termBg)))
        let content = NSView()
        pane.fill(with: content)
        observe(distinct: { [runtime, id] in runtime.instance(for: id).map { ObjectIdentifier($0) } }, apply: { [runtime, id] _ in
            content.subviews.forEach { $0.removeFromSuperview() }
            guard let instance = runtime.instance(for: id) else {
                return content.fill(with: EmptyStateView(symbol: "terminal", title: String(localized: "控制台未运行")))
            }
            content.fill(with: TerminalSurfacePage(session: instance.pane.session))
        })
        return pane
    }
}

/// 新建 / 编辑控制台。同 App 里别的编辑面板（端口转发、主机）：标题一行，下面字段一个一个往下排（名字在上、输入框在下），
/// 底部一行操作。只有工作目录是必填的；错误只在填了不合规矩的东西时出现，空着就是「创建」按钮灰着。
struct ConsoleProfileEditor: View {
    let profile: ConsoleProfile
    let isNew: Bool
    let onSave: (ConsoleProfile) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AppKitFittingHost { ConsoleProfileForm(profile: profile, isNew: isNew, onSave: onSave) { dismiss() } }
            .frame(width: 480)
            .background(UD.panel)
    }
}

/// 同一份表单，挂在窗口上的单子。
final class ConsoleProfileSheet: SheetPage {
    init(profile: ConsoleProfile, isNew: Bool, onSave: @escaping (ConsoleProfile) -> Void) {
        super.init(width: 480)
        setContent([ConsoleProfileForm(profile: profile, isNew: isNew, onSave: onSave) { [weak self] in self?.dismiss() }], padding: 0)
    }
}

private final class ConsoleProfileForm: SettingsSectionView {
    private var profile: ConsoleProfile
    private let directory: UDTextFieldView
    private let name: UDTextFieldView
    private let startPrompt: UDTextFieldView
    private let model: UDTextFieldView
    private let directoryHint = ConsoleProfileForm.hint(String(localized: "Claude Code 在这里运行，项目的 CLAUDE.md 与技能从这里读。"))
    private let promptHint = ConsoleProfileForm.hint(String(localized: "启动后作为第一句话交给 Claude，通常是一个技能。可以空着。"))
    private let problem = FormParts.problem()
    private let save: UDButtonView

    init(profile: ConsoleProfile, isNew: Bool, onSave: @escaping (ConsoleProfile) -> Void, close: @escaping () -> Void) {
        self.profile = profile
        directory = UDTextFieldView(placeholder: "/Users/…", text: profile.directory, monospaced: true)
        name = UDTextFieldView(text: profile.name)
        startPrompt = UDTextFieldView(placeholder: "/triage", text: profile.startPrompt, monospaced: true)
        model = UDTextFieldView(placeholder: String(localized: "默认", comment: "新建控制台：模型留空时用 Claude Code 自己的缺省"), text: profile.model ?? "")
        save = UDButtonView(isNew ? String(localized: "创建") : String(localized: "保存"))
        super.init()
        directory.trailingButton = UDButtonView(String(localized: "选择…"), style: .secondary, height: 34) { [weak self] in self?.chooseDirectory() }
        for field in [directory, name, startPrompt, model] { field.onChange = { [weak self] _ in self?.refresh() } }

        let cancel = UDButtonView(String(localized: "取消"), style: .secondary, onPress: close)
        cancel.keyEquivalent = "\u{1b}"
        save.keyEquivalent = "\r"
        save.onPress = { [weak self] in
            guard let self else { return }
            onSave(candidate)
            close()
        }
        let note = UDLabel(String(localized: "第一次启动时，终端里要确认加载开发中的 channel"), style: .label, color: UDNSColor.text3, lines: 2, yieldsWidth: true)
        let fields = UDDialogStack.group([
            FormParts.field(String(localized: "工作目录"), UDDialogStack.group([directory, directoryHint], spacing: 6)), FormParts.field(String(localized: "名称"), name),
            FormParts.field(String(localized: "开场白"), UDDialogStack.group([startPrompt, promptHint], spacing: 6)), FormParts.field(String(localized: "模型（可选）"), model), problem,
        ], spacing: 18)
        func padded(_ content: NSView, _ vertical: CGFloat) -> NSView {
            let view = NSView()
            view.fill(with: content, insets: NSEdgeInsets(top: vertical, left: 22, bottom: vertical, right: 22))
            return view
        }
        let title = FormParts.header(isNew ? String(localized: "新建控制台") : String(localized: "编辑控制台"), String(localized: "在一个目录里常驻一个 Claude Code，在这里和它聊天、批准它的计划。"))
        fill(with: UDDialogStack.group([padded(title, 16), FillView.hairline(), padded(fields, 20), FillView.hairline(), padded(UDDialogStack.row([note, cancel, save], spacing: 10), 14)], spacing: 0))
        refresh()
    }

    private static func hint(_ text: String) -> UDLabel { UDLabel(text, style: .note, color: UDNSColor.text2, yieldsWidth: true) }

    private var candidate: ConsoleProfile {
        var saved = profile
        let model = model.text.trimmingCharacters(in: .whitespaces)
        saved.directory = directory.text.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.startPrompt = startPrompt.text
        saved.model = model.isEmpty ? nil : model
        saved.name = name.text.trimmingCharacters(in: .whitespaces).isEmpty ? ConsoleProfile.defaultName(for: saved.directory) : name.text
        return saved
    }

    /// 拼不出启动命令的原因按字段归位；目录空着不算错，只是不能创建。
    private func refresh() {
        let candidate = candidate
        var failure: ConsoleLaunchCommand.Failure?
        if !candidate.directory.isEmpty, case .failure(let reason) = ConsoleLaunchCommand.make(profile: candidate, mcpConfigPath: "/tmp/mcp.json") { failure = reason }
        directory.errorMessage = failure == .directory ? failure?.message : nil
        directoryHint.isHidden = failure == .directory
        startPrompt.errorMessage = failure == .startPrompt ? failure?.message : nil
        promptHint.isHidden = failure == .startPrompt
        model.errorMessage = failure == .model ? failure?.message : nil
        let isPlaced = failure.map { [.directory, .startPrompt, .model].contains($0) } ?? true
        FormParts.show(isPlaced ? nil : failure?.message, in: problem)
        let fallback = ConsoleProfile.defaultName(for: candidate.directory)
        name.placeholder = fallback.isEmpty ? String(localized: "默认用目录名") : fallback
        save.isEnabled = !candidate.directory.isEmpty && failure == nil
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        directory.text = url.path
        refresh()
    }
}
