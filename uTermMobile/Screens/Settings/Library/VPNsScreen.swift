import SwiftData
import SwiftUI

/// 设置 › 连接 › VPN：前置 VPN 的列表。点一行编辑，右上角新建；主机在表单的「前置 VPN」里选用。
struct VPNsScreen: View {
    @Environment(\.mAccent) private var accent
    @Query(sort: [SortDescriptor(\VPNProfile.sortOrder), SortDescriptor(\VPNProfile.createdAt)])
    private var vpns: [VPNProfile]
    @Query private var hosts: [ServerProfile]
    @State private var editing: VPNProfile?
    @State private var creating = false

    var body: some View {
        Group {
            if vpns.isEmpty {
                MEmptyState(icon: "vpn", title: String(localized: "还没有 VPN"),
                            message: String(localized: "有的主机只能经公司或机房的 IPSec VPN 连到。在这里加上 VPN，再在主机表单的「前置 VPN」里选它：连接时 uTerm 自己建隧道，不用先打开系统的 VPN。"),
                            actionTitle: String(localized: "新建 VPN"), action: { creating = true })
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        MInsetGroup {
                            ForEach(Array(vpns.enumerated()), id: \.element.id) { index, vpn in
                                MInsetRow(icon: "vpn", label: vpn.name,
                                          sub: subtitle(for: vpn), chevron: true,
                                          last: index == vpns.count - 1,
                                          onTap: { editing = vpn })
                            }
                        }
                        Text("连这些 VPN 后面的主机时 uTerm 自己建隧道，只有 uTerm 的连接走它，不改这台设备的网络设置；最后一个连接断开 30 秒后自动断开。")
                            .font(M.sans(12)).foregroundStyle(M.text4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 22).padding(.top, 2)
                    }
                    .padding(.top, 12)
                    .mReadableColumn()
                }
            }
        }
        .background(M.canvas)
        .navigationTitle("VPN")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { creating = true } label: { MIcon(name: "plus", size: 18, color: accent) }
                    .accessibilityLabel("新建 VPN")
            }
        }
        .sheet(isPresented: $creating) { VPNFormSheet(vpn: nil).mSheetContentMargins() }
        .sheet(item: $editing) { vpn in VPNFormSheet(vpn: vpn).mSheetContentMargins() }
    }

    private func subtitle(for vpn: VPNProfile) -> String {
        let count = hosts.count { $0.vpnID == vpn.id }
        guard count > 0 else { return vpn.summary }
        return String(localized: "\(vpn.summary) · \(count) 台主机")
    }
}
