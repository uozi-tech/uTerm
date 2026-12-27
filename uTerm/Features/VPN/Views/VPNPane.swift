import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// 欢迎窗口里的「VPN」：前置 VPN 的列表与详情（同「我的 Mac」：左列表、右详情）。
/// 主机在表单的「前置 VPN」里选用这里的 VPN；连那台主机时 uTerm 自己建隧道，最后一个连接断开 30 秒后自动断开。
struct VPNPane: View {
    @Environment(\.modelContext) private var context
    @State private var route: FormRoute?

    private enum FormRoute: Identifiable {
        case new
        case edit(VPNProfile)
        var id: String {
            switch self {
            case .new: "new"
            case .edit(let vpn): vpn.id.uuidString
            }
        }
    }

    var body: some View {
        AppKitHost { VPNPage(context: context) { route = $0.map(FormRoute.edit) ?? .new } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(UD.panel)
            .sheet(item: $route) { route in
                switch route {
                case .new: VPNFormView(editing: nil)
                case .edit(let vpn): VPNFormView(editing: vpn)
                }
            }
    }
}

private final class VPNPage: SettingsSectionView {
    @MainActor @Observable
    final class State {
        var selectedID: UUID?
    }

    private struct Row {
        let vpn: VPNProfile
        let hostCount: Int
        let isSelected: Bool
    }

    private let context: ModelContext
    private let vpns: ModelQuery<VPNProfile>
    private let hosts: ModelQuery<ServerProfile>
    private let state = State()
    /// nil = 新建。
    private let edit: (VPNProfile?) -> Void

    init(context: ModelContext, edit: @escaping (VPNProfile?) -> Void) {
        self.context = context
        self.edit = edit
        vpns = ModelQuery(context, sortBy: [SortDescriptor(\.sortOrder), SortDescriptor(\.createdAt)])
        hosts = ModelQuery(context)
        super.init()
        let detail = NSView()
        detail.setContentHuggingPriority(.init(1), for: .horizontal)
        let columns = UDDialogStack.row([listColumn().pinned(width: 300), FillView.hairline(vertical: true), detail], spacing: 0)
        for view in columns.arrangedSubviews { view.heightAnchor.constraint(equalTo: columns.heightAnchor).isActive = true }
        let empty = emptyState()
        fill(with: UDDialogStack.group([columns, empty], spacing: 0))
        observe { [vpns] in
            columns.isHidden = vpns.items.isEmpty
            empty.isHidden = !vpns.items.isEmpty
        }
        observe({ [vpns, state] in (vpns.items.map(\.id), state.selectedID) }, apply: { [weak self] ids, selected in
            guard let self else { return }
            if let selected, ids.contains(selected) {
                detail.subviews.forEach { $0.removeFromSuperview() }
                if let vpn = vpns.items.first(where: { $0.id == selected }) {
                    detail.fill(with: VPNDetailPage(vpn: vpn, hosts: hosts, onEdit: { [weak self] in self?.edit(vpn) },
                                                    onDelete: { [weak self] in self?.confirmDelete(vpn) }))
                }
            } else {
                state.selectedID = ids.first
            }
        })
    }

    private func hostsUsing(_ vpn: VPNProfile) -> [ServerProfile] { hosts.items.filter { $0.vpnID == vpn.id } }

    private func listColumn() -> NSView {
        let title = UDLabel("VPN", style: FormParts.sectionTitle, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        title.markAsHeading()
        let add = UDIconButtonView(systemImage: "plus", accessibilityName: String(localized: "新建 VPN")) { [edit] in edit(nil) }
        add.toolTip = String(localized: "新建 VPN")
        let header = NSView().pinned(height: 44)
        header.fill(with: UDDialogStack.row([title, add]), insets: NSEdgeInsets(top: 0, left: ServerRowLayout.contentPadding, bottom: 0, right: 16))

        let table = ListTable<Row, VPNRow>(rowHeight: 48, insets: NSEdgeInsets(top: 0, left: 0, bottom: 12, right: 0), make: { [weak self] in
            let row = VPNRow()
            row.onSelect = { self?.state.selectedID = $0.id }
            row.onEdit = {
                self?.state.selectedID = $0.id
                self?.edit($0)
            }
            row.onDelete = { self?.confirmDelete($0) }
            return row
        }, configure: { $0.show($1.vpn, hostCount: $1.hostCount, isSelected: $1.isSelected) })
        observe({ [weak self] in
            guard let self else { return [] }
            return vpns.items.map { Row(vpn: $0, hostCount: self.hostsUsing($0).count, isSelected: $0.id == self.state.selectedID) }
        }, apply: { table.show($0) })
        return UDDialogStack.group([header, table], spacing: 0)
    }

    private func emptyState() -> NSView {
        let kinds = UDLabel(String(localized: "支持 IKEv2（共享密钥、用户名密码、证书）与 Cisco IPSec。"), style: .note, color: UDNSColor.text3)
        kinds.alignment = .center
        let create = UDButtonView(String(localized: "新建 VPN…"), systemImage: "plus") { [edit] in edit(nil) }
        let action = NSStackView(views: [kinds, create])
        action.orientation = .vertical
        action.spacing = 20
        return EmptyStateView(symbol: "lock.shield", title: String(localized: "还没有 VPN"),
                              message: String(localized: "有的主机只能经公司或机房的 IPSec VPN 连到。在这里加上 VPN，再在主机表单的「前置 VPN」里选它：连接时 uTerm 自己建隧道，不用先打开系统的 VPN。"),
                              action: action)
    }

    private func confirmDelete(_ vpn: VPNProfile) {
        let count = hostsUsing(vpn).count
        let message = count > 0
            ? String(localized: "有 \(count) 台主机用它做前置 VPN，删掉后这些主机改为直接连接。它的密钥和证书会从钥匙串里一并删掉。")
            : String(localized: "它的密钥和证书会从钥匙串里一并删掉。")
        confirm(String(localized: "删除 VPN「\(vpn.name)」？"), message, action: String(localized: "删除"), destructive: true) { [weak self] in
            guard let self else { return }
            VPNProfileStore(context: context).delete(vpn)
            vpns.reload()
        }
    }
}

private final class VPNRow: NSView {
    var onSelect: ((VPNProfile) -> Void)?
    var onEdit: ((VPNProfile) -> Void)?
    var onDelete: ((VPNProfile) -> Void)?

