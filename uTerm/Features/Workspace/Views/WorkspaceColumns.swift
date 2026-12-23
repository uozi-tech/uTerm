import UDesignKit
import SwiftUI
import AppKit

/// 三栏的列宽范围。两端都有约束：上限见 `WorkspaceColumns` 的不等式；下限要装得下栏里最窄的一档内容，
/// 装不下时内容会居中溢出，压到中栏、又被卡缘裁掉（Agent 栏由 `AgentSidebarNarrowWidthTests` 守）。
nonisolated enum WorkspaceColumnLayout {
    static let sidebarRange = 160.0...320.0
    static let inspectorRange = 220.0...420.0
}

/// 自绘三栏布局（替代 NavigationSplitView + .inspector）：
/// `[文件 sidebar | 可拖分隔 | 中央 | 可拖分隔 | Agent inspector]`。
/// sidebar / inspector 可折叠（带动画）；列宽存在 `uiState` 里，拖动中的现值在 `drag`（只有这里读），松手 `onDragEnded` 写回。
///
/// 分区方案 v3.2：三栏同在**一张主内容卡**里（调用方套 `.udCard()`），同为卡面色，
/// 栏间各一条 1pt 竖线（`ColumnResizer`，兼拖拽命中区）；收起的栏连同它的线一起消失，
/// 卡缘直接闭合。
///
/// 列宽几何约束（沿用旧 NavigationSplitView 的不等式，保证 center ≥ 480）：
///   sidebar.max(320) + inspector.max(420) + center.min(480) = 1220 ≤ windowMin(1280)。
struct WorkspaceColumns<Sidebar: View, Center: View, Inspector: View>: View {
    let sidebarVisible: Bool
    let inspectorVisible: Bool
    /// 存档的列宽（`uiState`）。拖动中读 `drag` 里的现值。
    let sidebarWidth: Double
    let inspectorWidth: Double
    let drag: WorkspaceLayoutDrag
    let onDragEnded: () -> Void
    private let sidebar: Sidebar
    private let center: Center
    private let inspector: Inspector

    init(sidebarVisible: Bool,
         inspectorVisible: Bool,
         sidebarWidth: Double,
         inspectorWidth: Double,
         drag: WorkspaceLayoutDrag,
         onDragEnded: @escaping () -> Void,
         @ViewBuilder sidebar: () -> Sidebar,
         @ViewBuilder center: () -> Center,
         @ViewBuilder inspector: () -> Inspector) {
        self.sidebarVisible = sidebarVisible
        self.inspectorVisible = inspectorVisible
        self.sidebarWidth = sidebarWidth
        self.inspectorWidth = inspectorWidth
        self.drag = drag
        self.onDragEnded = onDragEnded
        self.sidebar = sidebar()
        self.center = center()
        self.inspector = inspector()
    }

