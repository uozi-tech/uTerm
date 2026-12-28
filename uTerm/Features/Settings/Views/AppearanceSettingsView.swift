import AppKit
import SwiftUI
import UDesignKit

/// 设置 · 外观：主题 / 强调色 / 语言（原在「通用」里）。三项都与 iOS 同步，语言只有 mac 有入口。
struct AppearanceSettingsView: View {
    @Environment(\.preferencesStore) private var store

    var body: some View { AppKitHost { AppearanceSettingsPage(store: store) } }
}

private final class AppearanceSettingsPage: SettingsPage {
    init(store: UserDefaults) {
        super.init(title: String(localized: "外观", comment: "设置分区"), subtitle: String(localized: "主题、强调色与界面语言"))
        let theme = Preference(DefaultsKey.appearancePreference, default: AppearancePreference.system, store: store)
        let language = Preference(DefaultsKey.appLanguage, default: AppLanguage.system, store: store)
        install([
            UDSettingsGroupView(title: String(localized: "外观", comment: "设置分区"), rows: [
                UDSettingsRowView(String(localized: "主题", comment: "外观主题"),
                                  trailing: segmented(theme, AppearancePreference.allCases.map { ($0, $0.localizedLabel) })),
                UDSettingsRowView(String(localized: "强调色"), trailing: UDAccentSwatchesView.shared()),
                UDSettingsRowView(String(localized: "语言", comment: "界面语言"),
                                  trailing: picker(language, AppLanguage.allCases.map { ($0, $0.localizedLabel) }, menuWidth: 160)),
            ], footer: String(localized: "语言在重启 uTerm 后生效。")),
        ])
        // 别处改的（同步、另一扇窗口）也要写进去；没变时不写。
        var applied = language.value
        observe {
            guard language.value != applied else { return }
            applied = language.value
            applied.applyToBundleLocalization()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
