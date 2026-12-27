import SwiftUI
import UDesignKit

/// 「设置 › 终端 › 退出与重启」里：留在后台的终端有几个，全部结束。和 Code 会话的后台程序是两回事。
struct HeldTerminalsRow: View {
    @State var terminals = HeldTerminalsStatus()
    @State private var asks = false

    var body: some View {
        SettingsRow(label: String(localized: "终端"), hint: detail) {
            if terminals.total > 0 {
                UDButton(title: String(localized: "全部结束"), style: .secondary) { asks = true }.disabled(terminals.isEnding)
            }
        }
        .task {
            while !Task.isCancelled {
                await terminals.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .confirmationDialog(String(localized: "结束全部终端？"), isPresented: $asks) {
            Button(String(localized: "全部结束"), role: .destructive) { Task { await terminals.endAll() } }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text(verbatim: ([String(localized: "\(terminals.total) 个终端和里面运行的程序都会结束，包括没有打开窗口的。")] + terminals.names.prefix(8).map { "• " + $0 }).joined(separator: "\n"))
        }
    }

    private var detail: String {
        guard terminals.total > 0 else { return String(localized: "没有在运行的终端", comment: "设置：留在后台的终端") }
        let count = String(localized: "\(terminals.total) 个在运行", comment: "设置：留在后台的终端")
        guard terminals.attached > 0 else { return count }
        return count + "\n" + String(localized: "其中 \(terminals.attached) 个会随强制退出 uTerm 一起结束，关掉重开就不会了。", comment: "设置：旧版 uTerm 打开的终端")
    }
}
