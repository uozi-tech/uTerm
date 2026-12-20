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
    @Environment(TerminalActivityCenter.self) private var activityCenter: TerminalActivityCenter?
    @Environment(RemoteMacDirectory.self) private var remoteMacs: RemoteMacDirectory?
    @Environment(\.modelContext) private var context
    /// 「关闭这台主机」前的确认（里面有在这边起的会话还在跑）。
    @State private var closeFlow = MTabCloseFlow()
    /// 菜单里点了「离开后继续运行」，系统没让。
    @State private var keepAliveRefused = false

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
        .terminalKeepAliveRefusedAlert(isPresented: $keepAliveRefused)
        // 挂在按钮上：宽屏下确认框从这里弹出。
        .modifier(TabCloseDialog(tabID: active.id, prompt: $closeFlow.pending, busyActionTitle: "关闭这台主机") { _ in
            workspace.closeCodeByUser(active.id)
        })
    }

    /// 点开时才调（`MLazyMenu`）。
    private func items() -> [UIMenuElement] {
        let opened = workspace.codes.map { code in
            let symbol = code.id == active.id ? "checkmark" : MGlyph.symbol(code.remoteMac != nil ? "mac" : "server")
            return UIAction(title: code.displayHostName, image: UIImage(systemName: symbol)) { _ in
                workspace.activateCode(code.id)
            }
        }
        // 同工作区标签条长按菜单里那一项（同一份逻辑）：这台主机里有会话在跑才给。
        let keepAlive = TerminalKeepAliveMenuItem.elements(activityCenter?.keepAlive, hasTerminals: active.offersKeepAlive,
                                                           onRefused: { keepAliveRefused = true })
        let close = UIAction(title: String(localized: "关闭这台主机"), image: UIImage(systemName: MGlyph.symbol("x")),
                             attributes: .destructive) { _ in requestClose() }
        let choices = CodeDeviceChoices(hosts: CodeDeviceChoices.hosts(in: context), directory: remoteMacs, opened: workspace.codes)
        return [UIMenu(options: .displayInline, children: opened)]
            + choices.menuElements(openMac: switcher.openMac, openHost: switcher.openHost)
            + [UIMenu(options: .displayInline, children: keepAlive + [close])]
    }

    /// 里面有在这边起的会话还在跑就先问（同关终端标签页），镜像那台 Mac 的不问（关掉只断开镜像）。
    private func requestClose() {
        closeFlow.request(code: active) { id in workspace.closeCodeByUser(id) }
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
