import AppKit
import UDesignKit

/// 「设置 › 终端」里内嵌 Tolo 的后台：看得到在不在跑，能停，能从登录项里去掉。
final class ToloDaemonGroup: PollingView {
    private let daemon: ToloDaemon

    /// `offersHosts`：带不带「在 SSH 主机上使用」那几行。
    init(daemon: ToloDaemon = .shared, hosts: ToloSSHHosts = .shared, offersHosts: Bool = ToloSSHHosts.isOffered, store: UserDefaults) {
        self.daemon = daemon
        super.init()
        let startsByItself = UDSettingsRowView(String(localized: "打开 uTerm 时恢复定时任务"),
                                               hint: String(localized: "只在 Tolo 里有启用的定时任务或连着聊天渠道时才启动后台，约占 130 MB 内存。在这里停止之后，要再打开 Tolo 才会恢复。"),
                                               trailing: toggle(Preference(DefaultsKey.toloStartsByItself, default: true, store: store)))
        let isOn = Preference(DefaultsKey.toloUsesSSHHosts, default: false, store: store)
        let use = offersHosts ? UDSettingsRowView(String(localized: "在 SSH 主机上使用 Tolo（试验）"),
                                                  hint: String(localized: "打开后，主机详情里会有「在 Tolo 中使用」。安装前会先说明连接器能做什么，由你确认。"), trailing: toggle(isOn)) : nil
        if offersHosts { observe(changes: { isOn.value }, apply: { if !$0 { hosts.turnedOff() } }) }
        let group = UDSettingsGroupView(title: "Tolo", rows: [])
        install([group])
        observe(distinct: { Shown(detail: daemon.failure ?? daemon.detail, isRunning: daemon.isRunning || daemon.isStopping, isStopping: daemon.isStopping, isInstalled: daemon.report.isInstalled) },
                apply: { [weak self] shown in self?.shown = shown; self?.apply(group, startsByItself, use) })
        // 用着的主机；已经从 uTerm 里删掉、还没撤销成的也在这里。
        observe(distinct: { offersHosts && isOn.value ? hosts.records.keys.sorted { $0.uuidString < $1.uuidString } : [] }, apply: { [weak self] ids in
            self?.hostRows = ids.map { id in
                let row = NSView()
                row.fill(with: ToloHostControl(server: id, name: hosts.name(id), hosts: hosts, title: hosts.name(id)), insets: NSEdgeInsets(top: 0, left: 12, bottom: 10, right: 12))
                return row
            }
            self?.apply(group, startsByItself, use)
        })
    }

    private struct Shown: Equatable {
        var detail = ""
        var isRunning = false, isStopping = false, isInstalled = false
    }

    private var shown = Shown()
    private var hostRows: [NSView] = []

    private func apply(_ group: UDSettingsGroupView, _ startsByItself: NSView, _ use: NSView?) {
        let button: UDButtonView? = if shown.isRunning {
            UDButtonView(shown.isStopping ? String(localized: "正在停止…") : String(localized: "停止"), style: .secondary) { [weak self] in self?.askToStop() }
        } else if shown.isInstalled {
            UDButtonView(String(localized: "从登录项中移除"), style: .secondary) { [daemon] in Task { await daemon.stop(uninstalls: true) } }
        } else {
            nil
        }
        button?.isEnabled = !shown.isStopping
        group.setRows([UDSettingsRowView(String(localized: "后台程序", comment: "设置分组：跑 Code 会话和 bot 的程序"), hint: shown.detail, trailing: button), startsByItself] + [use].compactMap { $0 } + hostRows)
    }

    override func refresh() async { await daemon.refresh() }

    private func askToStop() {
        Task { [weak self, daemon] in
            guard await daemon.needsConfirmation() else { return await daemon.stop() }
            self?.confirm(String(localized: "停止后台程序？"), daemon.warning, action: String(localized: "停止"), destructive: true) { Task { await daemon.stop() } }
        }
    }
}
