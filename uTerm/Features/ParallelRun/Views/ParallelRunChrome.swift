import AppKit
import SwiftUI
import UDesignKit

/// 自上而下：标题栏、广播出去的命令和进度、各主机的输出（或 AI 的逐台汇报）、状态栏。
final class ParallelRunPage: SettingsSectionView {
    private let model: ParallelRunModel

    init(model: ParallelRunModel, onClose: @escaping () -> Void) {
        self.model = model
        super.init()
        let content = NSView()
        content.setContentHuggingPriority(.init(1), for: .vertical)
        fill(with: UDDialogStack.group([titleBar(onClose), FillView.hairline(), broadcast(), FillView.hairline(), content, FillView.hairline(), statusBar()], spacing: 0))
        observe({ model.mode }, apply: { mode in
            content.subviews.forEach { $0.removeFromSuperview() }
            content.fill(with: mode == .ai ? ParallelAgentPage(model: model) : ParallelShellGrid(states: { model.states }, onTrust: { model.trustAndRetry(serverID: $0) }))
        })
    }

    private func titleBar(_ onClose: @escaping () -> Void) -> NSView {
        let name = PassthroughView()
        let label = UDLabel(model.commandName, style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1, yieldsWidth: true)
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let badge = SlotView()
        badge.setHuggingPriority(.required, for: .horizontal)
        name.fill(with: UDDialogStack.row((model.aiAssisted ? [UDSymbolView("sparkles", size: 12, color: QuickCommandTint.ai)] : []) + [label, badge], spacing: 7))
        observe({ [model] in (model.mode, model.total) }, apply: { mode, total in
            let isAI = mode == .ai, tint = isAI ? QuickCommandTint.ai : UDNSColor.success
            let icon = StrokeIcon.parallel()
            icon.color = tint
            badge.show(QuickCommandTint.chip(icon, isAI ? String(localized: "并行 · AI 介入 · \(total) 台") : String(localized: "并行执行 · \(total) 台"), tint))
        })
        let mode = UDSegmentedView(selection: model.mode, options: [(value: ParallelViewMode.shell, label: "Shell"), (value: .ai, label: "AI")]) { [model] in model.mode = $0 }
        observe { [weak mode, model] in mode?.selection = model.mode }
        let rerun = UDButtonView(String(localized: "重新运行"), style: .secondary, systemImage: "arrow.clockwise", height: 26) { [model] in model.rerun() }
        observe { [model] in rerun.isEnabled = model.allDone }
        let close = UDIconButtonView(systemImage: "xmark", side: 26, accessibilityName: String(localized: "关闭"), onPress: onClose)
        close.toolTip = String(localized: "关闭")

        let bar = NSView().pinned(height: WindowTitleBarView.height - 1)
        bar.fill(with: WindowDragHandle.DragView(fill: UDNSColor.panel))
        bar.fill(with: UDDialogStack.row([name, UDDialogStack.spacer(), mode, rerun, close], spacing: 8), insets: NSEdgeInsets(top: 0, left: 80, bottom: 0, right: 8))
        return bar
    }

    /// 命令一行，下面是总进度和统计。
    private func broadcast() -> NSView {
        let mark = SlotView()
        mark.setHuggingPriority(.required, for: .horizontal)
        let command = UDLabel(model.broadcastIsIntent ? model.broadcastText : "$ \(model.broadcastText)", style: model.broadcastIsIntent ? .body : .code, lines: 1, yieldsWidth: true)
        command.toolTip = model.broadcastText
        let line = UDDialogStack.row([mark, command, UDLabel(String(localized: "广播至 \(model.total) 台"), style: .label, color: UDNSColor.text3, lines: 1)], spacing: 9)

        let bar = UDLinearBarView(height: 6)
        let done = UDLabel(style: .metric, color: UDNSColor.text2, lines: 1), ok = UDLabel(style: .metric, color: UDNSColor.success, lines: 1)
        let failed = UDLabel(style: .metric, color: UDNSColor.danger, lines: 1), elapsed = ElapsedLabel()
        observe { [model] in
            let isAI = model.mode == .ai, tint = isAI ? QuickCommandTint.ai : UDNSColor.accentInk, isIntent = model.broadcastIsIntent
            let icon = StrokeIcon.parallel(size: 13)
            icon.color = tint
            mark.show(isIntent ? UDSymbolView("sparkles", size: 12, color: tint) : icon)
            bar.progress = model.total == 0 ? 0 : Double(model.doneCount) / Double(model.total)
            bar.tint = model.failedCount > 0 ? UDNSColor.warning : tint
            done.text = String(localized: "完成 \(model.doneCount)/\(model.total)")
            ok.text = String(localized: "\(model.okCount) 成功")
            failed.text = String(localized: "\(model.failedCount) 失败")
            failed.isHidden = model.failedCount == 0
            elapsed.show(from: model.startedAt, to: model.finishedAt)
        }
        let view = NSView()
        view.fill(with: UDDialogStack.group([
            BorderedBox(line, insets: NSEdgeInsets(top: 8, left: 11, bottom: 8, right: 11)), UDDialogStack.row([bar, done, ok, failed, elapsed], spacing: 12),
        ], spacing: 9), insets: NSEdgeInsets(top: 11, left: 16, bottom: 12, right: 16))
        return view
    }

    private func statusBar() -> NSView {
        let kind = UDLabel(style: .metric, lines: 1), done = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
        let state = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1), encoding = UDLabel("UTF-8", style: .metric, color: UDNSColor.text3, lines: 1)
        observe { [model] in
            let isAI = model.mode == .ai
            kind.text = isAI ? String(localized: "并行 · AI 介入") : String(localized: "并行广播")
            kind.color = isAI ? QuickCommandTint.ai : UDNSColor.accentInk
            done.text = String(localized: "完成 \(model.doneCount)/\(model.total)")
            state.text = model.allDone ? String(localized: "已完成") : String(localized: "运行中")
        }
        let bar = NSView().pinned(height: 28)
        bar.fill(with: UDDialogStack.row([kind, done, UDDialogStack.spacer(), state, encoding, ClockLabel()], spacing: 14), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
        return bar
    }
}

/// 自己走表的一格数字，不在窗口里就停。
class TickingLabel: NSView {
    fileprivate let label = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
    private let interval: TimeInterval
    private var timer: Timer?
    fileprivate var isRunning: Bool { true }

    fileprivate init(every interval: TimeInterval) {
        self.interval = interval
        super.init(frame: .zero)
        fill(with: label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        schedule()
    }

    fileprivate final func schedule() {
        timer?.invalidate()
        timer = nil
        tick()
        guard window != nil, isRunning else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    fileprivate func tick() {}
}

/// 已经跑了多久，跑完就停。
final class ElapsedLabel: TickingLabel {
    private var span: (start: Date, end: Date?) = (.now, nil)

    init() { super.init(every: 0.1) }

    override var isRunning: Bool { span.end == nil }

    func show(from start: Date, to end: Date?) {
        guard start != span.start || end != span.end else { return }
        span = (start, end)
        schedule()
    }

    override func tick() { label.text = UFormat.duration(seconds: max(0, (span.end ?? .now).timeIntervalSince(span.start))) }
}

private final class ClockLabel: TickingLabel {
    init() { super.init(every: 1) }
    override func tick() { label.text = UFormat.time(.now) }
}
