import SwiftUI
import UDesignKit

/// 欢迎窗口里弹出来的一页管理面板：标题、可滚动的设置分组、「完成」。「我的 Mac」页的「我的设备」
///（设备组）与「Provider」页的账户管理都用它——这两样是这台 Mac 去控制别人用的，跟着各自的页面走，
/// 不放在「设置 › 远程控制」（那一页只管别人控制这台 Mac）。
struct RemoteManageSheet<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: title).font(.system(size: 15, weight: .semibold)).foregroundStyle(UD.text)
                Spacer()
                UDButton(title: String(localized: "完成"), style: .primary) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
            Divider()
            SettingsScroll(content: content)
        }
        .frame(width: 620, height: 560)
    }
}
