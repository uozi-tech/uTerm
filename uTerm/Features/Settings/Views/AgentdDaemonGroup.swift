import SwiftUI
import UDesignKit

/// 「设置 › 终端」里的后台程序：Code 会话和 bot 由它跑，关掉 uTerm 也在。看得到它在不在跑，也能停。
struct AgentdDaemonGroup: View {
    var daemon: AgentdDaemon = .shared
    var stopBots: @MainActor () -> Void = { BotRuntime.shared.stopAll() }
    @State private var confirms = false

    var body: some View {
        SettingsGroup(title: String(localized: "后台程序", comment: "设置分组：跑 Code 会话和 bot 的程序"),
                      footer: String(localized: "退出 uTerm 后它继续工作，空闲 10 分钟后自己退出。电脑重启后，打开 uTerm 才会再运行。")) {
            SettingsRow(label: String(localized: "Code 会话与 bot"), hint: daemon.failure ?? detail) {
                if daemon.status != nil {
                    UDButton(title: daemon.isStopping ? String(localized: "正在停止…") : String(localized: "停止", comment: "停下后台程序的按钮"), style: .secondary) {
                        if daemon.host.ongoing > 0 { confirms = true } else { stop() }
                    }
                    .disabled(daemon.isStopping)
                } else if daemon.isInstalled {
                    UDButton(title: String(localized: "从登录项中移除"), style: .secondary) { Task { await daemon.stop(uninstalls: true) } }
                        .disabled(daemon.isStopping)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                await daemon.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .confirmationDialog(String(localized: "停止后台程序？"), isPresented: $confirms) {
            Button(String(localized: "全部停止"), role: .destructive) { stop() }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text("正在做的会中断，包括后台命令和派出的任务。会话记录都留着；bot 要手动启动。")
        }
    }

    private var detail: String {
        guard let status = daemon.status else { return String(localized: "没有在运行", comment: "后台程序的状态") }
        let count = daemon.host.ongoing
        let state = count == 0 ? String(localized: "正在运行，空闲", comment: "后台程序的状态") : String(localized: "正在运行，\(count) 个会话在工作", comment: "后台程序的状态")
        guard !status.isDetached else { return state }
        return state + "\n" + String(localized: "强制退出 uTerm 会连它一起结束。请确认「登录项与扩展」里没有关掉 uTerm。")
    }

    private func stop() {
        stopBots()
        Task { await daemon.stop() }
    }
}