    var body: some View {
        let liveSidebar = drag.sidebarWidth ?? sidebarWidth
        let liveInspector = drag.inspectorWidth ?? inspectorWidth
        HStack(spacing: 0) {
            if sidebarVisible {
                sidebar
                    .frame(width: liveSidebar)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                ColumnResizer(width: Binding(get: { liveSidebar }, set: { drag.sidebarWidth = $0 }),
                              range: WorkspaceColumnLayout.sidebarRange, sign: 1, onEnded: onDragEnded)
            }

            center
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if inspectorVisible {
                ColumnResizer(width: Binding(get: { liveInspector }, set: { drag.inspectorWidth = $0 }),
                              range: WorkspaceColumnLayout.inspectorRange, sign: -1, onEnded: onDragEnded)
                inspector
                    .frame(width: liveInspector)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 列间可拖分隔条（分区方案 v3.2 第 4 条）：卡内 1pt `UD.border` 竖线（两侧同为卡面色），
/// 线上骑一条 7pt 透明命中区（线两侧各 3pt），悬停 / 拖动时线转浅 accent（`UD.accentDivider`）。全局坐标拖动调
/// 列宽（`sign` = +1 左 sidebar 往右拖变宽 / −1 右 inspector 往右拖变窄），clamp 到 range。
///
/// `appearance: .gap` 用于两侧靠底色差分开的场合（SFTP 表格 | 检视器抬升块）：占一条 6pt
/// 卡面间隙、不画线，悬停浮出 2×24 的 `text4` 把手、拖动时转 accent（设计稿 `EdgeResizer`）。
struct ColumnResizer: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    let sign: Double
    var appearance: SplitterHandle.Appearance = .line
    /// 松手。拖动中每个事件都写 `width`，持久化的那一份等这里再写（见 `WorkspaceLayoutDrag`）。
    var onEnded: (() -> Void)? = nil

    @State private var startWidth: Double?
    @State private var hovering = false
    @Environment(\.layoutDirection) private var layoutDirection

    /// 画廊 / 测试用：非 nil 时分隔条一律按这个悬停状态画（合成鼠标事件点不稳 SwiftUI 的悬停）。App 里恒为 nil。
    static var catalogHot: Bool?

    @ViewBuilder
    private var indicator: some View {
        let hot = Self.catalogHot ?? (hovering || startWidth != nil)
        switch appearance {
        case .line:
            PaneDividerLine(axis: .vertical, hot: hot)
        case .gap:
            Capsule()
                .fill(startWidth != nil ? UD.accentInk : UD.text4)
                .frame(width: 2, height: 24)
                .opacity(hot ? 1 : 0)
                .animation(UDPaneDividerHighlight.animation, value: hot)
                .frame(width: UD.Layout.wellGap)
                .frame(maxHeight: .infinity)
                .allowsHitTesting(false)
        }
    }

    var body: some View {
        indicator
            .overlay {
                Rectangle()
                    .fill(Color.white.opacity(0.001))   // α>0 才接收鼠标
                    .frame(width: appearance == .line ? UD.Layout.dividerHitWidth : UD.Layout.wellGap)
                    .contentShape(Rectangle())
                    // 光标交给 SwiftUI 按命中区管：`NSCursor.set()` 快速拖出 7pt 的条时会变回箭头，
                    // 离开时还会改掉别的视图的光标。
                    .pointerStyle(.columnResize)
                    .onHover { inside in hovering = inside }
                    .gesture(
                        // 全局坐标：分隔条自身随列宽移动，用 .local 会让 origin 在
                        // 光标下漂移、列宽抖动（同 SplitterHandle 的处理）。
                        DragGesture(coordinateSpace: .global)
                            .onChanged { value in
                                if startWidth == nil { startWidth = width }
                                let base = startWidth ?? width
                                let rtlSign: Double = layoutDirection == .rightToLeft ? -1 : 1
                                let delta = Double(value.translation.width) * sign * rtlSign
                                width = min(range.upperBound, max(range.lowerBound, base + delta))
                            }
                            .onEnded { _ in
                                startWidth = nil
                                onEnded?()
                            }
                    )
                    .accessibilityLabel(Text("调整列宽"))
                    .accessibilityAddTraits(.allowsDirectInteraction)
            }
            // 悬停时的 3pt 线与 7pt 命中区都伸出布局的 1pt、压到两侧的栏上。排在它后面的栏（Code 标签页右边的终端、
            // 带底色的面板）会把伸过去那半边盖掉：标题行旁边 3pt、往下只剩 2pt，在标题行底下错一个台阶。
            // 提到兄弟视图之上，线从上到下一样宽（`CodeTabDividerTests`）。
            .zIndex(1)
    }
}

/// 卡内 1pt 分隔线本体（`UDPaneDivider` 加悬停态）：静息 `UD.border`，`hot` 时转浅 accent
/// （`UD.accentDivider`，accent 的 50%；实色太抢眼，2026-11-26）。只画线、不接收鼠标 —— 命中区由调用方叠。
struct PaneDividerLine: View {
    enum Axis { case vertical, horizontal }
    /// 悬停 / 拖动时线的粗细。
    static let hotThickness: CGFloat = UDPaneDividerHighlight.thickness
    let axis: Axis
    let hot: Bool

    var body: some View {
        Rectangle()
            .fill(UD.border)
            .frame(width: axis == .vertical ? 1 : nil,
                   height: axis == .horizontal ? 1 : nil)
            .frame(maxWidth: axis == .horizontal ? .infinity : nil,
                   maxHeight: axis == .vertical ? .infinity : nil)
            // 悬停 / 拖动时淡入一条 3pt 的浅 accent（1pt 太细、不像能拖，实机反馈）。只画在
            // overlay 里，布局仍按 1pt 算，两侧的栏不会跟着挤动。
            .overlay {
                UDPaneDividerHighlight(axis == .vertical ? .vertical : .horizontal, active: hot)
            }
            .allowsHitTesting(false)
    }
}
