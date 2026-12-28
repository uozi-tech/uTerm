import AppKit
import UDesignKit

/// 三栏的列宽范围。两端都有约束：上限见 `WorkspaceColumns` 的不等式；下限要装得下栏里最窄的一档内容，
/// 装不下时内容会溢出，压到中栏、又被卡缘裁掉（Agent 栏由 `AgentSidebarNarrowWidthTests` 守）。
nonisolated enum WorkspaceColumnLayout {
    static let sidebarRange = 160.0...320.0
    static let inspectorRange = 220.0...420.0
}

/// 工作区的三栏：文件树 | 预览与终端 | Agent，同在一张卡里，栏间各一条 1pt 竖线（`ColumnDivider`）。两侧的栏可以收起，
/// 收起时连同它的线一起消失。列宽存在 `uiState` 里，拖动中的现值写在 `layoutDrag`，松手才写回（存档只在那时重拼一次）。
///
/// 列宽约束（保证中栏至少 480）：文件树最宽 320 + Agent 最宽 420 + 480 = 1220，小于窗口最小宽度 1280。
final class WorkspaceColumns: SettingsSectionView {
    init(workspace: WorkspaceModel, sidebar: @escaping () -> NSView, center: NSView, inspector: @escaping () -> NSView) {
        super.init()
        let drag = workspace.layoutDrag
        let left = SidePane(edge: .leading, sidebar), right = SidePane(edge: .trailing, inspector)
        func divider(_ range: ClosedRange<Double>, sign: CGFloat, _ pane: SidePane, _ resize: @escaping (Double) -> Void) -> ColumnDivider {
            let divider = ColumnDivider(range: range.lowerBound...range.upperBound, sign: sign, width: { pane.width }, resize: { resize($0) })
            divider.onEnded = { workspace.commitLayoutDrag() }
            return divider
        }
        let leftLine = divider(WorkspaceColumnLayout.sidebarRange, sign: 1, left) { drag.sidebarWidth = $0 }
        let rightLine = divider(WorkspaceColumnLayout.inspectorRange, sign: -1, right) { drag.inspectorWidth = $0 }
        center.setContentHuggingPriority(.init(1), for: .horizontal)
        center.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let row = NSStackView.columns([left, leftLine, center, rightLine, right])
        row.detachesHiddenViews = true
        fill(with: row)
        observe { left.width = drag.sidebarWidth ?? workspace.uiState.sidebarWidth }
        observe { right.width = drag.inspectorWidth ?? workspace.uiState.inspectorWidth }
        observe(distinct: { workspace.uiState.leftSidebarVisible }, apply: { left.setShown($0, divider: leftLine) })
        observe(distinct: { workspace.uiState.rightInspectorPresented }, apply: { right.setShown($0, divider: rightLine) })
    }

    /// 能收起的一栏：内容保持原来的宽度，从外侧滑进滑出。第一次露出时才建内容。
    private final class SidePane: NSView {
        var width: CGFloat = 0 {
            didSet {
                guard width != oldValue else { return }
                contentWidth.constant = width
                if isShown { paneWidth.constant = width }
            }
        }
        private let edge: NSLayoutConstraint.Attribute
        private let make: () -> NSView
        private var content: NSView?
        private var isShown = false
        private lazy var paneWidth = widthAnchor.constraint(equalToConstant: 0)
        private lazy var contentWidth = holder.widthAnchor.constraint(equalToConstant: 0)
        private let holder = NSView()

        init(edge: NSLayoutConstraint.Attribute, _ make: @escaping () -> NSView) {
            self.edge = edge
            self.make = make
            super.init(frame: .zero)
            clipsToBounds = true
            isHidden = true
            holder.translatesAutoresizingMaskIntoConstraints = false
            addSubview(holder)
            NSLayoutConstraint.activate([
                paneWidth, contentWidth, holder.topAnchor.constraint(equalTo: topAnchor), holder.bottomAnchor.constraint(equalTo: bottomAnchor),
                edge == .leading ? holder.trailingAnchor.constraint(equalTo: trailingAnchor) : holder.leadingAnchor.constraint(equalTo: leadingAnchor),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func setShown(_ shown: Bool, divider: NSView) {
            guard shown != isShown else { return divider.isHidden = !shown }
            isShown = shown
            if shown {
                if content == nil {
                    let view = make()
                    content = view
                    holder.fill(with: view)
                }
                isHidden = false
            }
            divider.isHidden = !shown
            let target = shown ? width : 0
            guard window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
                paneWidth.constant = target
                isHidden = !shown
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                paneWidth.animator().constant = target
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated { if let self { self.isHidden = !self.isShown } }
            }
        }
    }
}
