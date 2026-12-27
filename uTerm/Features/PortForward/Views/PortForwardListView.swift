import AppKit
import SwiftData
import UDesignKit

/// 转发规则的增改和弹出的编辑卡片，单台主机和全局两个窗口共用。
class ForwardingPage: SettingsSectionView {
    let context: ModelContext
    let coordinator: ForwardingCoordinator
    /// 首连未知主机时的确认框绑在窗口的这一个上，不能另起一个。
    let relay: HostKeyChallengeRelay
    private var modal: UDModalView?

    init(context: ModelContext, coordinator: ForwardingCoordinator, relay: HostKeyChallengeRelay) {
        self.context = context
        self.coordinator = coordinator
        self.relay = relay
        super.init()
    }

    final func start(_ rule: ForwardingRule, on server: ServerProfile) {
        coordinator.start(rule.snapshot, on: server, relay: relay, modelContainer: context.container)
    }

    final func retry(_ rule: ForwardingRule, on server: ServerProfile) {
        coordinator.retry(rule.snapshot, on: server, relay: relay, modelContainer: context.container)
    }

    /// - Parameter rules: 查端口冲突用，只看同一台主机的。
    final func edit(_ rule: ForwardingRule?, on server: ServerProfile, rules: [ForwardingRule]) {
        guard modal == nil else { return }
        let editor = ForwardEditor(server: server, existing: rule, allRules: rules.map(\.snapshot), onCancel: { [weak self] in self?.closeEditor() },
                                   onSave: { [weak self] in
                                       self?.save($0, to: rule, on: server)
                                       self?.closeEditor()
                                   })
        let modal = UDModalView(content: editor, width: ForwardEditor.width) { [weak self] in self?.closeEditor() }
        self.modal = modal
        fill(with: modal)
    }

    private func closeEditor() {
        modal?.removeFromSuperview()
        modal = nil
    }

    private func save(_ draft: ForwardEditorDraft, to rule: ForwardingRule?, on server: ServerProfile) {
        if let rule {
            // 只改名称或「连接时自动启动」不动隧道；地址、端口变了，旧隧道按旧配置建的，停掉。
            if draft.commit(to: rule, in: context) {
                coordinator.stop(rule.id)
                tunnelRewired(rule, on: server)
            }
        } else {
            let store = ForwardingRuleStore(context: context)
            store.add(ForwardingRule(serverID: server.id, name: draft.name, kind: draft.kind, listenHost: draft.listenHost, listenPort: draft.listenPort,
                                     destHost: draft.destHost, destPort: draft.destPort, destLabel: nil, autostart: draft.autostart,
                                     sortOrder: store.nextSortOrder(forServer: server.id)))
        }
        rulesChanged()
    }

    /// 规则的地址变了、旧隧道已经停掉之后。
    func tunnelRewired(_ rule: ForwardingRule, on server: ServerProfile) {}
    /// 规则增删之后。
    func rulesChanged() {}
}

/// 一台主机的转发：按类型筛选、起停、新建、编辑、删除。
final class PortForwardPage: ForwardingPage {
    @MainActor @Observable
    fileprivate final class State { var filter: ForwardKind? }

    private let server: ServerProfile
    private let rules: ModelQuery<ForwardingRule>
    private let state = State()

