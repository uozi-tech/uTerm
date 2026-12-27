import AppKit
import SwiftUI
import UDesignKit

/// 设置 · 通用：
/// - 启动：启动行为 + 恢复终端会话（spec 02）
/// - 更新：自动检查更新 + 立即检查（spec 07 in-app；EdDSA + appcast 待 07b）
///
/// 主题 / 强调色 / 语言在「外观」（`AppearanceSettingsView`），应用锁在「安全」（`SecuritySettingsView`）。
struct GeneralSettingsView: View {
    @Environment(AppUpdater.self) private var updater
    @Environment(\.preferencesStore) private var store

    var body: some View { AppKitHost { GeneralSettingsPage(updater: updater, store: store) } }
}

private final class GeneralSettingsPage: SettingsPage {
    init(updater: AppUpdater, store: UserDefaults) {
        super.init(title: String(localized: "通用", comment: "设置分区"),
                   subtitle: updater.isAvailable ? String(localized: "启动、文件与更新") : String(localized: "启动与文件"))
        let startup = Preference(DefaultsKey.startupBehavior, default: StartupBehavior.welcome, store: store)
        var sections: [NSView] = [
            UDSettingsGroupView(title: String(localized: "启动", comment: "设置分组：App 启动行为"), rows: [
                UDSettingsRowView(String(localized: "启动时", comment: "设置项：App 启动时显示什么"),
                                  trailing: segmented(startup, StartupBehavior.allCases.map { ($0, $0.localizedLabel) })),
                UDSettingsRowView(String(localized: "恢复终端会话"), hint: String(localized: "恢复上次的标签页与分屏布局"),
                                  trailing: toggle(Preference(DefaultsKey.restoreTerminalSession, default: true, store: store))),
            ]),
            UDSettingsGroupView(title: String(localized: "文件", comment: "设置分组：远程文件的编辑"), rows: [
                UDSettingsRowView(String(localized: "自动保存", comment: "设置项：编辑远程文件后自动写回主机"),
                                  hint: String(localized: "停止输入一秒后写回主机。文件已被别处修改时不覆盖。"),
                                  trailing: toggle(Preference(DefaultsKey.editorAutoSave, default: true, store: store))),
            ]),
        ]
        // 没配更新源的构建（公开仓库默认如此）没有这一组。
        if updater.isAvailable { sections.append(updateGroup(updater)) }
        install(sections)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func updateGroup(_ updater: AppUpdater) -> NSView {
        let check = UDButtonView(String(localized: "检查更新"), style: .secondary) { updater.checkForUpdates() }
        observe { [weak check] in check?.isEnabled = updater.canCheckForUpdates }
        let lastCheck = updater.lastUpdateCheckDate.map { String(localized: "上次检查：\(UFormat.relative($0))") }
        return UDSettingsGroupView(title: String(localized: "更新", comment: "设置分组：App 更新"), rows: [
            UDSettingsRowView(String(localized: "自动检查更新"),
                              trailing: toggle(get: { updater.automaticallyChecksForUpdates },
                                               set: { updater.automaticallyChecksForUpdates = $0 })),
            UDSettingsListRowView(icon: .symbol("arrow.down.circle"), tint: UDNSColor.accentInk,
                                  title: "uTerm \(AppUpdater.currentVersionString)",
                                  subtitle: lastCheck ?? String(localized: "从未检查更新"), trailing: [check]),
        ])
    }
}
