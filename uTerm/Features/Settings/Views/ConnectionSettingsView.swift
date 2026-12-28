import AppKit
import SwiftUI
import UDesignKit

/// 设置 · 连接：SSH 握手超时 / 主机密钥校验 / SFTP 并发上传数（原「高级」的前两组）。
/// 三项都与 iOS 同步，iOS 在 设置 › 连接 里用预设档改同一组键。
///
/// 砍掉的设计稿项：keepalive 与 SSH 压缩（当时的 SSH 栈不支持；现在 USSHCore 有 keepalive，App 仍用自己的看门狗）。
struct ConnectionSettingsView: View {
    @Environment(\.preferencesStore) private var store

    var body: some View { AppKitHost { ConnectionSettingsPage(store: store) } }
}

private final class ConnectionSettingsPage: SettingsPage {
    init(store: UserDefaults) {
        super.init(title: String(localized: "settings.connection", defaultValue: "连接", comment: "设置分区：SSH 连接（名词）"),
                   subtitle: String(localized: "SSH 握手与文件传输"))
        let timeout = Preference(DefaultsKey.sshConnectTimeout, default: ConnectionPresentation.defaultTimeout, store: store)
        let policy = Preference(DefaultsKey.sshHostKeyPolicy, default: SSHHostKeyPolicy.ask, store: store)
        let transfers = Preference(DefaultsKey.sftpMaxConcurrentTransfers, default: ConnectionPresentation.defaultSFTPConcurrency, store: store)
        let ssh = UDSettingsGroupView(title: String(localized: "SSH 连接"), rows: [
            UDSettingsRowView(String(localized: "连接超时"),
                              trailing: number(timeout, in: 1...Int.max, width: 72,
                                               suffix: String(localized: "秒", comment: "数值输入框后的单位：秒"))),
            UDSettingsRowView(String(localized: "主机密钥校验"),
                              trailing: picker(policy, SSHHostKeyPolicy.allCases.map { ($0, $0.localizedLabel) })),
        ])
        observe { [weak ssh] in ssh?.footer = policy.value.settingsHint }
        install([
            ssh,
            UDSettingsGroupView(title: String(localized: "文件传输"), rows: [
                UDSettingsRowView(String(localized: "同时传输数"),
                                  trailing: number(transfers, in: 1...64, width: 72,
                                                   suffix: String(localized: "个文件", comment: "数值输入框后的单位"))),
            ], footer: String(localized: "上传与下载合计的文件数，超出的排队等待。")),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
