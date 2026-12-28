import AppKit
import Foundation
import UPaneGroups

/// bot 窗口的模型：一个 `.bots` 角色的 `TerminalWindowModel`，只用本机那一边，里面只有一个 bot 窗格（`CodeTabModel`）。
/// 没有标签条、没有终端、不分屏；bot 打开的文件在右侧面板里（`CodePanelModel`）。
extension TerminalWindowModel {
    /// bot 窗格的 id；终端窗口里没有。
    var botPaneID: UUID? {
        role == .bots ? local.tabs.panes.first { $0.payload.codeTab != nil }?.id : nil
    }

    /// bot 窗格里的模型。
    var bots: CodeTabModel? { botPaneID.flatMap { local.tabs.pane($0)?.payload.codeTab } }

    /// 开出（已经有就切到）bot 窗格。
    @discardableResult
    func openBots() -> CodeTabModel? {
        guard role == .bots else { return nil }
        local.openCodeTab()
        if let pane = botPaneID, let tab = local.tabs.tabID(ofPane: pane) { strip.activeID = tab }
        return bots
    }

    /// 选中一个 bot（⌥⌘K、bot 的通知）。`botID` 为 nil 时只开出窗格。
    func showBot(_ botID: UUID?) {
        guard let bots = openBots(), let botID else { return }
        bots.selectBot(botID)
    }

    /// bot 窗口的 ⌘W：焦点在右侧面板里时只关标签（「会话」关不掉，什么也不做）；在旁边的文件格上时关那一格；否则关窗口
    ///（`closeWindow` 走 `performClose`）。
    func handleBotCloseShortcut(window: NSWindow?, closeWindow: @escaping () -> Void) {
        if let bots, let pane = botPaneID, let scope = bots.panelScope, let item = bots.shownPanelItem, bots.panel.isFocused() {
            if item.isClosable { Optional(local.panelFileHost(for: bots, codePane: pane)).close(item, in: bots, scope: scope) }
            return
        }
        if let active = local.active, active.fileBuffer != nil { return local.requestClose(active.id, window: window) }
        closeWindow()
    }
}
