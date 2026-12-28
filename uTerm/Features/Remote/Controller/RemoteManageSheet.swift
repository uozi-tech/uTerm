import AppKit
import UDesignKit

/// 欢迎窗口里弹出来的一页管理面板：标题、可滚动的设置分组、「完成」。「我的 Mac」页的「我的设备」
///（设备组）与「Provider」页的账户管理都用它——这两样是这台 Mac 去控制别人用的，跟着各自的页面走，
/// 不放在「设置 › 远程控制」（那一页只管别人控制这台 Mac）。
final class RemoteManageSheet: SheetPage {
    init(title: String, content: NSView) {
        super.init(width: 620)
        let header = NSView().pinned(height: 56)
        header.fill(with: UDDialogStack.row([Self.title(title), UDDialogStack.spacer(), defaultButton(String(localized: "完成"))], spacing: 8),
                    insets: NSEdgeInsets(top: 0, left: 22, bottom: 0, right: 22))
        let page = UDSettingsPageView(sections: [content])
        page.setContentHuggingPriority(.init(1), for: .vertical)
        fill(with: UDDialogStack.group([header, FillView.hairline(), page], spacing: 0))
        _ = pinned(height: 560)
    }
}
