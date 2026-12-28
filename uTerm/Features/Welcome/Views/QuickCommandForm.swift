import AppKit
import SwiftUI
import UDesignKit

/// 新建、编辑快捷命令，占右边整栏。
final class QuickCommandForm: SettingsSectionView {
    struct Draft {
        var name = ""
        var serverIDs: [UUID] = []
        var command = ""
        var intent = ""
        var aiAssisted = false
    }

    @MainActor @Observable
    fileprivate final class State {
        var draft: Draft
        var selected: Set<UUID>

        init(_ draft: Draft) {
            self.draft = draft
            selected = Set(draft.serverIDs)
        }
    }

    private let hosts: [QuickCommandHostRef]
    private let state: State

    init(hosts: [QuickCommandHostRef], editing command: QuickCommand?, onCancel: @escaping () -> Void, onSave: @escaping (Draft) -> Void) {
        self.hosts = hosts
        var draft = Draft()
        if let command {
            draft = Draft(name: command.name, serverIDs: command.serverIDs, command: command.command, intent: command.intent, aiAssisted: command.aiAssisted)
        } else if let first = hosts.first {
            draft.serverIDs = [first.id]
        }
        // 已删除、或改成「仅 SFTP」的主机不算选中，否则「N / 总数」和勾选对不上。
        let known = Set(hosts.map(\.id))
        draft.serverIDs.removeAll { !known.contains($0) }
        state = State(draft)
        super.init()
        let state = state

        let title = UDLabel(command == nil ? String(localized: "新建快捷命令") : String(localized: "编辑快捷命令"),
                            style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1, yieldsWidth: true)
        let header = NSView().pinned(height: 44)
        header.fill(with: title, insets: NSEdgeInsets(top: 13, left: 18, bottom: 13, right: 18))

        let name = UDTextFieldView(placeholder: String(localized: "例如：重启 Nginx 并健康检查"), text: draft.name) { state.draft.name = $0 }
        // 随内容长高，贴进来一整个脚本时到这么高为止，再多在框里滚。
        let intent = UDTextAreaView(placeholder: String(localized: "例如：重启 Nginx 后做健康检查，异常就自动诊断修复"), text: draft.intent,
                                    minHeight: 64, maxHeight: 360) { state.draft.intent = $0 }
        let shell = UDTextAreaView(placeholder: "sudo systemctl restart nginx && curl -fsS localhost/healthz", text: draft.command,
                                   monospaced: true, minHeight: 80, maxHeight: 440) { state.draft.command = $0 }
        let intentField = FormParts.field(String(localized: "AI 指令"), hint: String(localized: "自然语言 · 描述你想让 AI 做什么"), intent)
        let commandTitle = UDLabel(style: FormParts.fieldTitle, color: UDNSColor.text2, lines: 1)
        commandTitle.setContentHuggingPriority(.required, for: .horizontal)
        let commandHint = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        let commandField = UDDialogStack.group([UDDialogStack.row([commandTitle, commandHint], spacing: 8), shell], spacing: 6)

        // 整句一个键（译者能调语序），再把其中强调的那段找出来上色。
        let emphasis = String(localized: "续接下一步", comment: "「运行时让 AI 读取输出、自动诊断并续接下一步」里强调的部分")
        let blurb = UDLabel(String(localized: "运行时让 AI 读取输出、自动诊断并\(emphasis)", comment: "参数是强调显示的「续接下一步」"),
                            style: .note, color: UDNSColor.text2, yieldsWidth: true)
        blurb.tint(emphasis, UDNSColor.text)
        let toggle = toggle(get: { state.draft.aiAssisted }, set: { state.draft.aiAssisted = $0 })
        toggle.tint = QuickCommandTint.ai
        let aiRow = QuickCommandTint.toggleRow(blurb, toggle: toggle)
        toggle.setAccessibilityLabel(String(localized: "AI 介入"))
        // AI 命令以说人话为主，shell 命令降成「等效命令」，可以不填。
        observe {
            let isAI = state.draft.aiAssisted
            intentField.isHidden = !isAI
            commandTitle.text = isAI ? String(localized: "等效命令") : String(localized: "执行命令")
            commandHint.text = isAI ? String(localized: "AI 实际执行 · 可留空让 AI 自行决定") : String(localized: "支持 && 串联多条")
            aiRow.show(isAI)
        }

        let content = UDDialogStack.group([
            FormParts.field(String(localized: "名称", comment: "快捷命令名称"), name),
            FormParts.field(String(localized: "关联主机"), hint: String(localized: "可多选 · 并行执行"), hostSelector()),
            intentField, commandField,
            FormParts.field(String(localized: "AI 介入"), hint: String(localized: "可选"), aiRow.view),
        ], spacing: 16)

        let cancel = UDButtonView(String(localized: "取消"), style: .secondary, onPress: onCancel)
        cancel.keyEquivalent = "\u{1b}"
        let save = UDButtonView(String(localized: "保存")) {
            var draft = state.draft
            draft.serverIDs = hosts.map(\.id).filter(state.selected.contains)
            draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.command = draft.command.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.intent = draft.intent.trimmingCharacters(in: .whitespacesAndNewlines)
            onSave(draft)
        }
        observe {
            save.isEnabled = QuickCommandLogic.isSaveable(name: state.draft.name, hasServers: !state.selected.isEmpty, command: state.draft.command,
                                                          intent: state.draft.intent, ai: state.draft.aiAssisted)
        }
        let footer = NSView().pinned(height: 56)
        footer.fill(with: UDDialogStack.row([UDDialogStack.spacer(), cancel, save], spacing: 10), insets: NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 18))
        fill(with: UDDialogStack.group([
            header, FillView.hairline(), ScrollColumn(content, insets: NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)), FillView.hairline(), footer,
        ], spacing: 0))
    }

    // MARK: - 选主机

    private func hostSelector() -> NSView {
        let selector = SelectField(String(localized: "关联主机"), panel: { [weak self] _ in self?.hostPanel() ?? NSView() })
        observe { [weak selector, hosts, state] in
            if let summary = QuickCommandLogic.selectionSummary(hosts, selected: state.selected) {
                selector?.show(summary, detail: state.selected.count > 1 ? String(localized: "并行") : "", symbol: "circle.fill", tint: UDNSColor.success)
            } else {
                selector?.show(String(localized: "选择主机…（可多选）"), color: UDNSColor.text3)
            }
        }
        return selector
    }

    private func hostPanel() -> NSView {
        guard !hosts.isEmpty else {
            let none = UDLabel(String(localized: "没有可用的主机"), style: .note, color: UDNSColor.text3)
            none.alignment = .center
            let view = NSView()
            view.fill(with: none, insets: NSEdgeInsets(top: 18, left: 12, bottom: 18, right: 12))
            return view
        }
        return HostPanel(hosts: hosts, selected: { [state] in state.selected }, select: { [state] in state.selected = $0 })
    }

    private final class HostPanel: SettingsSectionView {
        init(hosts: [QuickCommandHostRef], selected: @escaping () -> Set<UUID>, select: @escaping (Set<UUID>) -> Void) {
            super.init()
            let rows = HostPickerList.Row.grouped(hosts, selectsGroups: true)
            func list() -> HostPickerList {
                HostPickerList(rows: rows, kind: .multiple, selected: selected(), maxHeight: 240,
                               onPick: { select(selected().symmetricDifference([$0])) },
                               onToggleGroup: { ids in
                                   let current = selected()
                                   select(ids.allSatisfy(current.contains) ? current.subtracting(ids) : current.union(ids))
                               })
            }
            let picker = NSHostingView(rootView: list())
            let count = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
            let all = UDButtonView("", style: .secondary, height: 24) { select(selected().count == hosts.count ? [] : Set(hosts.map(\.id))) }
            let bar = NSView()
            bar.fill(with: UDDialogStack.row([count, all], spacing: 8), insets: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
            observe {
                picker.rootView = list()
                count.text = String(localized: "\(selected().count) / \(hosts.count) 台 · 并行执行")
                all.title = selected().count == hosts.count ? String(localized: "清空") : String(localized: "全选")
            }
            fill(with: UDDialogStack.group([picker, FillView.hairline(), bar], spacing: 0))
        }
    }
}
