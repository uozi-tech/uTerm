#if os(macOS)
import AgentKit
import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// 外壳算好、会变的几样，送给 AppKit 的 Agent 界面。
@MainActor
@Observable
final class AgentPanelInput {
    /// 当前主机的简述，进 system prompt（无则空串）。
    var serverContext = ""
    /// 主机短名。
    var serverName = ""
    var safety = AgentSafety.readAuto
    @ObservationIgnored var setSafety: (AgentSafety) -> Void = { _ in }
    @ObservationIgnored var setActiveProvider: (String) -> Void = { _ in }
}

/// 把一个窗口的 Agent 接上：服务列表与当前服务、审批档位、落库、模型列表的预拉（同 `AssistantBindingModifier`、
/// `AgentSessionModifier`，那两个给还是 SwiftUI 的界面用）。窗口留着它。
@MainActor
final class AgentPanelLink {
    let input = AgentPanelInput()
    private var observations: [UDObservation] = []

    /// - Parameters:
    ///   - serverContext: 当前主机的简述，进 system prompt。
    ///   - serverName: 主机短名。
    init(model: AssistantModel, context: ModelContext, store: UserDefaults, serverContext: @escaping () -> String, serverName: @escaping () -> String) {
        let providers = ModelQuery<AIProvider>(context, sortBy: [SortDescriptor(\.sortOrder)])
        let active = Preference(DefaultsKey.activeProviderID, default: "", store: store), safety = Preference<AgentSafety>(DefaultsKey.agentSafety, default: .readAuto, store: store)
        input.setSafety = { safety.value = $0 }
        input.setActiveProvider = { active.value = $0 }
        model.attach(context: context)
        observations = [
            UDObservation(reading: { providers.items }) { items in
                if model.providers.map(\.id) != items.map(\.id) { model.providers = items }
            },
            UDObservation(reading: { active.value }) { model.activeProviderID = UUID(uuidString: $0) },
            UDObservation(reading: { safety.value }) { [input] in
                model.approvalMode = $0
                input.safety = $0
            },
            UDObservation(reading: { (serverContext(), serverName()) }) { [input] in
                input.serverContext = $0
                input.serverName = $1
            },
            UDObservation(reading: { model.providers.map(\.id) }) { _ in AgentSessionModifier.prefetchModels(model) },
            UDObservation(reading: { AgentSessionModifier.missingModelSignature(model) }) { _ in AgentModelDirectory.fillMissingModels(model.providers) },
        ]
    }
}

/// 工作区 Agent 面板与终端 Agent 共用的输入区：待发队列在上，下面是 DesignKit 的 `UDAgentComposerView`（卡片、发送 ⇄ 停止、
/// 聚焦环都在共享包里），这里只管 uTerm 自己的工具栏内容 —— 附加上下文、模型、思考深度、审批档位。
///
/// 工具栏恒为一行：窄面板里先截模型名，再依次只留图标，不折成两行把输入区撑高。
final class AgentComposerPanel: SettingsSectionView {
    private let model: AssistantModel
    private let input: AgentPanelInput
    private let onOpenSettings: () -> Void
    private let composer: UDAgentComposerView

    init(model: AssistantModel, input: AgentPanelInput, placeholder: String, minLines: Int, onSend: @escaping () -> Void, onAttach: @escaping () -> Void,
         onOpenSettings: @escaping () -> Void) {
        self.model = model
        self.input = input
        self.onOpenSettings = onOpenSettings
        composer = UDAgentComposerView(placeholder: placeholder, minLines: minLines)
        super.init()
        composer.onChange = { model.input = $0 }
        composer.onSend = onSend
        composer.onStop = { model.stop() }
        observe { [composer] in
            composer.text = model.input
            // 忙碌时照样能发 —— 进待发队列，Agent 空闲后依次处理。
            composer.canSend = model.hasDraft
            composer.canStop = model.canStop
            composer.placeholder = model.composerPlaceholder(placeholder)
            composer.status = model.composerStatus
        }

        let attach = UDIconButtonView(systemImage: "plus", side: 26, accessibilityName: String(localized: "附加当前上下文"), onPress: onAttach)
        attach.toolTip = String(localized: "附加当前上下文")
        let effort = SlotView()
        observe({ model.effortChoice.map { ($0.options.map { UDEffortOption(value: $0.value, label: $0.label) }, $0.selection) } }, apply: { choice in
            // 当前模型支持思考深度时才出现（按 provider 协议与模型家族判定，见 `AgentEffortChoice`）。
            guard let (options, selection) = choice else { return effort.show(nil) }
            if let menu = effort.arrangedSubviews.first as? UDComposerEffortMenuView {
                menu.options = options
                menu.selection = selection
                return
            }
            let menu = UDComposerEffortMenuView(options: options, selection: selection)
            menu.onSelect = { model.effortChoice?.select($0) }
            effort.show(menu)
        })
        composer.toolbarItems = [attach, modelMenu(), effort, safetyMenu()]

        let queue = UDAgentQueueStripView()
        queue.onSendNow = { model.sendQueuedAtNextStep(id: $0) }
        queue.onEdit = { model.loadQueuedForEditing(id: $0) }
        queue.onRemove = { model.removeQueued(id: $0) }
        observe {
            queue.items = model.queuedMessages.map { UDAgentQueueItem(id: $0.id, text: $0.text, sendsAtNextStep: $0.delivery == .nextStep) }
            queue.isHidden = model.queuedMessages.isEmpty
        }
        fill(with: UDDialogStack.group([queue, composer], spacing: 8))
    }

