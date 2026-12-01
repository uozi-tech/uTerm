import SwiftUI
import UDesignKit

/// 主机表单里的「前置 VPN」下拉（同跳板机选择器的样子）：「不经 VPN」+ 已有的 VPN，底部「新建 VPN…」。
struct VPNSelectorView: View {
    let vpns: [VPNProfile]
    let selectedID: UUID?
    @Binding var open: Bool
    let onPick: (UUID?) -> Void
    let onCreate: () -> Void

    private var selected: VPNProfile? { vpns.first { $0.id == selectedID } }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 10) {
                if let vpn = selected {
                    Image(systemName: "lock.shield").font(.system(size: 12)).foregroundStyle(UD.accent)
                    Text(vpn.name).font(.system(size: 13, weight: .medium)).foregroundStyle(UD.text)
                    Text(vpn.server).font(UD.mono(11)).foregroundStyle(UD.text3).lineLimit(1).truncationMode(.middle)
                } else if selectedID != nil {
                    // 引用的 VPN 被删了（或还没从 iCloud 同步过来）：连接时当作没有。
                    Text("所选的 VPN 不存在").font(.system(size: 13)).foregroundStyle(UD.warning)
                } else {
                    Text("不经 VPN").font(.system(size: 13)).foregroundStyle(UD.text4)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(UD.text3)
                    .rotationEffect(.degrees(open ? 180 : 0))
            }
            .padding(.horizontal, 10).frame(height: 32)
            .background { RoundedRectangle(cornerRadius: 7).fill(UD.fillFaint) }
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(open ? UD.accent : .clear, lineWidth: 1) }
        }
        .buttonStyle(.udPlain)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 2) {
                        row(title: String(localized: "不经 VPN"), subtitle: nil, isSelected: selectedID == nil) { onPick(nil) }
                        ForEach(vpns) { vpn in
                            row(title: vpn.name, subtitle: vpn.summary, isSelected: vpn.id == selectedID) { onPick(vpn.id) }
                        }
                    }
                    .padding(4)
                }
                .frame(maxHeight: 240)
                Rectangle().fill(UD.border).frame(height: 1)
                Button(action: onCreate) {
                    HStack(spacing: 7) {
                        Image(systemName: "plus").font(.system(size: 10, weight: .medium))
                        Text("新建 VPN…").font(.system(size: 12))
                        Spacer()
                    }
                    .foregroundStyle(UD.text2)
                    .padding(.horizontal, 10).padding(.vertical, 9)
                }
                .buttonStyle(.udPlain)
            }
            .frame(width: 320)
            .background(UD.panelHi)
        }
    }

    private func row(title: String, subtitle: String?, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(UD.text)
                    if let subtitle {
                        Text(subtitle).font(.system(size: 11)).foregroundStyle(UD.text4).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(UD.accent)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background { RoundedRectangle(cornerRadius: 6).fill(isSelected ? UD.accentSoft : Color.clear) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
    }
}
