import AppKit
import UDesignKit
import UPaneGroups

/// 工作区中央一列：上面预览，下面终端（一条标签条加当前标签的内容）。两半紧贴，接缝是一条 1pt 横线，拖动条骑在上面、
/// 不占布局高度。拖动中的比例写进 `layoutDrag`，松手才写回 `uiState`。
final class WorkspaceCenter: SettingsSectionView {
    private let workspace: WorkspaceModel
    private let preview: NSView
    private let terminal: NSView
    private let splitter = UPaneSplitterView(orientation: .horizontal)

    init(workspace: WorkspaceModel, preview: NSView, terminal: NSView) {
        self.workspace = workspace
        self.preview = preview
        self.terminal = terminal
        super.init()
        clipsToBounds = true
        for view in [preview, terminal, splitter] {
            view.translatesAutoresizingMaskIntoConstraints = true
            view.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
            addSubview(view)
        }
        // 读的是实际生效的比例，不是存档值：存档可能来自更高的窗口，比现在的下限还小，拿它当起点手柄要先空拖一段才开始动。
        splitter.readFraction = { [weak self] in self.map { $0.bounds.height > 0 ? Double($0.topHeight / $0.bounds.height) : $0.ratio } ?? 0.5 }
        splitter.readTotalLength = { [weak self] in self?.bounds.height ?? 0 }
        splitter.writeFraction = { workspace.layoutDrag.previewRatio = WorkspaceUIState.clampedPreviewRatio($0) }
        observe { [weak self] in
            _ = self?.ratio
            self?.needsLayout = true
        }
        // 松手（或辅助功能挪了一格）后写回。
        observe(changes: { workspace.layoutDrag.previewRatio }, apply: { [weak self] in if $0 != nil { self?.commitWhenReleased() } })
    }

    override var isFlipped: Bool { true }

    private var ratio: Double { workspace.layoutDrag.previewRatio ?? workspace.uiState.previewTerminalRatio }
    private var topHeight: CGFloat { WorkspaceCenterLayout.topHeight(total: bounds.height, ratio: ratio).rounded() }

    override func layout() {
        super.layout()
        guard !bounds.isEmpty else { return }
        let top = topHeight, limits = WorkspaceCenterLayout.fractionBounds(total: bounds.height), hit = UD.Layout.dividerHitWidth
        (splitter.minFraction, splitter.maxFraction) = (limits.lowerBound, limits.upperBound)
        preview.frame = NSRect(x: 0, y: 0, width: bounds.width, height: top)
        terminal.frame = NSRect(x: 0, y: top, width: bounds.width, height: bounds.height - top)
        splitter.frame = NSRect(x: 0, y: top - (hit / 2).rounded(), width: bounds.width, height: hit)
    }

    private var committing: Task<Void, Never>?

    private func commitWhenReleased() {
        guard committing == nil else { return }
        committing = Task { [weak self] in
            while NSEvent.pressedMouseButtons & 1 != 0 { try? await Task.sleep(for: .milliseconds(30)) }
            guard let self else { return }
            committing = nil
            workspace.commitLayoutDrag()
        }
    }
}

/// 中央上下分栏的尺寸规则：两半各有一个**以 pt 计**的最小高度。
///
/// 以前只按比例 clamp（0.15…0.85），720pt 的最小窗口下预览区只剩 ~105pt，装不下
/// 「标签条 36 + 空态 + 状态条 22」。`UPaneGroupView` 给每个组的外壳是定高 frame，
/// 里面的 VStack 装不下就整体居中溢出 —— 标签条被顶出窗口顶部、空态压到状态条
/// 下面。终端区拖到底、没有终端标签时同理。
nonisolated enum WorkspaceCenterLayout {
    /// 预览区：标签条 40 + 状态条 24 + 至少一行「最近打开」标题的正文。
    static let minPreviewHeight: CGFloat = 140
    /// 终端区：标签条 40 + 几行终端 / 空态的「新建终端标签」按钮 + 凹槽底边 6。
    static let minTerminalHeight: CGFloat = 140

    /// 预览区实际高度：存档比例换算后夹进两半的最小高度之间。
    ///
    /// 窗口矮到两个下限加起来都放不下时（正常有 720pt 最小窗高，只会出现在
    /// GeometryReader 首帧之类的瞬态），各退到一半，保证 `lower <= upper`。
    static func topHeight(total: CGFloat, ratio: Double) -> CGFloat {
        guard total > 0 else { return 0 }
        let (lower, upper) = heightBounds(total: total)
        return min(max(total * CGFloat(ratio), lower), upper)
    }

    /// 拖动条可拖的比例区间，与 `topHeight` 同一套下限。
    static func fractionBounds(total: CGFloat) -> ClosedRange<Double> {
        guard total > 0 else { return 0.15...0.85 }
        let (lower, upper) = heightBounds(total: total)
        return Double(lower / total)...Double(upper / total)
    }

    private static func heightBounds(total: CGFloat) -> (lower: CGFloat, upper: CGFloat) {
        let lower = min(minPreviewHeight, total / 2)
        let upper = max(total - minTerminalHeight, total / 2)
        return (lower, upper)
    }
}
