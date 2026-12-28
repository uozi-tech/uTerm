import AppKit
import SwiftUI
import UDesignKit

/// AI 视图：不堆输出，逐台用自然语言说结果，最后一段跨主机汇总。内容列最宽 720、居中；停在底部时跟着新内容走。
final class ParallelAgentPage: SettingsSectionView {
    private var lanes: [UUID: ParallelLane] = [:]
    private var order: [UUID] = []
    private let laneStack = UDDialogStack.group([], spacing: 10)

    init(model: ParallelRunModel) {
        super.init()
        // 整句一个键（译者能调语序），再把其中的「N 台」那段找出来加粗。
        let count = String(localized: "\(model.total) 台", comment: "并行执行开场白里加粗的主机数")
        let opening = UDLabel(String(localized: "正在 \(count)主机上并行执行「\(model.commandName)」。每台都会完成操作并验证结果，遇到异常时自动诊断并尝试修复；下面逐台给出简要结论，无需查看 shell 输出。",
                                     comment: "第一个参数是加粗的「N 台」，第二个是命令名"), style: .reading, yieldsWidth: true)
        let summary = UDLabel(style: .reading, yieldsWidth: true)
        summary.isSelectable = true
        let heading = UDDialogStack.row([UDSymbolView("sparkles", size: 12, color: QuickCommandTint.ai),
                                         UDLabel(String(localized: "并行结果汇总"), style: UDTextStyle(size: 12, line: 17, weight: .semibold), color: QuickCommandTint.ai, yieldsWidth: true)], spacing: 7)
        let synthesis = TintBox(UDDialogStack.group([heading, summary], spacing: 7), QuickCommandTint.ai.withAlphaComponent(0.08), radius: 11,
                                insets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        let waiting = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        let progress = UDDialogStack.row([UDIndeterminateBarView().pinned(width: 48), waiting], spacing: 9)
        let column = UDDialogStack.group([Self.indented(opening, avatar: true), Self.indented(laneStack), Self.indented(synthesis, avatar: true), Self.indented(progress)], spacing: 14)
        fill(with: TailScrollView(ReadingColumn(column, maxWidth: 720), insets: NSEdgeInsets(top: 20, left: 24, bottom: 24, right: 24)))

        observe { [weak self] in
            let states = model.states
            self?.show(states) { model.trustAndRetry(serverID: $0) }
            let isResolved = states.allSatisfy { $0.tone != .running }
            summary.text = model.synthesis
            synthesis.superview?.isHidden = !model.allDone || model.synthesis.isEmpty
            waiting.text = isResolved ? String(localized: "正在生成跨主机汇总…") : String(localized: "正在并行执行并汇总…")
            progress.superview?.isHidden = isResolved && !(model.aiAssisted && model.allDone && model.synthesis.isEmpty)
        }
    }

    private func show(_ states: [ParallelServerState], onTrust: @escaping (UUID) -> Void) {
        if states.map(\.id) != order {
            order = states.map(\.id)
            laneStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            lanes = Dictionary(uniqueKeysWithValues: order.map { id in (id, ParallelLane { onTrust(id) }) })
            for lane in order.compactMap({ lanes[$0] }) {
                laneStack.addArrangedSubview(lane)
                lane.widthAnchor.constraint(equalTo: laneStack.widthAnchor).isActive = true
            }
        }
        for state in states { lanes[state.id]?.show(state) }
    }

    /// 左边留出头像的位置，各段对齐。
    private static func indented(_ content: NSView, avatar: Bool = false) -> NSView {
        let view = NSView()
        view.fill(with: content, insets: NSEdgeInsets(top: 0, left: 36, bottom: 0, right: 0))
        guard avatar else { return view }
        let icon = SymbolTile("sparkles", side: 26, tint: QuickCommandTint.ai)
        icon.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(icon)
        NSLayoutConstraint.activate([icon.leadingAnchor.constraint(equalTo: view.leadingAnchor), icon.topAnchor.constraint(equalTo: view.topAnchor),
                                     view.heightAnchor.constraint(greaterThanOrEqualTo: icon.heightAnchor)])
        return view
    }
}

/// 居中、最宽 `maxWidth` 的一列。
final class ReadingColumn: NSView {
    init(_ content: NSView, maxWidth: CGFloat) {
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        let full = content.widthAnchor.constraint(equalTo: widthAnchor)
        full.priority = .init(700)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor), content.centerXAnchor.constraint(equalTo: centerXAnchor),
            content.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth), content.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor), full,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// 停在底部时内容变高跟着到底；用户往上翻就不动，翻回底部再接上。
