import SwiftData
import SwiftUI
import UDesignKit

/// 欢迎窗口里的「VPN」：前置 VPN 的列表与详情（同「我的 Mac」：左列表、右详情）。
/// 主机在表单的「前置 VPN」里选用这里的 VPN；连那台主机时 uTerm 自己建隧道，最后一个连接断开 30 秒后自动断开。
struct VPNPane: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: [SortDescriptor(\VPNProfile.sortOrder), SortDescriptor(\VPNProfile.createdAt)])
    private var vpns: [VPNProfile]
    @Query private var hosts: [ServerProfile]

    @State private var selectedID: UUID?
    @State private var formRoute: FormRoute?
    @State private var deleting: VPNProfile?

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

    private var selected: VPNProfile? { vpns.first { $0.id == selectedID } }

    var body: some View {
        Group {
            if vpns.isEmpty {
                VPNEmptyState { formRoute = .new }
            } else {
                HStack(spacing: 0) {
                    listColumn
                        .frame(width: 300)
                        .overlay(alignment: .trailing) { Rectangle().fill(UD.border).frame(width: 1) }
                    if let selected {
                        VPNDetailPanel(vpn: selected, hosts: hostsUsing(selected),
                                       onEdit: { formRoute = .edit(selected) },
                                       onDelete: { deleting = selected })
                            .id(selected.id)
                    } else {
                        Spacer()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(UD.panel)
        .onAppear(perform: selectFirstIfNeeded)
        .onChange(of: vpns.map(\.id)) { _, _ in selectFirstIfNeeded() }
        .sheet(item: $formRoute) { route in
            switch route {
            case .new: VPNFormView(editing: nil)
            case .edit(let vpn): VPNFormView(editing: vpn)
            }
        }
        .alert(deleteTitle, item: $deleting) { vpn in
            Button("删除", role: .destructive) { VPNProfileStore(context: modelContext).delete(vpn) }
            Button("取消", role: .cancel) {}
        } message: { vpn in
            Text(deleteMessage(for: vpn))
        }
    }

    private var deleteTitle: String {
        String(localized: "删除 VPN「\(deleting?.name ?? "")」？")
    }

    private func deleteMessage(for vpn: VPNProfile) -> String {
        let count = hostsUsing(vpn).count
        guard count > 0 else { return String(localized: "它的密钥和证书会从钥匙串里一并删掉。") }
        return String(localized: "有 \(count) 台主机用它做前置 VPN，删掉后这些主机改为直接连接。它的密钥和证书会从钥匙串里一并删掉。")
    }

    private func hostsUsing(_ vpn: VPNProfile) -> [ServerProfile] {
        hosts.filter { $0.vpnID == vpn.id }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func selectFirstIfNeeded() {
        if let selectedID, vpns.contains(where: { $0.id == selectedID }) { return }
        selectedID = vpns.first?.id
    }

    // MARK: 左列表

    private var listColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("VPN")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(UD.text4)
                    .tracking(0.3)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                UDIconButton(systemImage: "plus") { formRoute = .new }
                    .help(Text("新建 VPN"))
                    .accessibilityLabel(Text("新建 VPN"))
            }
            .padding(.leading, ServerRowLayout.contentPadding)
            .padding(.trailing, 16)
            .frame(height: 44)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(vpns) { vpn in
                        VPNRow(vpn: vpn, hostCount: hostsUsing(vpn).count, isSelected: selectedID == vpn.id,
                               onSelect: { selectedID = vpn.id },
                               onOpen: {
                                   selectedID = vpn.id
                                   formRoute = .edit(vpn)
                               })
                            .contextMenu {
                                Button("编辑…") { formRoute = .edit(vpn) }
                                Divider()
                                Button("删除…", role: .destructive) { deleting = vpn }
                            }
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .frame(maxHeight: .infinity)
    }
}

// MARK: - 列表行

private struct VPNRow: View {
    let vpn: VPNProfile
    let hostCount: Int
    let isSelected: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield")
                .font(.system(size: 15))
                .foregroundStyle(UD.accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(vpn.name).font(.system(size: 13, weight: .medium)).foregroundStyle(UD.text).lineLimit(1)
                Text(vpn.summary).font(.system(size: 11.5)).foregroundStyle(UD.text3).lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if hostCount > 0 {
                Text(String(hostCount))
                    .font(.system(size: 11)).foregroundStyle(UD.text4)
                    .help(Text("\(hostCount) 台主机在用"))
            }
        }
        .padding(.horizontal, ServerRowLayout.contentPadding)
        .frame(height: 48)
        .background(isSelected ? UD.rowSelected : (hovering ? UD.rowHover : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        // 单击选中、双击编辑：只挂一个单击手势读 clickCount（双击手势会让单击等消歧）。
        .onTapGesture {
            if NSApp.currentEvent?.clickCount == 2 { onOpen() } else { onSelect() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
}

// MARK: - 详情

private struct VPNDetailPanel: View {
    let vpn: VPNProfile
    let hosts: [ServerProfile]
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(UD.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(vpn.name).font(.system(size: 17, weight: .semibold)).foregroundStyle(UD.text)
                        Text(vpn.kind.label).font(.system(size: 12)).foregroundStyle(UD.text3)
                    }
                    Spacer()
                    UDButton(title: String(localized: "编辑…"), style: .secondary, action: onEdit)
                }
                VStack(alignment: .leading, spacing: 10) {
                    field(String(localized: "服务器地址"), vpn.server, mono: true)
                    if vpn.kind == .ciscoIPSec {
                        field(String(localized: "组名"), vpn.localIdentifier.isEmpty ? String(localized: "（未填，走 Main Mode）")
                                                                                     : vpn.localIdentifier, mono: true)
                    } else if !vpn.remoteIdentifier.isEmpty {
                        field(String(localized: "服务器标识"), vpn.remoteIdentifier, mono: true)
                    }
                    if vpn.kind.usesUsername, !vpn.username.isEmpty {
                        field(String(localized: "用户名"), vpn.username, mono: true)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("在用的主机").font(.system(size: 11, weight: .medium)).foregroundStyle(UD.text4)
                    if hosts.isEmpty {
                        Text("还没有主机用它。在主机表单的「前置 VPN」里选它。")
                            .font(.system(size: 12)).foregroundStyle(UD.text3)
                    } else {
                        ForEach(hosts) { host in
                            HStack(spacing: 8) {
                                Circle().fill(UD.accent).frame(width: 6, height: 6)
                                Text(host.name).font(.system(size: 12.5)).foregroundStyle(UD.text)
                                Text(host.displayEndpoint).font(UD.mono(11)).foregroundStyle(UD.text4).lineLimit(1)
                            }
                        }
                    }
                }
                Text("连这些主机时 uTerm 自己建这条 VPN，只有 uTerm 的连接走它，不改这台设备的网络设置；最后一个连接断开 30 秒后自动断开。")
                    .font(.system(size: 11.5)).foregroundStyle(UD.text4)
                    .fixedSize(horizontal: false, vertical: true)
                UDButton(title: String(localized: "删除 VPN…"), style: .secondary, action: onDelete)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func field(_ label: String, _ value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 11)).foregroundStyle(UD.text4)
            Text(value).font(mono ? UD.mono(12.5) : .system(size: 12.5)).foregroundStyle(UD.text)
                .textSelection(.enabled)
        }
    }
}

// MARK: - 空态

private struct VPNEmptyState: View {
    let onNew: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "lock.shield")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(UD.text4)
            Text("还没有 VPN")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(UD.text)
                .padding(.top, 16)
            Text("有的主机只能经公司或机房的 IPSec VPN 连到。在这里加上 VPN，再在主机表单的「前置 VPN」里选它：连接时 uTerm 自己建隧道，不用先打开系统的 VPN。")
                .font(.system(size: 12.5))
                .foregroundStyle(UD.text3)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(maxWidth: 400)
                .padding(.top, 8)
            Text("支持 IKEv2（共享密钥、用户名密码、证书）与 Cisco IPSec。")
                .font(.system(size: 12))
                .foregroundStyle(UD.text4)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
                .padding(.top, 10)
            UDButton(title: String(localized: "新建 VPN…"), style: .primary, systemImage: "plus", action: onNew)
                .padding(.top, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}
