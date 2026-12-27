import AppKit
import SwiftUI
import UDesignKit

/// 设置 · 同步 →「查看事件…」弹出的同步诊断：CloudKit 最近事件（新→旧）+ 复制日志。
/// 排版与文案和 iOS `SyncDiagnosticsSheet` 共用 `SyncDiagnosticsPresentation`；
/// 更完整的历史在 Console（设置 · 诊断 →「显示日志」）。
struct SyncDiagnosticsView: View {
    let sync: CloudKitSyncMonitor
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AppKitHost { SyncDiagnosticsPanel(sync: sync) { dismiss() } }
            .frame(width: 520, height: 420)
    }
}

private final class SyncDiagnosticsPanel: NSView {
    private let onClose: () -> Void
    private var observation: UDObservation?

    init(sync: CloudKitSyncMonitor, onClose: @escaping () -> Void) {
        self.onClose = onClose
        super.init(frame: .zero)
        let count = UDBadgeView(count: 0)
        let header = NSView()
        header.fill(with: UDDialogStack.row([UDLabel(SyncDiagnosticsPresentation.title, style: .section, lines: 1), UDDialogStack.spacer(), count]),
                    insets: NSEdgeInsets(top: 18, left: 20, bottom: 12, right: 20))

        let group = UDSettingsGroupView(rows: [])
        let list = ScrollColumn(group, insets: NSEdgeInsets(top: 14, left: 20, bottom: 14, right: 20))

        let copy = UDButtonView(SyncDiagnosticsPresentation.copyButtonTitle, style: .secondary, systemImage: "doc.on.doc") {
            Pasteboard.copy(sync.exportText())
        }
        let done = UDButtonView(String(localized: "完成", comment: "关闭面板的按钮"), style: .primary, onPress: onClose)
        done.keyEquivalent = "\r"
        let footer = NSView()
        footer.fill(with: UDDialogStack.row([copy, UDDialogStack.spacer(), done], spacing: 8),
                    insets: NSEdgeInsets(top: 14, left: 20, bottom: 14, right: 20))

        fill(with: FillView(UDNSColor.bg))
        fill(with: UDDialogStack.group([header, FillView.hairline(), list, FillView.hairline(), footer], spacing: 0))

        // 事件最多 80 条。时间列已经把每条分开，不再画线。
        observation = UDObservation(reading: { SyncDiagnosticsPresentation.rows(sync.recentEvents) }, apply: { [weak group, weak count] rows in
            count?.text = String(rows.count)
            group?.setRows(rows.isEmpty
                ? [UDSettingsEmptyRowView(symbol: "clock.arrow.circlepath", text: SyncDiagnosticsPresentation.emptyMessage)]
                : rows.map { Self.row(time: $0.time, text: $0.text) })
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// esc 关闭。
    override func cancelOperation(_ sender: Any?) { onClose() }

    private static func row(time: String, text: String) -> NSView {
        let message = UDLabel(text, style: .code, yieldsWidth: true)
        message.isSelectable = true
        let line = UDDialogStack.row([UDLabel(time, style: .metric, color: UDNSColor.text3, lines: 1).pinned(width: 62), message], spacing: 10)
        line.alignment = .firstBaseline
        let row = NSView()
        row.fill(with: line, insets: NSEdgeInsets(top: 6, left: UDSettingsMetrics.rowInset, bottom: 6, right: UDSettingsMetrics.rowInset))
        return row
    }
}
