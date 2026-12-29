import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// 设置 · 安全：启动时验证身份（原在「通用」），以及 SSH 密钥 / 主机分组 / 已知主机指纹三个管理窗口的入口。
///
/// 应用锁开关与 iOS 同走 `AppLockToggleModel`：开启前先验证一次（Touch ID 或登录密码），关闭直接生效。
struct SecuritySettingsView: View {
    @Environment(\.modelContext) private var context

    var body: some View { AppKitHost { SecuritySettingsPage(context: context) } }
}

private final class SecuritySettingsPage: SettingsPage {
    private let context: ModelContext
    private let appLock = AppLockToggleModel()
    private let group = UDSettingsGroupView(title: String(localized: "密钥、分组与指纹"), rows: [],
                                            footer: String(localized: "删除主机指纹后，下次连接需重新确认。"))
    private var counts: LibraryCounts?

    init(context: ModelContext) {
        self.context = context
        super.init(title: String(localized: "安全", comment: "设置分区"), subtitle: String(localized: "应用锁与密钥"))
        let appLock = self.appLock
        install([
            UDSettingsGroupView(title: String(localized: "应用锁", comment: "设置分组：应用锁"), rows: [
                UDSettingsRowView(String(localized: "启动时验证身份"),
                                  trailing: toggle(get: { appLock.isOnSwitch }, set: { appLock.isOnSwitch = $0 })),
            ], footer: String(localized: "启动 uTerm 时要求触控 ID 或登录密码。")),
            group,
        ])
        refreshCounts()
        observe({ appLock.unavailableAlert }, apply: { [weak self] shown in if shown { self?.explainUnavailable() } })
        // 授权引导里也有这个开关。
        on(NSWindow.didBecomeKeyNotification) { appLock.reload() }
        // 本机每次保存后重取；后台上下文（局域网覆盖）也会发。
        on(ModelContext.didSave) { [weak self] in self?.refreshCounts() }
        // iCloud 导入不经 `ModelContext`。
        on(.NSPersistentStoreRemoteChange) { [weak self] in self?.refreshCounts() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 条数走 `fetchCount`，不物化对象（见 `LibraryCounts`）。
    private func refreshCounts() {
        let latest = LibraryCounts.fetch(in: context)
        guard latest != counts else { return }
        counts = latest
        group.setRows([
            entry("key.fill", UDNSColor.warning, String(localized: "SSH 密钥"), String(localized: "\(latest.keys) 个密钥"), window: "keys"),
            entry("tag.fill", UDNSColor.accentInk, String(localized: "主机分组"), String(localized: "\(latest.groups) 个分组"), window: "groups"),
            entry("checkmark.shield.fill", UDNSColor.success, String(localized: "已知主机指纹"),
                  String(localized: "\(latest.knownHosts) 台已信任的主机"), window: "known-hosts"),
        ])
    }

    private func entry(_ symbol: String, _ tint: NSColor, _ title: String, _ subtitle: String, window: String) -> NSView {
        let open = UDButtonView(String(localized: "打开…", comment: "打开对应管理窗口的按钮"), style: .secondary) { AppWindowOpener()(id: window) }
        return UDSettingsListRowView(icon: .symbol(symbol), tint: tint, title: title, subtitle: subtitle, trailing: [open])
    }

    private func explainUnavailable() {
        explain(AppLockToggleModel.unavailableTitle, AppLockToggleModel.unavailableMessage)
        appLock.unavailableAlert = false
    }
}
