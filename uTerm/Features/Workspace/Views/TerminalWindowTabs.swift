import AppKit
import SwiftUI
import UDesignKit
import UniformTypeIdentifiers
import UPaneGroups

/// 所有终端窗口共用的一份拖拽状态：标签从一个窗口的标签条拖到另一个窗口时，那边才看得到「正在拖哪个」。
@MainActor
enum TerminalTabDrag {
    static let state = UPaneDragState()
}

/// 终端区标签条画在哪：终端窗口的标题栏里（让出红绿灯、空白处拖窗），或工作区窗口终端区的卡片顶上。
enum TerminalTabBarPlacement { case titleBar, card }

/// 终端窗口的标题栏：红绿灯右边起一条窗口级标签条（同浏览器），后面紧跟「＋」，右端是跟着当前标签走的按钮。
/// 空白处拖动窗口、双击按系统设置缩放（`WindowDragHandle`）；标签、按钮自己吃鼠标。
///
/// 只认标签 id（`TerminalTabStrip`）：终端窗口里 SSH 与本机两种标签混在一条上，各自的样子由 `descriptor` 给
///（`TerminalTabsModel.stripDescriptor`）。
final class TerminalTabBar: SettingsSectionView {
    let tabs: UTabStripView
    /// 标签条高度 = 标题栏高度（红绿灯按它居中，`WorkspaceWindowChrome.selfDrawnTitleBarHeight`）。
    static let height: CGFloat = 38
    /// 红绿灯占的宽度。全屏时系统把它们收进顶上的浮层，不用让。
    static let trafficLightsWidth: CGFloat = 76

    private let placement: TerminalTabBarPlacement
    private let lead = NSView()
    private var leadWidth: NSLayoutConstraint!

    /// - Parameters:
    ///   - descriptor: 一个标签的样子，在每枚标签自己的观察里求值。
    ///   - onRequestCloseTab: 标签条上的 ×：关一整个标签（调用方决定要不要先确认）。
    ///   - onReceiveTab: 别的窗口的标签拖进来（`slot` 是落位）。nil = 不收别处的标签。
    ///   - onDragEnded: 拖着标签松手（屏幕坐标、有没有落点接住）。没接住 = 拖出成新窗口。
    init(placement: TerminalTabBarPlacement = .titleBar, windowID: UUID, strip: TerminalTabStrip, descriptor: @escaping (UUID) -> UPaneTabDescriptor, onRequestCloseTab: @escaping (UUID) -> Void,
         onReceiveTab: ((_ tabID: UUID, _ slot: UPaneReorderSlot) -> Void)? = nil, onDragEnded: ((_ tabID: UUID, _ screenPoint: NSPoint, _ accepted: Bool) -> Void)? = nil,
         newTab: NSView, trailing: NSView, tabMenu: @escaping (UUID) -> NSMenu?) {
        self.placement = placement
        let height = placement == .titleBar ? Self.height : WorkspacePaneHeaderLayout.height
        tabs = UTabStripView(stripID: windowID, dragType: .utermTabID, height: height, style: placement == .titleBar ? .titleBar : .card, dragState: TerminalTabDrag.state)
        super.init()
        tabs.descriptor = descriptor
        tabs.onActivate = { strip.activeID = $0 }
        tabs.onRequestClose = onRequestCloseTab
        tabs.onMove = { id, slot in
            guard strip.order.contains(id) else {
                onReceiveTab?(id, slot)
                return
            }
            strip.move(id, to: slot)
            strip.activeID = id
        }
        tabs.onDragEnded = onDragEnded
        tabs.menuProvider = tabMenu
        observe { [tabs] in tabs.show(strip.order.map { .init(id: $0) }, activeTabID: strip.activeID) }

        if placement == .titleBar { fill(with: WindowDragHandle.DragView(fill: WS.canvasNSColor)) }
        let gap = UDDialogStack.spacer()
        gap.widthAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
        // 空白处不接鼠标，落到下面的拖动手柄上。
        let row = PassthroughRow(filling: [lead, tabs, newTab, gap, trailing], spacing: 4)
        leadWidth = lead.widthAnchor.constraint(equalToConstant: 4)
        leadWidth.isActive = true
        fill(with: row, insets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 8))
        _ = pinned(height: height)
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] { on(name) { [weak self] in self?.placeLead() } }
        placeLead()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        placeLead()
    }

    private func placeLead() {
        guard placement == .titleBar else { return }
        leadWidth.constant = window?.styleMask.contains(.fullScreen) == true ? 8 : Self.trafficLightsWidth
    }
}