    /// 全部 provider 的全部模型按 provider 分组列在一个可搜索的下拉里，在这里直接切换；
    /// 列表来自各 provider 的 `/v1/models`（`AgentModelDirectory`），打开下拉时刷新过期的。
    private func modelMenu() -> NSView {
        let state = { [model] in
            UDComposerModelMenuView.State(label: AgentModelMenu.label(model.activeProvider), help: AgentModelMenu.help(model.activeProvider),
                                          groups: AgentComposerModelMenu.groups(providers: model.providers, catalog: AgentModelDirectory.catalog),
                                          selection: AgentComposerModelMenu.itemID(model.activeProvider), isRefreshing: AgentModelDirectory.catalog.isRefreshing)
        }
        let menu = UDComposerModelMenuView(state: state())
        menu.onOpen = { [model] in AgentModelDirectory.refresh(model.providers) }
        menu.onRefresh = { [model] in AgentModelDirectory.refresh(model.providers, force: true) }
        menu.actions = [UDModelPickerAction(title: String(localized: "管理模型服务…"), systemImage: "slider.horizontal.3", action: onOpenSettings)]
        menu.onSelect = { [model, input] item in
            guard let providerID = UUID(uuidString: item.groupID),
                  let id = model.selectModel(AgentModelItem(providerID: providerID, model: item.title, detail: nil)) else { return }
            input.setActiveProvider(id.uuidString)
        }
        observe { menu.state = state() }
        return menu
    }

    /// 每一项带一行说明：三档的差别靠名字猜不出来。
    private func safetyMenu() -> NSView {
        let button = UDComposerGhostButton()
        // 最先让位，只剩图标。
        button.setContentCompressionResistancePriority(.init(460), for: .horizontal)
        button.setAccessibilityLabel(String(localized: "审批档位"))
        let panel = UDDropdownPanel(width: 300) { [input] panel in
            let head = UDLabel(String(localized: "审批档位"), style: .label, color: UDNSColor.text3)
            let rows = AgentSafety.byAutonomy.map { mode in
                AgentSafetyRow(mode, isSelected: mode == input.safety) {
                    panel.close()
                    input.setSafety(mode)
                }
            }
            let headBox = NSView(), content = NSView()
            headBox.fill(with: head, insets: NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8))
            content.fill(with: UDDialogStack.group([headBox] + rows, spacing: 2), insets: NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6))
            return content
        }
        panel.onOpenChange = { [weak button] in button?.isOpen = $0 }
        button.onPress = { [weak button] in if let button { panel.toggle(from: button) } }
        observe { [input] in
            let safety = input.safety
            button.title = safety.label
            button.systemImage = safety.symbolName
            button.iconColor = safety.tint
            button.toolTip = String(localized: "审批档位：\(safety.label) —— \(safety.detail)")
            button.setAccessibilityValue(safety.label)
        }
        return button
    }
}

private final class AgentSafetyRow: HoverRow {
    init(_ mode: AgentSafety, isSelected: Bool, onPress: @escaping () -> Void) {
        super.init(mode.label, onPress: onPress)
        let texts = UDDialogStack.group([UDLabel(mode.label, style: .emphasis, lines: 1), UDLabel(mode.detail, style: .note, color: UDNSColor.text2, yieldsWidth: true)], spacing: 2)
        let row = UDDialogStack.row([UDSymbolView(mode.symbolName, size: 13, color: mode.tint).pinned(width: 18), texts], spacing: 8)
        row.alignment = .top
        fill(with: row, insets: NSEdgeInsets(top: 7, left: 8, bottom: 7, right: 8))
        setAccessibilityHelp(mode.detail)
        self.isSelected = isSelected
    }
}

// MARK: - 模型下拉的数据

/// 共享的 `AgentModelMenu` 换成 DesignKit 下拉的类型（单测守它）。
enum AgentComposerModelMenu {
    /// 下拉项 id：`provider id|模型 id`。
    static func itemID(_ provider: AIProvider?) -> String? {
        AgentModelMenu.itemID(provider)
    }

    @MainActor
    static func groups(providers: [AIProvider], catalog: AgentModelCatalog) -> [UDModelPickerGroup] {
        AgentModelMenu.groups(providers: providers, catalog: catalog).map { group in
            let status: UDModelPickerGroup.Status
            switch group.status {
            case .loading: status = .loading
            case .failed(let message): status = .failed(message)
            case .ready: status = .ready
            }
            return UDModelPickerGroup(
                id: group.id, title: group.title,
                items: group.items.map {
                    UDModelPickerItem(id: $0.id, groupID: group.id, title: $0.model, detail: $0.detail)
                },
                status: status)
        }
    }

    /// 「默认」+ 该模型支持的档位。
    static func effortOptions(_ support: AgentReasoningSupport) -> [UDEffortOption] {
        AgentModelMenu.effortOptions(support).map { UDEffortOption(value: $0.value, label: $0.label) }
    }
}

// MARK: - 审批档位的图标与颜色

extension AgentSafety {
    /// 最保守的一档不抢眼；放权越多颜色越醒目。图标与排列顺序在共享的 `AgentComposerSupport`。
    @MainActor var tint: NSColor {
        switch self {
        case .confirm:  return UDNSColor.text3
        case .readAuto: return UDNSColor.accentInk
        case .auto:     return UDNSColor.warning
        }
    }
}
#endif
