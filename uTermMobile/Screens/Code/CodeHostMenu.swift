import SwiftData
import SwiftUI
import UIKit

/// Code 页打开一台还没开着的设备，由 `CodeScreen` 接上。放进环境的是类（按身份比较），换了闭包不让读它的视图跟着重算
///（同 `CodeExpandListAction`）。
@MainActor
final class CodeHostSwitcher {
    var openMac: (RemoteMacDirectory.Mac) -> Void = { _ in }
    var openHost: (ServerProfile) -> Void = { _ in }
}

extension EnvironmentValues {
    /// 列表与详情并排时没有导航栏，切换主机的下拉菜单放在列表顶上那一行：列表据此画它。nil = 在导航栏里。
    @Entry var codeHostSwitcher: CodeHostSwitcher? = nil
}

/// Code 页切换主机的下拉菜单：已开的主机（当前那台打勾）、没开的 Mac 与主机（点了就打开）、「关闭这台主机」。
struct CodeHostMenu: View {
    let active: ClaudeHistoryTab
    let switcher: CodeHostSwitcher
    @Environment(MobileWorkspace.self) private var workspace
    @Environment(RemoteMacDirectory.self) private var remoteMacs: RemoteMacDirectory?
    @Environment(\.modelContext) private var context

    var body: some View {
        MLazyMenu(title: String(localized: "切换主机"), value: active.displayHostName, items: items) {
            HStack(spacing: 5) {
                Text(verbatim: active.displayHostName)
                    .font(M.sans(16, weight: .semibold, upTo: M.barTextLimit))
                    .foregroundStyle(M.text)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(M.text3)
            }
            .frame(minHeight: M.minTarget)
            .contentShape(Rectangle())
        }
    }

    /// 点开时才调（`MLazyMenu`）。
    private func items() -> [UIMenuElement] {
        let opened = workspace.codes.map { code in
            let symbol = code.id == active.id ? "checkmark" : MGlyph.symbol(code.remoteMac != nil ? "mac" : "server")
            return UIAction(title: code.displayHostName, image: UIImage(systemName: symbol)) { _ in
                workspace.activateCode(code.id)
            }
        }
        let close = UIAction(title: String(localized: "关闭这台主机"), image: UIImage(systemName: MGlyph.symbol("x")),
                             attributes: .destructive) { _ in workspace.closeCodeByUser(active.id) }
        let choices = CodeDeviceChoices(hosts: CodeDeviceChoices.hosts(in: context), directory: remoteMacs, opened: workspace.codes)
        return [UIMenu(options: .displayInline, children: opened)]
            + choices.menuElements(openMac: switcher.openMac, openHost: switcher.openHost)
            + [UIMenu(options: .displayInline, children: [close])]
    }
}

/// 放在页面左上角的 `CodeHostMenu`：高度同右边详情的标题行，左边让开屏幕圆角（Duo 展开横屏）。
struct CodeHostRow: View {
    let tab: ClaudeHistoryTab
    let switcher: CodeHostSwitcher
    @Environment(\.mChrome) private var chrome

    var body: some View {
        CodeHostMenu(active: tab, switcher: switcher)
            .padding(.leading, max(chrome.topLeadingCornerInset, 14))
            .frame(minHeight: 52)
    }
}
