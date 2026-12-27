import SwiftUI
import UDesignKit

/// 「设置 › 终端」里的后台程序：Code 会话和 bot 由它跑，关掉 uTerm 也在。看得到它在不在跑，能停，有新的等着换时能马上换。
struct AgentdDaemonGroup: View {
    var daemon: AgentdDaemon = .shared
    var bots: BotRuntime = .shared
    @State private var asking: Request?

    private enum Request { case stop, update }

    var body: some View {
        SettingsGroup(title: String(localized: "后台程序", comment: "设置分组：跑 Code 会话和 bot 的程序"),
                      footer: String(localized: "退出 uTerm 后它继续工作，空闲 10 分钟后自己退出。电脑重启后，打开 uTerm 才会再运行。")) {
            SettingsRow(label: String(localized: "Code 会话与 bot"), hint: daemon.failure ?? detail) {
                if daemon.status != nil || daemon.isUpdating {
                    HStack(spacing: 8) {
                        if daemon.isUpdateWaiting || daemon.isUpdating {
                            UDButton(title: daemon.isUpdating ? String(localized: "正在更新…") : String(localized: "立即更新", comment: "设置：不等后台任务做完，马上换成新的后台程序")) { ask(.update) }
                        }
                        UDButton(title: daemon.isStopping && !daemon.isUpdating ? String(localized: "正在停止…") : String(localized: "停止后台程序", comment: "设置里的按钮：所有 Code 会话和 bot 都停；bot 自己的「停止」只停那一个"),
                                 style: .secondary) { ask(.stop) }
                    }
                    .disabled(daemon.isStopping || daemon.isUpdating)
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
        .confirmationDialog(asking == .update ? String(localized: "立即更新后台程序？") : String(localized: "停止后台程序？"),
                            isPresented: Binding { asking != nil } set: { if !$0 { asking = nil } }, presenting: asking) { request in
            switch request {
            case .stop: Button(String(localized: "全部停止"), role: .destructive) { stop() }
            case .update: Button(String(localized: "立即更新", comment: "设置：不等后台任务做完，马上换成新的后台程序")) { update() }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: { request in
            Text(verbatim: message(request))
        }
    }

    private var detail: String {
        guard let status = daemon.status else { return String(localized: "没有在运行", comment: "后台程序的状态") }
        let count = daemon.host.ongoing
        var lines = [count == 0 ? String(localized: "正在运行，空闲", comment: "后台程序的状态") : String(localized: "正在运行，\(count) 个会话在工作", comment: "后台程序的状态")]
        if daemon.isUpdateWaiting { lines.append(String(localized: "有新版本，等手上的事做完后自动换上。", comment: "后台程序的状态：App 更新过，旧的后台程序还在忙")) }
        if !status.isDetached { lines.append(String(localized: "强制退出 uTerm 会连它一起结束。请确认「登录项与扩展」里没有关掉 uTerm。")) }
        return lines.joined(separator: "\n")
    }

    private func message(_ request: Request) -> String {
        let intro = request == .update
            ? String(localized: "先停下，换成新的，再启动这些 bot。中断的后台命令和任务不会自动重来，会话记录都留着。", comment: "立即更新后台程序的确认框")
            : String(localized: "这台 Mac 上的 Code 会话和 bot 都会停下，不只是一个 bot。会话记录都留着；bot 要手动启动。", comment: "停止后台程序的确认框")
        return [intro, AgentdDaemon.interruptions(daemon.host.interruptible, bots: bots.active.map(\.name))].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// 什么都不会断的就不问。
    private func ask(_ request: Request) {
        if daemon.host.ongoing > 0 || !bots.active.isEmpty { asking = request } else if request == .update { update() } else { stop() }
    }

    private func stop() {
        bots.stopAll()
        Task { await daemon.stop() }
    }

    private func update() {
        Task {
            await daemon.update {
                let ids = bots.active.map(\.id)
                bots.stopAll()
                return { ids.forEach(bots.start) }
            }
        }
    }
}
