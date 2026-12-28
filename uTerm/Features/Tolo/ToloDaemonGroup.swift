import SwiftUI
import UDesignKit

/// 「设置 › 终端」里内嵌 Tolo 的后台：看得到在不在跑，能停，能从登录项里去掉。
struct ToloDaemonGroup: View {
    var daemon: ToloDaemon = .shared
    var host: ToloHost = .shared
    @AppStorage(DefaultsKey.toloStartsByItself) private var startsByItself = true
    @AppStorage(DefaultsKey.toloUsesNativeInterface) private var usesNative = false
    @State private var isAsking = false

    var body: some View {
        SettingsGroup(title: "Tolo") {
            SettingsRow(label: String(localized: "后台程序", comment: "设置分组：跑 Code 会话和 bot 的程序"), hint: daemon.failure ?? daemon.detail) {
                if daemon.isRunning || daemon.isStopping {
                    UDButton(title: daemon.isStopping ? String(localized: "正在停止…") : String(localized: "停止"), style: .secondary) {
                        Task { if await daemon.needsConfirmation() { isAsking = true } else { await daemon.stop() } }
                    }
                    .disabled(daemon.isStopping)
                } else if daemon.report.isInstalled {
                    UDButton(title: String(localized: "从登录项中移除"), style: .secondary) { Task { await daemon.stop(uninstalls: true) } }
                }
            }
            SettingsRow(label: String(localized: "打开 uTerm 时恢复定时任务"),
                        hint: String(localized: "只在 Tolo 里有启用的定时任务或连着聊天渠道时才启动后台，约占 140 MB 内存。在这里停止之后，要再打开 Tolo 才会恢复。")) {
                UDToggle($startsByItself)
            }
            if ToloNativeView.isBundled {
                SettingsRow(label: String(localized: "使用原生界面（试验）"),
                            hint: host.nativeProblem.map { String(localized: "\($0)，这次改用了网页。") } ?? String(localized: "内存占用少得多。下次打开 Tolo 的窗口时生效。没发出去的草稿留在各自的界面里，换了看不到。")) {
                    UDToggle($usesNative)
                }
            }
            if ToloSSHHosts.isOffered { ToloHostsSettings() }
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
