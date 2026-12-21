import SwiftUI
import UDesignKit

/// 主机表单里「前置 VPN」打开之后的下拉：已有的 VPN，底部「新建 VPN…」。
/// 不经 VPN 就是把上面的开关关掉，下拉里不再重复一项「不经 VPN」。
struct VPNSelectorView: View {
    let vpns: [VPNProfile]
    let selectedID: UUID?
    let onPick: (UUID) -> Void
    let onCreate: () -> Void

    /// 菜单与触发器同宽。
    @State private var width: CGFloat = 320

    private var selected: VPNProfile? { vpns.first { $0.id == selectedID } }

    var body: some View {
        UDDropdown(anchor: .leading) { open in
            trigger(open: open)
        } content: {
            UDMenu(width: width, items: menuItems)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max($0, 200) }
    }

    private var menuItems: [UDMenuItem] {
        var items = vpns.map { vpn in
            UDMenuItem(key: vpn.id.uuidString, label: vpn.name, systemImage: "lock.shield",
                       active: vpn.id == selectedID) { onPick(vpn.id) }
        }
        if !items.isEmpty { items.append(.divider()) }
        items.append(UDMenuItem(key: "new-vpn", label: String(localized: "新建 VPN…"),
                                systemImage: "plus", action: onCreate))
        return items
    }

    private func trigger(open: Bool) -> some View {
        HStack(spacing: 10) {
            if let vpn = selected {
                Image(systemName: "lock.shield").font(.system(size: 12)).foregroundStyle(UD.accentInk)
                Text(vpn.name).font(.system(size: 13, weight: .medium)).foregroundStyle(UD.text)
                Text(vpn.server).font(UD.mono(11)).foregroundStyle(UD.text3).lineLimit(1).truncationMode(.middle)
            } else if selectedID != nil {
                // 引用的 VPN 被删了（或还没从 iCloud 同步过来）：连接时当作没有。
                Text("所选的 VPN 不存在").font(.system(size: 13)).foregroundStyle(UD.warning)
            } else {
                Text("选择 VPN").font(.system(size: 13)).foregroundStyle(UD.text4)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(UD.text3)
        }
        .padding(.horizontal, 10).frame(height: 32)
        .background { RoundedRectangle(cornerRadius: 7, style: .continuous).fill(UD.fillFaint) }
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(open ? UD.accentLine : .clear, lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .accessibilityLabel(Text("VPN"))
        .accessibilityValue(selected.map { Text($0.name) } ?? Text("选择 VPN"))
    }
}