final class TailScrollView: NSView {
    private let scroll: ScrollColumn
    private var followsTail = true
    private var isAdjusting = false
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(_ content: NSView, insets: NSEdgeInsets) {
        scroll = ScrollColumn(content, insets: insets)
        super.init(frame: .zero)
        fill(with: scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.documentView?.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: nil) { [weak self] _ in MainActor.assumeIsolated { self?.scrolled() } },
            center.addObserver(forName: NSView.frameDidChangeNotification, object: scroll.documentView, queue: nil) { [weak self] _ in MainActor.assumeIsolated { self?.alignToTail() } },
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private func scrolled() {
        guard !isAdjusting, let document = scroll.documentView else { return }
        followsTail = AgentScrollPolicy.isNearBottom(visibleMaxY: scroll.contentView.bounds.maxY, contentHeight: document.frame.height)
    }

    private func alignToTail() {
        guard followsTail, let document = scroll.documentView else { return }
        isAdjusting = true
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, document.frame.height - scroll.contentView.bounds.height)))
        scroll.reflectScrolledClipView(scroll.contentView)
        isAdjusting = false
    }
}

/// 一台主机的汇报：跑着时只有一行状态，跑完写结论，处理过程和原始输出点开再看。
final class ParallelLane: NSView {
    private let onTrust: () -> Void
    private let dot = UDStatusDotView(color: .clear, diameter: 7)
    private let name = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1)
    private let endpoint = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private let status = SlotView()
    private let summary = UDLabel(style: UDTextStyle(size: 13, line: 20), color: UDNSColor.text2, yieldsWidth: true)
    private let hostKey = SlotView()
    private let steps: Disclosure
    private let raw: Disclosure
    private let stepList = SlotView()
    private let output = ParallelOutputBlock()
    private let details: NSView
    private var shownSteps: [String]?
    private var challenge: HostKeyChallenge?

    init(onTrust: @escaping () -> Void) {
        self.onTrust = onTrust
        steps = Disclosure(stepList)
        raw = Disclosure(BorderedBox(output, insets: NSEdgeInsets(top: 9, left: 11, bottom: 9, right: 11)))
        let body = NSView()
        body.fill(with: UDDialogStack.group([summary, hostKey, steps, raw], spacing: 9), insets: NSEdgeInsets(top: 10, left: 12, bottom: 11, right: 12))
        details = UDDialogStack.group([FillView.hairline(), body], spacing: 0)
        super.init(frame: .zero)
        summary.isSelectable = true
        name.setContentHuggingPriority(.required, for: .horizontal)
        status.setHuggingPriority(.required, for: .horizontal)
        let header = NSView()
        header.fill(with: UDDialogStack.row([dot, name, endpoint, status], spacing: 9), insets: NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 12))
        fill(with: BorderedBox(UDDialogStack.group([header, details], spacing: 0), radius: 11))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ state: ParallelServerState) {
        let tint = switch state.tone {
        case .running: QuickCommandTint.ai
        case .ok: UDNSColor.success
        case .failed: UDNSColor.danger
        }
        dot.color = tint
        dot.pulses = state.tone == .running
        name.text = state.name
        endpoint.text = state.endpointDisplay
        let badge: NSView = switch state.tone {
        case .running: UDLabel(state.laneStatusText, style: .label, color: tint, lines: 1)
        case .ok: UDBadgeView(chip: String(localized: "✓ 成功"), tint: tint)
        case .failed: UDBadgeView(chip: String(localized: "✕ 失败"), tint: tint)
        }
        status.show(badge)
        details.isHidden = state.tone == .running
        summary.text = state.summary

        if case .hostKeyUntrusted(let challenge) = state.failure {
            if self.challenge?.newFingerprint != challenge.newFingerprint || self.challenge == nil {
                self.challenge = challenge
                hostKey.show(HostKeyRetryCard(challenge: challenge, onTrust: onTrust))
            }
        } else {
            challenge = nil
            hostKey.show(nil)
        }
        steps.isHidden = state.steps.isEmpty
        steps.titles = (String(localized: "查看处理过程 · \(state.steps.count) 步"), String(localized: "收起处理过程"))
        if state.steps != shownSteps {
            shownSteps = state.steps
            stepList.show(UDDialogStack.group(state.steps.enumerated().map { index, step in
                let row = UDDialogStack.row([UDBadgeView(key: "\(index + 1)"), UDLabel(step, style: .note, color: UDNSColor.text2, yieldsWidth: true)], spacing: 9)
                row.alignment = .top
                return row
            }, spacing: 6))
        }
        raw.isHidden = state.lines.isEmpty
        raw.titles = (String(localized: "查看原始命令与输出"), String(localized: "收起原始命令与输出"))
        output.show(state.lines)
    }

    /// 一颗小按钮，点开才露出下面的内容。
    private final class Disclosure: NSView {
        var titles = (closed: "", open: "") { didSet { refresh() } }
        private let button = UDButtonView("", style: .secondary, height: 24)
        private let content: NSView

        init(_ body: NSView) {
            content = NSView()
            super.init(frame: .zero)
            content.fill(with: body)
            content.isHidden = true
            button.onPress = { [weak self] in
                self?.content.isHidden.toggle()
                self?.refresh()
            }
            fill(with: UDDialogStack.group([UDDialogStack.row([button, UDDialogStack.spacer()]), content], spacing: 8))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        private func refresh() {
            button.title = content.isHidden ? titles.closed : titles.open
            button.systemImage = content.isHidden ? "chevron.down" : "chevron.up"
        }
    }
}