    init(server: ServerProfile, context: ModelContext, coordinator: ForwardingCoordinator, relay: HostKeyChallengeRelay) {
        self.server = server
        let id = server.id
        rules = ModelQuery(context, sortBy: [SortDescriptor(\.sortOrder)], filter: #Predicate { $0.serverID == id })
        super.init(context: context, coordinator: coordinator, relay: relay)
        let name = server.name.isEmpty ? server.host : server.name
        fill(with: UDDialogStack.group([
            WindowTitleBarView(title: String(localized: "端口转发 · \(name)", comment: "窗口标题：参数是主机名"), fill: UDNSColor.panel).pinned(height: WindowTitleBarView.height),
            toolbar(), FillView.hairline(), listArea(),
        ], spacing: 0))
    }

    private func toolbar() -> NSView {
        let filter = SlotView()
        filter.setHuggingPriority(.required, for: .horizontal)
        let activeDot = UDStatusDotView(color: UDNSColor.success, diameter: 6), errorDot = UDStatusDotView(color: UDNSColor.danger, diameter: 6)
        let active = UDLabel(style: .note, color: UDNSColor.text3, lines: 1), errors = UDLabel(style: .note, color: UDNSColor.danger, lines: 1)
        let add = UDButtonView(String(localized: "新建", comment: "新建端口转发规则"), systemImage: "plus") { [weak self] in self?.beginEdit(nil) }
        observe({ [rules, state] in
            var counts: [ForwardKind: Int] = [:]
            for rule in rules.items { counts[rule.kind, default: 0] += 1 }
            return (rules.items.count, counts, state.filter)
        }, apply: { [state] total, counts, selected in
            filter.show(UDSegmentedView(selection: selected, options: [
                (value: nil, label: String(localized: "全部 \(total)", comment: "端口转发筛选：全部规则及数量")),
                (value: .local, label: String(localized: "本地 \(counts[.local] ?? 0)", comment: "端口转发筛选：本地转发及数量")),
                (value: .remote, label: String(localized: "远程 \(counts[.remote] ?? 0)", comment: "端口转发筛选：远程转发及数量")),
                (value: .dynamic, label: String(localized: "动态 \(counts[.dynamic] ?? 0)", comment: "端口转发筛选：动态转发及数量")),
            ] as [(value: ForwardKind?, label: String)]) { state.filter = $0 })
        })
        let errorRow = UDDialogStack.row([errorDot, errors], spacing: 6)
        observe { [rules, coordinator] in
            let statuses = rules.items.map { coordinator.status($0.id) }
            let up = statuses.count { $0 == .active }, failed = statuses.count { if case .error = $0 { true } else { false } }
            activeDot.color = up > 0 ? UDNSColor.success : UDNSColor.text4
            active.text = String(localized: "\(up) 活跃", comment: "活跃的端口转发规则数")
            errors.text = String(localized: "\(failed) 异常", comment: "出错的端口转发规则数")
            errorRow.isHidden = failed == 0
        }
        let bar = NSView()
        bar.fill(with: UDDialogStack.row([filter, UDDialogStack.spacer(), UDDialogStack.row([activeDot, active], spacing: 6), errorRow, add], spacing: 12),
                 insets: NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16))
        return bar
    }

    private func listArea() -> NSView {
        let table = VariedListTable<ForwardRow.Content, ForwardRow>(
            insets: NSEdgeInsets(top: 12, left: 0, bottom: 16, right: 0), height: { $0.showsReason ? ForwardRow.errorHeight : ForwardRow.height },
            make: { [weak self] in
                ForwardRow(actions: .init(onToggle: { rule, isOn in
                    guard let self else { return }
                    isOn ? self.start(rule, on: self.server) : self.coordinator.stop(rule.id)
                }, onRetry: { if let self { self.retry($0, on: self.server) } }, onEdit: { self?.beginEdit($0) }, onDelete: { self?.requestDelete($0) }))
            }, configure: { $0.show($1) })
        let empty = SlotView()
        let area = NSView()
        area.setContentHuggingPriority(.init(1), for: .vertical)
        area.fill(with: table, insets: NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16))
        area.fill(with: empty)
        observe { [weak self, rules, state, coordinator] in
            let visible = state.filter.map { kind in rules.items.filter { $0.kind == kind } } ?? rules.items
            table.show(visible.enumerated().map { index, rule in
                .init(rule: rule, status: coordinator.status(rule.id), issue: coordinator.connectionIssue(rule.id)?.reason,
                      position: .init(isFirst: index == 0, isLast: index == visible.count - 1))
            })
            table.isHidden = visible.isEmpty
            empty.show(visible.isEmpty ? self?.emptyState(state.filter) : nil)
        }
        return area
    }

    private func emptyState(_ kind: ForwardKind?) -> NSView {
        EmptyStateView(symbol: "arrow.left.arrow.right", title: kind == nil ? String(localized: "还没有端口转发规则") : String(localized: "该类型暂无转发规则"),
                       message: kind?.desc ?? String(localized: "把端口经 SSH 隧道在本机与远端之间打通，或开一个 SOCKS5 代理。"),
                       action: UDButtonView(String(localized: "新建转发")) { [weak self] in self?.beginEdit(nil) })
    }

    private func beginEdit(_ rule: ForwardingRule?) { edit(rule, on: server, rules: rules.items) }

    private func requestDelete(_ rule: ForwardingRule) {
        let address = "\(rule.kind.flag) \(rule.listenHost):\(String(rule.listenPort))"
        confirmDeletion(String(localized: "删除「\(rule.name)」？"), String(localized: "将删除这条\(rule.kind.label)规则 \(address)。")) { [weak self] in
            guard let self else { return }
            coordinator.stop(rule.id)
            ForwardingRuleStore(context: context).delete(rule)
            rulesChanged()
        }
    }

    override func rulesChanged() { rules.reload() }
}
