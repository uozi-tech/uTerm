import AppKit
import UDesignKit

/// 「设置 › 终端 › 退出与重启」里：留在后台的终端有几个，全部结束。和 Code 会话的后台程序是两回事。
final class HeldTerminalsRow: PollingView {
    private let terminals: HeldTerminalsStatus

    init(terminals: HeldTerminalsStatus = HeldTerminalsStatus()) {
        self.terminals = terminals
        super.init()
        let end = UDButtonView(String(localized: "全部结束"), style: .secondary) { [weak self] in self?.askToEnd() }
        let row = UDSettingsRowView(String(localized: "终端"), hint: "", trailing: end)
        install([row])
        observe { [weak self, weak row] in
            guard let self else { return }
            row?.hint = detail
            end.isHidden = terminals.total == 0
            end.isEnabled = !terminals.isEnding
        }
    }

    override func refresh() async { await terminals.refresh() }

    private func askToEnd() {
        let message = [String(localized: "\(terminals.total) 个终端和里面运行的程序都会结束，包括没有打开窗口的。")] + terminals.names.prefix(8).map { "• " + $0 }
        confirm(String(localized: "结束全部终端？"), message.joined(separator: "\n"), action: String(localized: "全部结束"), destructive: true) { [terminals] in
            Task { await terminals.endAll() }
        }
    }

    private var detail: String {
        guard terminals.total > 0 else { return String(localized: "没有在运行的终端", comment: "设置：留在后台的终端") }
        let count = String(localized: "\(terminals.total) 个在运行", comment: "设置：留在后台的终端")
        guard terminals.attached > 0 else { return count }
        return count + "\n" + String(localized: "其中 \(terminals.attached) 个会随强制退出 uTerm 一起结束，关掉重开就不会了。", comment: "设置：旧版 uTerm 打开的终端")
    }
}