    private let button = HoverRow("")
    private let name = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1, yieldsWidth: true)
    private let summary = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private let count = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
    private var vpn: VPNProfile?

    init() {
        super.init(frame: .zero)
        button.radius = 0
        // 单击选中、双击编辑：读 clickCount，不让单击等着和双击消歧。
        button.onPress = { [weak self] in
            guard let self, let vpn else { return }
            if NSApp.currentEvent?.clickCount == 2 { onEdit?(vpn) } else { onSelect?(vpn) }
        }
        button.fill(with: UDDialogStack.row([
            UDSymbolView("lock.shield", size: 15, color: UDNSColor.accentInk).pinned(width: 24), UDDialogStack.group([name, summary], spacing: 2), count,
        ], spacing: 10), insets: NSEdgeInsets(top: 0, left: ServerRowLayout.contentPadding, bottom: 0, right: ServerRowLayout.contentPadding))
        fill(with: button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ vpn: VPNProfile, hostCount: Int, isSelected: Bool) {
        self.vpn = vpn
        name.text = vpn.name
        summary.text = vpn.summary
        count.text = String(hostCount)
        count.isHidden = hostCount == 0
        button.toolTip = hostCount > 0 ? String(localized: "\(hostCount) 台主机在用") : nil
        button.isSelected = isSelected
        button.setAccessibilityLabel(vpn.name)
        button.setAccessibilityValue(vpn.summary)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let vpn else { return nil }
        let menu = NSMenu()
        menu.items = [.run(String(localized: "编辑…")) { [weak self] in self?.onEdit?(vpn) }, .separator(),
                      .run(String(localized: "删除…")) { [weak self] in self?.onDelete?(vpn) }]
        return menu
    }
}

private final class VPNDetailPage: SettingsSectionView {
    init(vpn: VPNProfile, hosts: ModelQuery<ServerProfile>, onEdit: @escaping () -> Void, onDelete: @escaping () -> Void) {
        super.init()
        let name = UDLabel(style: FormParts.pageTitle, lines: 1, yieldsWidth: true), kind = UDLabel(style: .note, color: UDNSColor.text3, lines: 1)
        let header = UDDialogStack.row([
            UDSymbolView("lock.shield.fill", size: 26, color: UDNSColor.accentInk), UDDialogStack.group([name, kind], spacing: 3),
            UDButtonView(String(localized: "编辑…"), style: .secondary, onPress: onEdit),
        ], spacing: 12)
        let fields = SlotView(), users = SlotView()
        observe {
            name.text = vpn.name
            kind.text = vpn.kind.label
            fields.show(UDDialogStack.group(Self.fields(vpn).map(Self.field), spacing: 10))
        }
        observe {
            let using = hosts.items.filter { $0.vpnID == vpn.id }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            users.show(using.isEmpty
                ? UDLabel(String(localized: "还没有主机用它。在主机表单的「前置 VPN」里选它。"), style: .note, color: UDNSColor.text3, yieldsWidth: true)
                : UDDialogStack.group(using.map(Self.hostRow), spacing: 8))
        }
        let caption = UDLabel(String(localized: "在用的主机"), style: FormParts.sectionTitle, color: UDNSColor.text3)
        let note = UDLabel(String(localized: "连这些主机时 uTerm 自己建这条 VPN，只有 uTerm 的连接走它，不改这台设备的网络设置；最后一个连接断开 30 秒后自动断开。"),
                           style: .note, color: UDNSColor.text3, yieldsWidth: true)
        let remove = UDButtonView(String(localized: "删除 VPN…"), style: .secondary, onPress: onDelete)
        fill(with: FormParts.page([header, fields, UDDialogStack.group([caption, users], spacing: 8), note,
                                   UDDialogStack.row([remove, UDDialogStack.spacer()])], spacing: 18))
    }

    private static func fields(_ vpn: VPNProfile) -> [(String, String)] {
        var fields = [(String(localized: "服务器地址"), vpn.server)]
        if vpn.kind == .ciscoIPSec {
            fields.append((String(localized: "组名"), vpn.localIdentifier.isEmpty ? String(localized: "（未填，走 Main Mode）") : vpn.localIdentifier))
        } else if !vpn.remoteIdentifier.isEmpty {
            fields.append((String(localized: "服务器标识"), vpn.remoteIdentifier))
        }
        if vpn.kind.usesUsername, !vpn.username.isEmpty { fields.append((String(localized: "用户名"), vpn.username)) }
        return fields
    }

    private static func field(_ title: String, _ value: String) -> NSView {
        let label = UDLabel(value, style: .code, yieldsWidth: true)
        label.isSelectable = true
        return UDDialogStack.group([UDLabel(title, style: .label, color: UDNSColor.text3), label], spacing: 3)
    }

    private static func hostRow(_ host: ServerProfile) -> NSView {
        let name = UDLabel(host.name, lines: 1)
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        return UDDialogStack.row([UDStatusDotView(color: UDNSColor.accentInk, diameter: 6), name,
                                  UDLabel(host.displayEndpoint, style: .metric, color: UDNSColor.text3, lines: 1, yieldsWidth: true)], spacing: 8)
    }
}
