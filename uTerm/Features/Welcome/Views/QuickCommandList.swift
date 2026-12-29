import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// 快捷命令页：左边命令列表，右边是选中那条的详情，新建和编辑也在右边。
final class QuickCommandList: SettingsSectionView {
    enum Mode: Equatable {
        case view
        case create
        case edit
    }

    @MainActor @Observable
    fileprivate final class State {
        var selectedID: UUID?
        var mode = Mode.view
    }

    private struct Row {
        let command: QuickCommand
        let firstHost: String?
        let isSelected: Bool
    }

    private let model: WelcomeModel
    private let state = State()
    private let panel = NSView()
    private var panelWidth: NSLayoutConstraint!
    private var shown: (selected: UUID?, mode: Mode)?
    private var store: QuickCommandStore { QuickCommandStore(context: model.context) }
    private var commands: [QuickCommand] { model.commands.items }
    private var selected: QuickCommand? { commands.first { $0.id == state.selectedID } }

    init(model: WelcomeModel) {
        self.model = model
        super.init()
        let list = makeList()
        list.setContentHuggingPriority(.init(1), for: .horizontal)
        let columns = UDDialogStack.row([list, FillView.hairline(vertical: true), panel], spacing: 0)
        for view in columns.arrangedSubviews { view.heightAnchor.constraint(equalTo: columns.heightAnchor).isActive = true }
        panelWidth = panel.widthAnchor.constraint(equalToConstant: Self.panelWidth(available: 1000))
        panelWidth.isActive = true
        let empty = emptyState()
        fill(with: columns)
        fill(with: empty)
        observe { [state] in
            let isEmpty = model.commands.items.isEmpty && state.mode == .view
            columns.isHidden = isEmpty
            empty.isHidden = !isEmpty
        }
        observe({ [state] in (model.commands.items.map(\.id), state.selectedID, state.mode) }, apply: { [weak self] ids, selected, mode in
            guard let self else { return }
            if selected.map(ids.contains) != true, selected != ids.first { return state.selectedID = ids.first }
            // 同步导入也会走到这里：正在填的表单不能重建，填了一半的内容会丢。
            if mode != .view, let shown, shown.selected == selected, shown.mode == mode { return }
            shown = (selected, mode)
            showPanel(mode)
        })
    }

    /// 窗口窄时右边让到 280，保住列表里的命令名。
    static func panelWidth(available: CGFloat) -> CGFloat { min(360, max(280, available - 300)) }

    override func layout() {
        let width = Self.panelWidth(available: bounds.width)
        if panelWidth.constant != width { panelWidth.constant = width }
        super.layout()
    }

    // MARK: - 左边

