import AppKit
import SwiftUI
import UDesignKit

/// 设置 · 诊断：日志等级（与 iOS 同步）/ 打开 Console 看 uTerm 的日志（原「高级」的最后一组）。
struct DiagnosticsSettingsView: View {
    @Environment(\.preferencesStore) private var store

    var body: some View { AppKitHost { DiagnosticsSettingsPage(store: store) } }
}

private final class DiagnosticsSettingsPage: SettingsPage {
    init(store: UserDefaults) {
        super.init(title: String(localized: "诊断", comment: "设置分区"), subtitle: String(localized: "日志等级与系统日志"))
        let level = Preference(DefaultsKey.logLevel, default: LogLevel.info, store: store)
        let open = UDButtonView(String(localized: "打开控制台"), style: .secondary) {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Console.app"))
        }
        install([
            UDSettingsGroupView(title: String(localized: "日志", comment: "设置分组标题"), rows: [
                UDSettingsRowView(String(localized: "日志等级"), hint: LogLevel.settingsHint,
                                  trailing: segmented(level, LogLevel.allCases.map { ($0, $0.localizedLabel) })),
                UDSettingsListRowView(icon: .symbol("doc.text.magnifyingglass"), tint: UDNSColor.text2,
                                      title: String(localized: "显示日志"), subtitle: "com.uozi.uTerm", subtitleStyle: .monospaced,
                                      trailing: [open]),
            ], footer: String(localized: "在「控制台」的搜索栏输入 subsystem:com.uozi.uTerm，可只看 uTerm 的日志。")),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
