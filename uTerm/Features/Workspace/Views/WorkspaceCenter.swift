import UDesignKit
import SwiftUI

/// 工作区中央列：上预览 / 下终端。原生 VSplitView 的分隔条无法染色、在暗色下
/// 渲染成刺眼黑线，故改为自绘：上下两半 spacing 0 紧贴，同在主内容卡里、同为卡面色，
/// 接缝是一条 1pt `UD.border` 横线（分区方案 v3.2 第 3 条）。可拖的 `SplitterHandle`
/// （`.line` 外观）以 overlay + `.position` 浮在接缝上、7pt 命中区骑跨边界 —— 不占布局
/// 高度，所以不会在状态条下方撑出一段「死空」把状态文字顶高；悬停时线转 accent。
/// 拖动中的比例写进 `WorkspaceLayoutDrag.previewRatio`（只有这里读），松手才写回 `WorkspaceUIState.previewTerminalRatio`
/// 持久化：每个指针事件都写 `uiState` 的话，整个窗口根视图每帧都要重算。
struct WorkspaceCenter: View {
    let workspace: WorkspaceModel
    let server: ServerProfile
    /// 请求关闭某文件**标签**（含脏文件确认，由 WorkspaceWindowView 提供）。
    let onRequestCloseTab: (UUID) -> Void

    var body: some View {
        GeometryReader { geo in
            let total = geo.size.height
            let drag = workspace.layoutDrag
            let ratio = drag.previewRatio ?? workspace.uiState.previewTerminalRatio
            let topHeight = WorkspaceCenterLayout.topHeight(total: total, ratio: ratio)
            let bounds = WorkspaceCenterLayout.fractionBounds(total: total)
            let fractionBinding = ratioBinding(total: total, topHeight: topHeight, ratio: ratio, drag: drag)

            VStack(spacing: 0) {
                // 预览区自己是一整套编辑组区域（标签拖拽 / 分屏 / 投放高亮都在
                // `UPaneGroupArea` 里），不再需要工作区级的拖拽源与投放回调。
                PreviewArea(model: workspace.filePreviewModel,
                            onRequestClose: onRequestCloseTab)
                    .frame(height: topHeight)
                // 终端区：顶上一条标签条（每个标签里一棵分屏树），下面是当前标签的内容。
                VStack(spacing: 0) {
                    TerminalAreaTabBar(windowID: workspace.tabStripID, workspace: workspace, server: server)
                    TerminalArea(workspace: workspace, server: server)
                }
                .frame(maxHeight: .infinity)
            }
            // 拖动条浮在接缝上：center 落在 y=topHeight，7pt 高骑跨边界（上 3pt 压在
            // 非交互的状态条底缘、下 3pt 压在 tab 条顶缘），仅 1pt 线可见。
            .overlay(alignment: .topLeading) {
                SplitterHandle(orientation: .horizontal,
                               fraction: fractionBinding,
                               totalLength: total,
                               minFraction: bounds.lowerBound,
                               maxFraction: bounds.upperBound,
                               appearance: .line,
                               onDragEnded: { workspace.commitLayoutDrag() })
                    .frame(width: geo.size.width)
                    .position(x: geo.size.width / 2, y: topHeight)
            }
        }
    }

    /// 拖动条的比例。读的是**实际生效**的比例而不是存档值：存档可能来自更高的窗口 / 旧的
    /// 纯比例 clamp，比现在的下限还小。拿它当拖拽起点，手柄要先空拖一段才开始动。
    /// 读值要用量出来的高度，所以是个函数，不是直接绑 `previewTerminalRatio`。
    /// 读的是**实际生效**的比例而不是存档值：存档可能来自更高的窗口 / 旧的纯比例 clamp，比现在的下限还小，
    /// 拿它当拖拽起点，手柄要先空拖一段才开始动。拖动中只写 `layoutDrag`（松手才落进 `uiState`，见
    /// `WorkspaceLayoutDrag`），整窗根视图不跟着每帧重算。
    private func ratioBinding(total: CGFloat, topHeight: CGFloat, ratio: Double,
                              drag: WorkspaceLayoutDrag) -> Binding<Double> {
        Binding(get: { total > 0 ? Double(topHeight / total) : ratio },
                set: { drag.previewRatio = WorkspaceUIState.clampedPreviewRatio($0) })
    }
}

/// 中央上下分栏的尺寸规则：两半各有一个**以 pt 计**的最小高度。
///
/// 以前只按比例 clamp（0.15…0.85），720pt 的最小窗口下预览区只剩 ~105pt，装不下
/// 「标签条 36 + 空态 + 状态条 22」。`UPaneGroupArea` 给每个组的外壳是定高 frame，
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
