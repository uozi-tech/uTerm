import AppKit
import SwiftUI
import UDesignKit

/// 每台主机一格输出：三台以内并排，再多排两列。
final class ParallelShellGrid: SettingsSectionView {
    private var panes: [UUID: ParallelShellPane] = [:]
    private var order: [UUID] = []

    /// - Parameter states: 读 `@Observable` 里的各台状态，变了就跟着刷新。
    init(states: @escaping () -> [ParallelServerState], onTrust: @escaping (UUID) -> Void) {
        super.init()
        observe { [weak self] in self?.show(states(), onTrust: onTrust) }
    }

    override var isFlipped: Bool { true }

    private func show(_ states: [ParallelServerState], onTrust: @escaping (UUID) -> Void) {
        if states.map(\.id) != order {
            order = states.map(\.id)
            panes.values.forEach { $0.removeFromSuperview() }
            panes = Dictionary(uniqueKeysWithValues: order.map { id in (id, ParallelShellPane { onTrust(id) }) })
            order.forEach { addSubview(panes[$0]!) }
            needsLayout = true
        }
        for state in states { panes[state.id]?.show(state) }
    }

    override func layout() {
        super.layout()
        guard !order.isEmpty else { return }
        let columns = order.count <= 3 ? order.count : 2, rows = (order.count + columns - 1) / columns
        // 格子之间让出 1pt，露出底下的分隔线颜色。
        func edges(_ length: CGFloat, _ count: Int, _ index: Int) -> (start: CGFloat, length: CGFloat) {
            let start = (length * CGFloat(index) / CGFloat(count)).rounded(), end = (length * CGFloat(index + 1) / CGFloat(count)).rounded()
            return (start, end - start - (index == count - 1 ? 0 : 1))
        }
        for (index, id) in order.enumerated() {
            let column = userInterfaceLayoutDirection == .rightToLeft ? columns - 1 - index % columns : index % columns
            let x = edges(bounds.width, columns, column), y = edges(bounds.height, rows, index / columns)
            panes[id]?.frame = NSRect(x: x.start, y: y.start, width: x.length, height: y.length)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        UDNSColor.border.setFill()
        bounds.fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// 一台：顶上一条状态色，名字、端点、结果，下面是输出。
final class ParallelShellPane: NSView {
    private let onTrust: () -> Void
    private let strip = FillView(.clear).pinned(height: 2)
    private let dot = UDStatusDotView(color: .clear, diameter: 7)
    private let name = UDLabel(style: UDTextStyle(size: 12, line: 17, weight: .medium), lines: 1, yieldsWidth: true)
    private let endpoint = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private let result = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
    private let output = ParallelOutputHost(scrolls: true)
    private let refused = SlotView()
    private let refusedLines = ParallelOutputBlock()
    private var challenge: HostKeyChallenge?

    init(onTrust: @escaping () -> Void) {
        self.onTrust = onTrust
        super.init(frame: .zero)
        clipsToBounds = true
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        name.setContentCompressionResistancePriority(.init(260), for: .horizontal)
        let header = NSView().pinned(height: 28)
        header.fill(with: UDDialogStack.row([dot, name, endpoint, result], spacing: 8), insets: NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10))
        let area = NSView()
        area.setContentHuggingPriority(.init(1), for: .vertical)
        area.fill(with: output)
        area.fill(with: refused)
        fill(with: FillView(UDNSColor.panel))
        fill(with: UDDialogStack.group([strip, header, FillView.hairline(), area], spacing: 0))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ state: ParallelServerState) {
        let isRunning = state.status == .running, hasFailed = state.status == .failed
        let tint = isRunning ? UDNSColor.accentInk : hasFailed ? UDNSColor.danger : UDNSColor.success
        // 跑着时淡一点，跑完才是实色。
        strip.color = isRunning ? tint.withAlphaComponent(0.6) : tint
        dot.color = tint
        dot.pulses = isRunning
        name.text = state.name
        name.toolTip = state.name
        endpoint.text = state.endpointDisplay
        let duration = state.durationMs.map { UFormat.duration(milliseconds: Double($0)) } ?? UFormat.placeholder
        result.color = hasFailed ? UDNSColor.danger : UDNSColor.text3
        // 只有意图、没有命令的 AI 那种没有单一退出码，只说成败。
        result.text = isRunning ? String(localized: "运行中")
            : state.exitCode.map { String(localized: "退出码 \(String($0)) · \(duration)") }
            ?? (hasFailed ? String(localized: "失败 · \(duration)", comment: "并行执行：单台结果 · 耗时") : String(localized: "成功 · \(duration)", comment: "并行执行：单台结果 · 耗时"))

        guard case .hostKeyUntrusted(let challenge) = state.failure else {
            refused.show(nil)
            self.challenge = nil
            output.isHidden = false
            output.apply(lines: state.lines, showsCaret: isRunning, inset: NSSize(width: 11, height: 8))
            return
        }
        // 指纹没信任：命令没跑起来，只有一两行，下面接指纹卡。
        output.isHidden = true
        refusedLines.show(state.lines)
        guard self.challenge?.newFingerprint != challenge.newFingerprint || self.challenge == nil else { return }
        self.challenge = challenge
        refused.show(ScrollColumn(UDDialogStack.group([refusedLines, HostKeyRetryCard(challenge: challenge, onTrust: onTrust)], spacing: 8),
                                  insets: NSEdgeInsets(top: 8, left: 11, bottom: 8, right: 11)))
    }
}
