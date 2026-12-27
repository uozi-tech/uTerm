import SwiftUI
import UDesignKit

/// 「设置 › 终端」里内嵌 Tolo 的后台：看得到在不在跑，能停，能从登录项里去掉。
struct ToloDaemonGroup: View {
    var daemon: ToloDaemon = .shared
    @State private var isAsking = false

    var body: some View {
        SettingsGroup(title: "Tolo") {
            SettingsRow(label: String(localized: "后台程序", comment: "设置分组：跑 Code 会话和 bot 的程序"), hint: daemon.failure ?? daemon.detail) {
                if daemon.status != nil || daemon.isStopping {
                    UDButton(title: daemon.isStopping ? String(localized: "正在停止…") : String(localized: "停止"), style: .secondary) {
                        Task { if await daemon.needsConfirmation() { isAsking = true } else { await daemon.stop() } }
                    }
                    .disabled(daemon.isStopping)
                } else if daemon.isInstalled {
                    UDButton(title: String(localized: "从登录项中移除"), style: .secondary) { Task { await daemon.stop(uninstalls: true) } }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                await daemon.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .confirmationDialog(String(localized: "停止后台程序？"), isPresented: $isAsking) {
            Button(String(localized: "停止"), role: .destructive) { Task { await daemon.stop() } }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: { Text(verbatim: daemon.warning) }
    }
}
