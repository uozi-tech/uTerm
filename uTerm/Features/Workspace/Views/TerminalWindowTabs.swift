import AppKit
import SwiftUI
import UDesignKit
import UPaneGroups
import UniformTypeIdentifiers

/// 所有终端窗口共用的一份拖拽状态：标签从一个窗口的标签条拖到另一个窗口时，那边才看得到「正在拖哪个」。
@MainActor
enum TerminalTabDrag {
    static let state = UPaneDragState()
}

/// 终端区标签条画在哪：终端窗口的标题栏里（让出红绿灯、空白处拖窗），或工作区窗口终端区的卡片顶上。
enum TerminalTabBarPlacement { case titleBar, card }

/// 终端窗口的标题栏：红绿灯右边起一条窗口级标签条（`UWindowTabStrip`，同浏览器），后面紧跟「＋」，右端是跟着
/// 当前标签走的按钮。空白处拖动窗口、双击按系统设置缩放（`WindowDragHandle`）；标签、按钮自己吃鼠标。
///
/// 只认标签 id（`TerminalTabStrip`）：终端窗口里 SSH 与本机两种标签混在一条上，各自的样子由 `descriptor` 给
///（`TerminalTabsModel.stripDescriptor`）。
struct TerminalWindowTabBar<NewTab: View, Trailing: View, TabMenu: View>: View {
    var placement: TerminalTabBarPlacement = .titleBar
    let windowID: UUID
    let strip: TerminalTabStrip
    /// 一个标签的样子。在 chip 自己的 body 里求值。
    let descriptor: (UUID) -> UPaneTabDescriptor
    /// 标签条上的 ×：关一整个标签（调用方决定要不要先确认）。
    let onRequestCloseTab: (UUID) -> Void
    /// 别的窗口的标签拖进来（`slot` 是落位）。nil = 不收别处的标签。
    var onReceiveTab: ((_ tabID: UUID, _ slot: UPaneReorderSlot) -> Void)? = nil
    /// 拖着标签松手（屏幕坐标、有没有落点接住）。没接住 = 拖出成新窗口。
    var onDragEnded: ((_ tabID: UUID, _ screenPoint: NSPoint, _ accepted: Bool) -> Void)? = nil
    @ViewBuilder let newTab: () -> NewTab
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let tabMenu: (UUID) -> TabMenu

    @State private var isFullScreen = false

    /// 标签条高度 = 标题栏高度（红绿灯按它居中，`WorkspaceWindowChrome.selfDrawnTitleBarHeight`）。
    static var height: CGFloat { 38 }
    /// 红绿灯占的宽度。全屏时系统把它们收进顶上的浮层，不用让。
    static var trafficLightsWidth: CGFloat { 76 }

    var body: some View {
        switch placement {
        case .titleBar:
            row(leading: isFullScreen ? 8 : Self.trafficLightsWidth, height: Self.height)
                .background(WindowDragHandle(fill: WS.canvasNSColor))
                .background(WindowFullScreenReader(isFullScreen: $isFullScreen))
        case .card:
            row(leading: 4, height: WorkspacePaneHeaderLayout.height)
        }
    }

    private func row(leading: CGFloat, height: CGFloat) -> some View {
        HStack(spacing: 4) {
            Color.clear.frame(width: leading, height: 1)
            UWindowTabStrip(
                stripID: windowID,
                tabIDs: strip.order,
                activeTabID: strip.activeID,
                dragType: .utermTabID,
                height: height,
                // 标题栏里：活动标签画成内容卡色，按在标签上不拖窗口（`UPaneGroupStyle.inTitleBar`）。
                inTitleBar: placement == .titleBar,
                descriptor: descriptor,
                onActivate: { strip.activeID = $0 },
                onRequestClose: onRequestCloseTab,
                onMove: { id, slot in
                    guard strip.order.contains(id) else {
                        onReceiveTab?(id, slot)
                        return
                    }
                    strip.move(id, to: slot)
                    strip.activeID = id
                },
                onDragEnded: onDragEnded,
                tabMenu: tabMenu)
            .layoutPriority(1)
            newTab()
            Spacer(minLength: 24)
            HStack(spacing: 4) { trailing() }
        }
        .padding(.trailing, 8)
        .frame(height: height)
        .frame(maxWidth: .infinity)
    }
}