/// 一行控件，空白处的鼠标落到下面那层。
final class PassthroughRow: NSStackView {
    convenience init(filling views: [NSView], spacing: CGFloat) {
        self.init(views: views)
        distribution = .fill
        self.spacing = spacing
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard let hit, hit !== self, type(of: hit) != NSView.self, !(hit is NSStackView) else { return nil }
        return hit
    }
}

/// 标题栏、标签条右端的小图标按钮。
final class WindowIconButton: NSView {
    let button: UDIconButtonView
    private let badge = SlotView()
    private var count = 0

    init(_ symbol: String, _ help: String, onPress: @escaping () -> Void = {}) {
        button = UDIconButtonView(systemImage: symbol, side: 26, onPress: onPress)
        super.init(frame: .zero)
        fill(with: button)
        badge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badge)
        NSLayoutConstraint.activate([badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 5), badge.topAnchor.constraint(equalTo: topAnchor, constant: -3)])
        setContentHuggingPriority(.required, for: .horizontal)
        self.help = help
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 悬停提示；去掉括号里的快捷键就是读屏念的名字。
    var help = "" {
        didSet {
            button.toolTip = help
            button.accessibilityName = help.range(of: "（").map { String(help[..<$0.lowerBound]) } ?? help
        }
    }

    var isSelected = false {
        didSet {
            button.style = isSelected ? .filled : .plain
            button.setAccessibilitySelected(isSelected)
        }
    }

    /// 右上角的个数，0 不画。
    var badgeCount: Int {
        get { count }
        set {
            guard newValue != count else { return }
            count = newValue
            badge.show(newValue > 0 ? UDBadgeView(count: newValue, accent: true) : nil)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : button }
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
///（surface 留在会话上，切回来接着画）。
final class TerminalTabsAreaView<Payload>: SettingsSectionView {
    private struct Shown: Equatable {
        let tab: UUID?
        let usesWells: Bool
    }

    /// - Parameters:
    ///   - usesWells: 用不用凹槽（窗格内容从卡片外缘往里缩一圈）：拿这个标签里的所有窗格判断。缺省都用。
    ///   - foreignDropTypes: 别处拖进来的东西（预览区的文件标签）落到某一格的投放区。
    init(tabs: TerminalTabsModel<Payload>, content: @escaping (UPaneTab<Payload>, ActivePaneGate) -> NSView, onRequestClose: @escaping (UPaneTab<Payload>) -> Void,
         usesWells: @escaping ([Payload]) -> Bool = { _ in true }, foreignDropTypes: [UTType] = [],
         onForeignDrop: @escaping (_ pasteboard: NSPasteboard, _ groupID: UUID, _ zone: UPaneGroups.PaneDropZone) -> Bool = { _, _, _ in false }, placeholder: @escaping () -> NSView = { TerminalBackgroundView() }) {
        super.init()
        observe(distinct: { Shown(tab: tabs.activeTab?.id, usesWells: tabs.activeTab.map { usesWells($0.groups.allTabs.map(\.payload)) } ?? false) }, apply: { [weak self] shown in
            guard let self else { return }
            subviews.forEach { $0.removeFromSuperview() }
            guard let tab = tabs.activeTab else { return fill(with: placeholder()) }
            // 活动格不画强调色框（2026-11-30 用户定，同 iOS）；窗格之间的轮廓照画。
            let area = UPaneGroupView(model: tab.groups, dragType: .utermTabID, style: .card, stripHeight: 0, showsTabStrip: false, wells: shown.usesWells, showsActiveGroupRing: false,
                                      showsSplitButton: false, dragState: TerminalTabDrag.state)
            area.content = content
            area.emptyGroup = { _ in TerminalBackgroundView() }
            area.onRequestClose = onRequestClose
            area.foreignDropTypes = foreignDropTypes
            area.onForeignDrop = onForeignDrop
            fill(with: area)
        })
    }
}
