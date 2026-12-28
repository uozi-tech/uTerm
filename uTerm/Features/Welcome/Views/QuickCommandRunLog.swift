import AppKit
import SwiftUI
import UDesignKit

/// 执行日志：近 30 天，每条可以展开看逐台的退出码和耗时，用过 AI 的附上诊断记录。
///
/// 条数没有上限（每 10 分钟一次的巡检一个月就是四千多条），用 `NSTableView` 只建看得见的几行。
/// 详情的其余内容是第一行，和日志一起滚。
final class QuickCommandRunLog: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private let header: NSView
    private let count = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
    private let empty: NSView
    private let footer: NSView
    private(set) var runs: [QuickCommandRun] = []
    private var expanded: Set<UUID> = []

    private static let sideInset: CGFloat = 20

    /// - Parameter header: 日志上面的内容。
    init(header content: NSView) {
        let caption = QuickCommandDetail.caption(String(localized: "执行日志"))
        let title = UDDialogStack.row([caption, UDLabel(String(localized: "保留近 30 天"), style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true), count], spacing: 8)
        let none = UDLabel("\(String(localized: "暂无执行记录"))\n\(String(localized: "运行后将在此保留近 30 天"))", style: .note, color: UDNSColor.text3, yieldsWidth: true)
        none.alignment = .center
        empty = BorderedBox(none, insets: NSEdgeInsets(top: 16, left: 12, bottom: 16, right: 12))
        let stack = UDDialogStack.group([content, title, empty], spacing: 10)
        stack.setCustomSpacing(18, after: content)
        header = Self.padded(stack, top: 22, bottom: 10)
        footer = Self.padded(UDDialogStack.row([
            UDSymbolView("clock", size: 10, color: UDNSColor.text3),
            UDLabel(String(localized: "超过 30 天的执行记录与 AI 对话会自动清理"), style: .label, color: UDNSColor.text3, yieldsWidth: true),
        ], spacing: 6), top: 5, bottom: 12)
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.rowHeight = 53
        table.usesAutomaticRowHeights = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.refusesFirstResponder = true
        table.dataSource = self
        table.delegate = self
        documentView = table
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        automaticallyAdjustsContentInsets = false
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .vertical)
        show([])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static func padded(_ content: NSView, top: CGFloat, bottom: CGFloat) -> NSView {
        let view = NSView()
        view.fill(with: content, insets: NSEdgeInsets(top: top, left: sideInset, bottom: bottom, right: sideInset))
        return view
    }

    func show(_ runs: [QuickCommandRun]) {
        self.runs = runs
        count.text = String(localized: "\(runs.count) 条")
        empty.isHidden = !runs.isEmpty
        table.reloadData()
    }

    /// 「退出码 0 · 1.2 秒」；没有退出码就是没连上或超时。
    static func outcome(code: Int?, milliseconds: Int) -> String {
        let duration = UFormat.duration(milliseconds: Double(milliseconds))
        return code.map { String(localized: "退出码 \(String($0)) · \(duration)") } ?? String(localized: "连接失败或超时 · \(duration)")
    }

    // MARK: - 表格

    /// 头一行是详情，有记录时最后一行是「自动清理」的说明。
    func numberOfRows(in tableView: NSTableView) -> Int { runs.isEmpty ? 1 : runs.count + 2 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if row == 0 { return header }
        if row > runs.count { return footer }
        let id = NSUserInterfaceItemIdentifier("entry")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? QuickCommandLogEntry ?? QuickCommandLogEntry(sideInset: Self.sideInset)
        cell.identifier = id
        let run = runs[row - 1]
        cell.show(run, isOpen: expanded.contains(run.id))
        cell.onToggle = { [weak self, weak cell] in
            guard let self, let cell else { return }
            let isOpen = !expanded.contains(run.id)
            if isOpen { expanded.insert(run.id) } else { expanded.remove(run.id) }
            cell.show(run, isOpen: isOpen)
            // 默认带动画，行高要过一会儿才跟上。
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                table.noteHeightOfRows(withIndexesChanged: [table.row(for: cell)])
            }
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
}

/// 一条执行日志。
final class QuickCommandLogEntry: NSView {
    var onToggle: (() -> Void)?
    private let dot = UDStatusDotView(color: .clear, diameter: 7)
    private let time = UDLabel(style: UDTextStyle(size: 12, line: 16, weight: .medium), lines: 1, yieldsWidth: true)
    private let summary = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private let aiMark = QuickCommandTint.chip(UDSymbolView("sparkles", size: 8, color: QuickCommandTint.ai), String(localized: "AI 记录"), QuickCommandTint.ai)
    private let chevron = SlotView()
    private let button = HoverRow("")
    private let line = FillView.hairline()
    private let details = SlotView()