extension TerminalTabsModel {
    /// 标签条上一个标签的样子：取它**活动窗格**的样子（`pane`）；分了屏的图标换成分屏记号，悬停列出每一格，
    /// 任何一格改了没存就算改了没存。不是本模型的标签为 nil。
    func stripDescriptor(_ id: UUID, pane: (UPaneTab<Payload>) -> UPaneTabDescriptor) -> UPaneTabDescriptor? {
        guard let tab = tab(id), let front = tab.groups.activeTab ?? tab.groups.allTabs.first else { return nil }
        let base = pane(front)
        let panes = tab.groups.allTabs
        guard panes.count > 1 else { return base }
        let titles = panes.map { pane($0).title }.joined(separator: "\n")
        let icon: UPaneTabIcon
        if case .none = base.icon { icon = .system("rectangle.split.2x1") } else { icon = base.icon }
        return UPaneTabDescriptor(title: base.title, icon: icon, accentColor: base.accentColor,
                                  leadingDot: base.leadingDot, isDirty: panes.contains { pane($0).isDirty },
                                  help: titles)
    }
}

/// 当前标签的内容：它的分屏树（组标签条隐藏，一个组一个窗格）。只挂当前标签：切走的标签里的终端不画
///（surface 留在会话上，切回来接着画，同以前 `.activeTabPerGroup` 只挂前台标签）。
struct TerminalTabsArea<Payload, Content: View, Placeholder: View>: View {
    let tabs: TerminalTabsModel<Payload>
    let background: SwiftUI.Color
    @ViewBuilder let content: (UPaneTab<Payload>, Bool) -> Content
    let onRequestClose: (UPaneTab<Payload>) -> Void
    /// 画不画活动格的那圈强调色：拿这个标签里的所有窗格判断。缺省一直画。
    var showsActiveGroupRing: ([Payload]) -> Bool = { _ in true }
    /// 用不用凹槽（窗格内容从卡片外缘往里缩一圈）：拿这个标签里的所有窗格判断。缺省都用。
    var usesWells: ([Payload]) -> Bool = { _ in true }
    /// 别处拖进来的东西（预览区的文件标签）落到某一格的投放区。
    var foreignDropTypes: [UTType] = []
    var onForeignDrop: (_ providers: [NSItemProvider], _ groupID: UUID, _ zone: UPaneGroups.PaneDropZone) -> Bool = {
        _, _, _ in false
    }
    @ViewBuilder let placeholder: () -> Placeholder

    var body: some View {
        if let tab = tabs.activeTab {
            UPaneGroupArea(
                model: tab.groups,
                dragType: .utermTabID,
                stripHeight: 0,
                showsSplitButton: false,
                showsActiveGroupRing: showsActiveGroupRing(tab.groups.allTabs.map(\.payload)),
                descriptor: { _ in UPaneTabDescriptor(title: "") },
                content: content,
                emptyGroup: { _ in background },
                onRequestClose: onRequestClose,
                foreignDropTypes: foreignDropTypes,
                onForeignDrop: onForeignDrop)
            .uPaneGroupTabStrip(.hidden)
            .uPaneGroupStyle(.card)
            .uPaneGroupWells(usesWells(tab.groups.allTabs.map(\.payload)))
            .id(tab.id)
        } else {
            placeholder()
        }
    }
}

/// 窗口是不是全屏（标题栏让不让红绿灯）。
struct WindowFullScreenReader: NSViewRepresentable {
    @Binding var isFullScreen: Bool

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = { value in
            if isFullScreen != value { isFullScreen = value }
        }
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onChange = { value in
            if isFullScreen != value { isFullScreen = value }
        }
    }

    final class ReaderView: NSView {
        var onChange: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        isolated deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                    [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                })
            }
            report()
        }

        private func report() {
            onChange?(window?.styleMask.contains(.fullScreen) ?? false)
        }
    }
}
