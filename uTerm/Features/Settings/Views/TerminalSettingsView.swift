import AppKit
import SwiftUI
import UDesignKit

/// 设置 · 终端 tab。Spec 03 实现，后简化：终端/编辑器字体（系统等宽）与配色已不可
/// 自定义（VS Code 家族随外观），本页只保留 光标 / 历史 /
/// 选中即复制 + 预览。
///
/// 这几个键都是 live-update：`TerminalSurfacePage` 观察同名 key
/// 触发 updateNSView 重新应用（`GhosttyTerminalBridge.apply(settings:)`）。
struct TerminalSettingsView: View {
    @Environment(\.preferencesStore) private var store

    var body: some View { AppKitHost { TerminalSettingsPage(store: store) } }
}

private final class TerminalSettingsPage: SettingsPage {
    init(store: UserDefaults) {
        super.init(title: String(localized: "终端", comment: "设置分区"), subtitle: String(localized: "光标、回滚缓冲与退出时的行为"))
        let shape = Preference(DefaultsKey.terminalCursorShape, default: TerminalCursorShape.block, store: store)
        let quit = Preference(TerminalQuitPolicy.behaviorKey, default: TerminalQuitPolicy.Behavior.ask, store: store)
        let shownChoice: @MainActor () -> TerminalQuitPolicy.Behavior = { quit.value == .end ? .endAll : quit.value }
        // 旧版存的「全部结束」显示成同一项。
        let quitChoice = UDSegmentedView(selection: shownChoice(), options: [
            (.ask, String(localized: "询问")), (.keep, String(localized: "保留")), (.endAll, String(localized: "全部结束")),
        ]) { quit.value = $0 }
        observe { [weak quitChoice] in quitChoice?.selection = shownChoice() }
        let preview = NSView()
        preview.fill(with: TerminalPreviewView(), insets: NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10))
        install([
            UDSettingsGroupView(title: String(localized: "预览", comment: "设置分组：终端外观预览"), rows: [preview]),
            UDSettingsGroupView(title: String(localized: "光标", comment: "设置分组：终端光标"), rows: [
                UDSettingsRowView(String(localized: "形状", comment: "光标形状"),
                                  trailing: segmented(shape, TerminalCursorShape.allCases.map { ($0, $0.localizedLabel) })),
                UDSettingsRowView(String(localized: "闪烁", comment: "光标闪烁"),
                                  trailing: toggle(Preference(DefaultsKey.terminalCursorBlink, default: false, store: store))),
            ]),
            UDSettingsGroupView(title: String(localized: "行为", comment: "设置分组：终端行为"), rows: [
                UDSettingsRowView(String(localized: "历史行数", comment: "终端回滚缓冲区行数"),
                                  trailing: number(Preference(DefaultsKey.terminalScrollback, default: 3_000, store: store),
                                                   in: 0...Int.max, width: 96, suffix: String(localized: "行"))),
                UDSettingsRowView(String(localized: "选中即拷贝"),
                                  trailing: toggle(Preference(DefaultsKey.terminalCopyOnSelect, default: false, store: store))),
            ]),
            UDSettingsGroupView(title: String(localized: "退出与重启"), rows: [
                UDSettingsRowView(String(localized: "退出 uTerm 时"), trailing: quitChoice),
                UDSettingsRowView(String(localized: "重启时保持本机终端的局域网连接"),
                                  hint: String(localized: "需要系统再授权一次，对新开的本机终端生效。"),
                                  trailing: toggle(Preference(LocalShellNetworkPolicy.key, default: false, store: store))),
            ] + (TerminalKeeperPreference.isOn() ? [HeldTerminalsRow()] : []),
                                footer: String(localized: "选择「保留」时，终端里的程序、Code 会话和 bot 继续运行，下次打开 uTerm 时恢复。")),
            AgentdDaemonGroup(),
        ] + (ToloHost.isBundled ? [ToloDaemonGroup(store: store)] : []))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