    init(sideInset: CGFloat) {
        super.init(frame: .zero)
        button.radius = 9
        button.onPress = { [weak self] in self?.onToggle?() }
        for label in [time, summary] { label.setAccessibilityElement(false) }
        chevron.setHuggingPriority(.required, for: .horizontal)
        button.fill(with: UDDialogStack.row([dot, UDDialogStack.group([time, summary], spacing: 0), aiMark, chevron], spacing: 9),
                    insets: NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10))
        // 自动行高只在内容自己贴紧时才会变矮：收起后表格不会主动把行压回去。
        let column = UDDialogStack.group([button.pinned(height: 45), line, details], spacing: 0)
        column.setHuggingPriority(.required, for: .vertical)
        details.setHuggingPriority(.required, for: .vertical)
        fill(with: BorderedBox(column, radius: 9),
             insets: NSEdgeInsets(top: 0, left: sideInset, bottom: 7, right: sideInset))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ run: QuickCommandRun, isOpen: Bool) {
        // 这两项背后是 JSON 解码，一次取好往下传。
        let results = run.results, record = run.aiRecord
        let failed = results.count { !$0.ok }
        dot.color = !results.isEmpty && failed == 0 ? UDNSColor.success : UDNSColor.danger
        time.text = UTermFormat.logTimestamp(run.startedAt)
        var parts = [String(localized: "\(results.count) 台"), String(localized: "成功 \(results.count - failed)", comment: "执行日志：成功的台数")]
        if failed > 0 { parts.append(String(localized: "失败 \(failed)", comment: "执行日志：失败的台数")) }
        parts.append(UFormat.duration(milliseconds: Double(run.durationMs)))
        summary.text = parts.joined(separator: " · ")
        aiMark.isHidden = record == nil
        chevron.show(UDSymbolView(isOpen ? "chevron.down" : "chevron.forward", size: 9, weight: .semibold, color: UDNSColor.text3).pinned(width: 10))
        button.setAccessibilityLabel(String(localized: "\(time.text)，\(summary.text)"))
        button.setAccessibilityValue(isOpen ? String(localized: "已展开") : String(localized: "已折叠"))
        line.isHidden = !isOpen
        details.show(isOpen ? Self.makeDetails(results, record) : nil)
    }

    private static func makeDetails(_ results: [QuickCommandServerResult], _ record: QuickCommandAIRecord?) -> NSView {
        var rows = results.map { result -> NSView in
            let name = UDLabel(result.serverName, style: UDTextStyle(size: 12, line: 16, weight: .medium), lines: 1, yieldsWidth: true)
            name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            // 用命令行 `quick-run --sudo` 跑的；命令名不翻译。
            let sudo = result.sudo == true ? [UDBadgeView(chip: "sudo")] : []
            let outcome = UDLabel(QuickCommandRunLog.outcome(code: result.exitCode, milliseconds: result.durationMs), style: .metric,
                                  color: result.ok ? UDNSColor.text3 : UDNSColor.danger, lines: 1)
            return UDDialogStack.row([UDStatusDotView(color: result.ok ? UDNSColor.success : UDNSColor.danger, diameter: 5), name] + sudo
                                     + [UDDialogStack.spacer(), outcome], spacing: 8)
        }
        if let record { rows.append(recordBlock(record)) }
        let view = NSView()
        view.fill(with: UDDialogStack.group(rows, spacing: 6), insets: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
        return view
    }

    private static func recordBlock(_ record: QuickCommandAIRecord) -> NSView {
        let title = UDLabel(String(localized: "AI 介入记录"), style: UDTextStyle(size: 11, line: 15, weight: .semibold), color: QuickCommandTint.ai, lines: 1, yieldsWidth: true)
        let steps = record.steps.enumerated().map { index, step -> NSView in
            let row = UDDialogStack.row([UDLabel("\(index + 1).", style: .metric, color: QuickCommandTint.ai, lines: 1),
                                         UDLabel(step, style: .label, color: UDNSColor.text3, yieldsWidth: true)], spacing: 6)
            row.alignment = .top
            return row
        }
        return TintBox(UDDialogStack.group([UDDialogStack.row([UDSymbolView("sparkles", size: 11, color: QuickCommandTint.ai), title], spacing: 6),
                                            UDLabel(record.summary, style: .note, color: UDNSColor.text2, yieldsWidth: true)] + steps, spacing: 5),
                       QuickCommandTint.ai.withAlphaComponent(0.10), radius: 8, insets: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
    }
}
