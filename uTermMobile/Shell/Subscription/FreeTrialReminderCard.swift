import SwiftUI

/// 主机页的一条提示：免费体验快结束了。不挡操作，能关；点「订阅」打开订阅页。
struct FreeTrialReminderCard: View {
    let daysLeft: Int
    var onSubscribe: () -> Void
    var onDismiss: () -> Void

    @Environment(\.mAccent) private var accent

    var body: some View {
        HStack(spacing: 10) {
            MIcon(name: "clock", size: 18, color: accent, weight: .semibold)
                .frame(width: HostAvatar.defaultSize, height: HostAvatar.defaultSize)
                .background(accent.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: MRadius.sm))
            VStack(alignment: .leading, spacing: 3) {
                Text("免费体验还剩 \(daysLeft) 天").font(M.sans(15, weight: .semibold)).foregroundStyle(M.text)
                Text("结束后需订阅才能连接主机。")
                    .font(M.sans(12.5)).foregroundStyle(M.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button(action: onSubscribe) {
                Text("订阅").font(M.sans(14, weight: .semibold)).foregroundStyle(accent)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(accent.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("free-trial-reminder-subscribe")
            Button(action: onDismiss) {
                MIcon(name: "x", size: 13, color: M.text3)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("关闭"))
            .accessibilityIdentifier("free-trial-reminder-dismiss")
        }
        .padding(14)
        .background(M.card)
        .clipShape(RoundedRectangle(cornerRadius: MRadius.card))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("free-trial-reminder")
    }
}
