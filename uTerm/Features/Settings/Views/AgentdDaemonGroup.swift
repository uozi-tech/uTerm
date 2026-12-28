import AppKit
import UDesignKit

/// 「设置 › 终端」里的后台程序：Code 会话和 bot 由它跑，关掉 uTerm 也在。看得到它在不在跑，能停，有新的等着换时能马上换。
final class AgentdDaemonGroup: PollingView {
    private let daemon: AgentdDaemon
    private let bots: BotRuntime

    private enum Request { case stop, update }

    init(daemon: AgentdDaemon = .shared, bots: BotRuntime = .shared) {
        self.daemon = daemon
        self.bots = bots
        super.init()
        let group = UDSettingsGroupView(title: String(localized: "后台程序", comment: "设置分组：跑 Code 会话和 bot 的程序"), rows: [],
                                        footer: String(localized: "退出 uTerm 后它继续工作，空闲 10 分钟后自己退出。电脑重启后，打开 uTerm 才会再运行。"))
        install([group])
        // 几个按钮的字和有没有都会变，变了就整行重建：并排的按钮从窄变宽时，行不会跟着重新量。
        observe(distinct: { [weak self] in self?.shown }, apply: { [weak self, weak group] shown in
            if let self, let shown { group?.setRows([row(shown)]) }
        })
    }

    private struct Shown: Equatable {
        var detail: String
        var isRunning, isUpdateWaiting, isStopping, isUpdating, isInstalled: Bool
    }

    private var shown: Shown {
        Shown(detail: daemon.failure ?? detail, isRunning: daemon.status != nil || daemon.isUpdating, isUpdateWaiting: daemon.isUpdateWaiting,
              isStopping: daemon.isStopping, isUpdating: daemon.isUpdating, isInstalled: daemon.isInstalled)
    }

    private func row(_ shown: Shown) -> NSView {
        var buttons: [UDButtonView] = []
        if shown.isRunning {
            if shown.isUpdateWaiting || shown.isUpdating {
                buttons.append(UDButtonView(shown.isUpdating ? String(localized: "正在更新…") : String(localized: "立即更新", comment: "设置：不等后台任务做完，马上换成新的后台程序")) { [weak self] in self?.ask(.update) })
            }
            buttons.append(UDButtonView(shown.isStopping && !shown.isUpdating ? String(localized: "正在停止…")
                                            : String(localized: "停止后台程序", comment: "设置里的按钮：所有 Code 会话和 bot 都停；bot 自己的「停止」只停那一个"),
                                        style: .secondary) { [weak self] in self?.ask(.stop) })
        } else if shown.isInstalled {
            buttons.append(UDButtonView(String(localized: "从登录项中移除"), style: .secondary) { [daemon] in Task { await daemon.stop(uninstalls: true) } })
        }
        for button in buttons { button.isEnabled = !shown.isStopping && !shown.isUpdating }
        return UDSettingsRowView(String(localized: "Code 会话与 bot"), hint: shown.detail, trailing: buttons.isEmpty ? nil : UDDialogStack.row(buttons, spacing: 8))
    }

    override func refresh() async { await daemon.refresh() }

    private var detail: String {
        guard let status = daemon.status else { return String(localized: "没有在运行", comment: "后台程序的状态") }
        let count = daemon.host.ongoing
        var lines = [count == 0 ? String(localized: "正在运行，空闲", comment: "后台程序的状态") : String(localized: "正在运行，\(count) 个会话在工作", comment: "后台程序的状态")]
        if daemon.isUpdateWaiting { lines.append(String(localized: "有新版本，等手上的事做完后自动换上。", comment: "后台程序的状态：App 更新过，旧的后台程序还在忙")) }
        if !status.isDetached { lines.append(String(localized: "强制退出 uTerm 会连它一起结束。请确认「登录项与扩展」里没有关掉 uTerm。")) }
        return lines.joined(separator: "\n")
    }

    /// 什么都不会断的就不问。
    private func ask(_ request: Request) {
        let run: @MainActor () -> Void = { [weak self] in request == .update ? self?.update() : self?.stop() }
        guard daemon.host.ongoing > 0 || !bots.active.isEmpty else { return run() }
        let intro = request == .update
            ? String(localized: "先停下，换成新的，再启动这些 bot。中断的后台命令和任务不会自动重来，会话记录都留着。", comment: "立即更新后台程序的确认框")
            : String(localized: "这台 Mac 上的 Code 会话和 bot 都会停下，不只是一个 bot。会话记录都留着；bot 要手动启动。", comment: "停止后台程序的确认框")
        let message = [intro, AgentdDaemon.interruptions(daemon.host.interruptible, bots: bots.active.map(\.name))].filter { !$0.isEmpty }.joined(separator: "\n\n")
        switch request {
        case .stop: confirm(String(localized: "停止后台程序？"), message, action: String(localized: "全部停止"), destructive: true, run: run)
        case .update:
            confirm(String(localized: "立即更新后台程序？"), message, action: String(localized: "立即更新", comment: "设置：不等后台任务做完，马上换成新的后台程序"), run: run)
        }
    }

    private func stop() {
        bots.stopAll()
        Task { [daemon] in await daemon.stop() }
    }

    private func update() {
        Task { [daemon, bots] in
            await daemon.update {
                let ids = bots.active.map(\.id)
                bots.stopAll()
                return { ids.forEach(bots.start) }
            }
        }
    }
}