    private func makeList() -> NSView {
        let title = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        let add = UDButtonView(String(localized: "新建命令"), systemImage: "plus", height: 28) { [state] in state.mode = .create }
        let header = NSView().pinned(height: 44)
        header.fill(with: UDDialogStack.row([title, add]), insets: NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16))
        let table = ListTable<Row, QuickCommandRow>(rowHeight: 60, make: { [weak self] in
            QuickCommandRow { id in
                self?.state.mode = .view
                self?.state.selectedID = id
            }
        }, configure: { $0.show($1.command, firstHost: $1.firstHost, isSelected: $1.isSelected) })
        observe({ [weak self] () -> [Row] in
            guard let self else { return [] }
            return commands.map { Row(command: $0, firstHost: self.firstHost(of: $0), isSelected: $0.id == self.state.selectedID && self.state.mode == .view) }
        }, apply: { rows in
            table.show(rows)
            title.text = "\(String(localized: "快捷命令")) · \(rows.count)"
        })
        return UDDialogStack.group([header, table], spacing: 0)
    }

    private func firstHost(of command: QuickCommand) -> String? {
        guard let first = command.serverIDs.first else { return nil }
        return QuickCommandTargets.resolve([first], in: model.hosts).first?.name
    }

    private func emptyState() -> NSView {
        // 整句一个键（译者能调语序），再把其中的「AI 介入」那段找出来染色。
        let ai = String(localized: "AI 介入")
        let sentence = String(localized: "把常用运维操作存成一条命令，绑定一台或多台主机并行执行，也可以让 \(ai)，自动诊断并续接。",
                              comment: "参数是染色显示的「AI 介入」")
        let blurb = UDLabel(sentence, style: UDTextStyle(size: 13, line: 20), color: UDNSColor.text3)
        blurb.alignment = .center
        blurb.tint(ai, QuickCommandTint.ai)
        let title = UDLabel(String(localized: "还没有快捷命令"), style: .section)
        title.alignment = .center
        let stack = NSStackView(views: [PromptGlyph(size: 48), title, blurb,
                                        UDButtonView(String(localized: "新建命令"), systemImage: "plus") { [state] in state.mode = .create }])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.setCustomSpacing(16, after: stack.arrangedSubviews[0])
        stack.setCustomSpacing(22, after: blurb)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let view = NSView()
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor), stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48), stack.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
        ])
        return view
    }

    // MARK: - 右边

    private func showPanel(_ mode: Mode) {
        panel.subviews.forEach { $0.removeFromSuperview() }
        switch mode {
        case .create: panel.fill(with: form(editing: nil))
        case .edit: if let selected { panel.fill(with: form(editing: selected)) }
        case .view:
            guard let selected else { return }
            panel.fill(with: QuickCommandDetail(command: selected, model: model, onEdit: { [state] in state.mode = .edit },
                                                onRun: { [weak self] in self?.run(selected) },
                                                onDelete: { [weak self] in self?.confirmDelete(selected) }))
        }
    }

    private func form(editing command: QuickCommand?) -> NSView {
        // 「仅 SFTP」的主机不能执行命令，不列。
        let hosts = model.hosts.filter { !$0.sftpOnly }.map {
            QuickCommandHostRef(id: $0.id, name: QuickCommandTargets.displayName($0), group: $0.group, username: $0.username, host: $0.host, port: $0.port)
        }
        return QuickCommandForm(hosts: hosts, editing: command, onCancel: { [state] in state.mode = .view }, onSave: { [weak self] in self?.save($0, to: command) })
    }

    private func save(_ draft: QuickCommandForm.Draft, to command: QuickCommand?) {
        if let command {
            store.update(command, name: draft.name, serverIDs: draft.serverIDs, command: draft.command, intent: draft.intent, aiAssisted: draft.aiAssisted)
        } else {
            let created = store.create(name: draft.name, serverIDs: draft.serverIDs, command: draft.command, intent: draft.intent, aiAssisted: draft.aiAssisted)
            model.commands.reload()
            state.selectedID = created.id
        }
        state.mode = .view
    }

    /// 删命令会连带删掉它的全部执行日志（经 iCloud 同步到别的设备），先问一句。
    private func confirmDelete(_ command: QuickCommand) {
        confirm(String(localized: "删除命令「\(command.name)」？"), String(localized: "这条命令和它的全部执行日志都会删除，此操作无法撤销。"),
                action: String(localized: "删除"), destructive: true) { [weak self] in
            guard let self else { return }
            // 选中后一条，没有后一条就前一条。
            let rest = commands.filter { $0.id != command.id }
            let position = commands.firstIndex { $0.id == command.id } ?? 0
            state.selectedID = rest.isEmpty ? nil : rest[min(position, rest.count - 1)].id
            state.mode = .view
            store.delete(command)
            model.commands.reload()
        }
    }

    /// 多台开并行执行窗口（计数和日志由它写）；单台加 AI 交给工作区里的助手；单台直接在后台执行。
    private func run(_ command: QuickCommand) {
        let targets = QuickCommandTargets.runnable(command.serverIDs, in: model.hosts)
        guard let primary = targets.first else { return }
        let openWindow = AppWindowOpener()
        if targets.count > 1 {
            openWindow(value: ParallelRunWindowID(commandID: command.id))
        } else if command.aiAssisted {
            let prefill = QuickCommandLogic.agentPrefill(name: command.name, intent: command.intent, command: command.command)
            QuickCommandInbox.shared.enqueue(serverID: primary.id, command: prefill)
            primary.lastConnectedAt = Date()
            // 在对话里交互执行，没有逐台退出码可记，只更新上次运行和次数。
            store.recordInvocation(command)
            openWindow(value: WorkspaceWindowID(serverID: primary.id))
        } else {
            // `QuickCommandRun` 是模型对象，不能当 Task 的结果，丢掉返回值。
            Task { [store, model] in _ = await model.runner.run(command, targets: targets, store: store, container: model.context.container) }
        }
    }
}

extension UDLabel {
    /// 把其中一段换个颜色；之后再改 `text` 就没了。
    func tint(_ part: String, _ color: NSColor) {
        let text = NSMutableAttributedString(attributedString: attributedStringValue)
        text.addAttribute(.foregroundColor, value: color, range: (text.string as NSString).range(of: part))
        attributedStringValue = text
    }
}

/// 一条命令：图标、名称、命令预览（AI 命令是那句自然语言），行尾是主机。列窄时行尾不显示。
final class QuickCommandRow: HoverRow {
    private let glyph = PromptGlyph(size: 30)
    private let name = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1, yieldsWidth: true)
    private let sparkle = UDSymbolView("sparkles", size: 10, color: QuickCommandTint.ai)
    private let preview = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private let badges = SlotView()
    private var id: UUID?

    init(onSelect: @escaping (UUID) -> Void) {
        super.init("")
        radius = 0
        selectedFill = { Self.neutralFill }
        onPress = { [weak self] in if let id = self?.id { onSelect(id) } }
        for view in [name, preview] { view.setAccessibilityElement(false) }
        badges.setHuggingPriority(.required, for: .horizontal)
        let texts = UDDialogStack.group([name, UDDialogStack.row([sparkle, preview], spacing: 5)], spacing: 2)
        let row = UDDialogStack.row([glyph, texts, badges], spacing: 12)
        fill(with: row, insets: NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16))
    }

    func show(_ command: QuickCommand, firstHost: String?, isSelected: Bool) {
        id = command.id
        glyph.isAI = command.aiAssisted
        name.text = command.name
        sparkle.isHidden = !command.aiAssisted
        preview.style = command.aiAssisted ? .note : UDTextStyle(size: 12, line: 17, isMonospaced: true)
        preview.text = command.aiAssisted ? QuickCommandLogic.aiIntentText(name: command.name, intent: command.intent) : "$ \(command.command)"
        let views = [command.aiAssisted ? QuickCommandTint.aiBadge() : nil, QuickCommandTint.hostsBadge(count: command.serverIDs.count, firstName: firstHost)]
        badges.show(UDDialogStack.row(views.compactMap { $0 }, spacing: 8))
        self.isSelected = isSelected
        setAccessibilityLabel(command.name)
        setAccessibilityValue(preview.text)
        showBadges()
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        showBadges()
    }

    private func showBadges() {
        let hidden = bounds.width < 380
        if badges.isHidden != hidden { badges.isHidden = hidden }
    }
}
