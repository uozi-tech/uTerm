import UDesignKit
import SwiftUI

/// 设置 · 连接：SSH 握手超时 / 主机密钥校验 / SFTP 并发上传数（原「高级」的前两组）。
/// 三项都与 iOS 同步，iOS 在 设置 › 连接 里用预设档改同一组键。
///
/// 砍掉的设计稿项：keepalive 与 SSH 压缩（当时的 SSH 栈不支持；现在 USSHCore 有 keepalive，App 仍用自己的看门狗）。
struct ConnectionSettingsView: View {
    @AppStorage(DefaultsKey.sshConnectTimeout) private var connectTimeout: Int = ConnectionPresentation.defaultTimeout
    @AppStorage(DefaultsKey.sshHostKeyPolicy)  private var hostKeyPolicyRaw: String = SSHHostKeyPolicy.ask.rawValue
    @AppStorage(DefaultsKey.sftpMaxConcurrentTransfers)
    private var maxConcurrentUploads: Int = ConnectionPresentation.defaultSFTPConcurrency

    private var hostKeyPolicyBinding: Binding<SSHHostKeyPolicy> {
        $hostKeyPolicyRaw.rawValue(SSHHostKeyPolicy.self, default: .ask)
    }

    var body: some View {
        SettingsScroll {
            SettingsPageHeader(title: String(localized: "settings.connection", defaultValue: "连接", comment: "设置分区：SSH 连接（名词）"), subtitle: String(localized: "SSH 握手与文件传输"))

            SettingsGroup(title: String(localized: "SSH 连接"), footer: hostKeyPolicyBinding.wrappedValue.settingsHint) {
                SettingsRow(label: String(localized: "连接超时")) {
                    SettingsNumberField(value: $connectTimeout, width: 72, minValue: 1, suffix: String(localized: "秒", comment: "数值输入框后的单位：秒"))
                }
                SettingsRow(label: String(localized: "主机密钥校验")) {
                    SettingsPicker(selection: hostKeyPolicyBinding,
                                   options: SSHHostKeyPolicy.allCases.map { ($0, $0.localizedLabel) })
                }
            }

            SettingsGroup(title: String(localized: "文件传输"),
                          footer: String(localized: "上传与下载合计的文件数，超出的排队等待。")) {
                SettingsRow(label: String(localized: "同时传输数")) {
                    SettingsNumberField(value: $maxConcurrentUploads,
                                        width: 72, minValue: 1, maxValue: 64, suffix: String(localized: "个文件", comment: "数值输入框后的单位"))
                }
            }
        }
    }
}
