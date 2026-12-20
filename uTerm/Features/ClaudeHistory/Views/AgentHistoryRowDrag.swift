import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit
import UniformTypeIdentifiers

// MARK: - 行几何与容器级拖拽源

/// 侧栏拍平列表在 Mac 上的定高行几何：悬停跟踪（`RowHoverTracker`）与容器级拖拽源
/// （`AgentHistoryRowDragLayerView`）共用同一份坐标算术，行高改一次两层一起对。
///
/// Mac 上 `.run` / `.file` 定高 30pt，`.header` 定高 26pt + 顶部 4pt 内距 = 30pt，
/// `.pinDropAnchor` 高度 0pt（前后仍各占 `LazyVStack` 的 2pt 间距），`AgentHistoryListFooter` 排在所有行之后不影响行偏移。
struct AgentHistoryRowLayout {
    static let spacing: CGFloat = 2
    static let rowHeight: CGFloat = AgentHistoryListStyle.platform.rowMinHeight
    static let headerHeight: CGFloat = AgentHistoryListStyle.platform.headerHeight + 4
    static let anchorHeight: CGFloat = 0

    let rows: [AgentHistoryListRow<AgentHistoryRunRow>]
    let anchorIndex: Int?

    init(rows: [AgentHistoryListRow<AgentHistoryRunRow>]) {
        self.rows = rows
        self.anchorIndex = rows.firstIndex(where: \.isPinDropAnchor)
    }

    /// 第 `index` 行在行容器自身坐标系（y 自顶部向下）里的纵坐标区间。
    func yRange(at index: Int) -> ClosedRange<CGFloat> {
        let stride = Self.rowHeight + Self.spacing
        let minY: CGFloat
        if let anchor = anchorIndex, index > anchor {
            minY = CGFloat(anchor) * stride + Self.spacing + CGFloat(index - anchor - 1) * stride
        } else {
            minY = CGFloat(index) * stride
        }
        let h: CGFloat = rows[index].isPinDropAnchor ? Self.anchorHeight : Self.rowHeight
        return minY...(minY + h)
    }

    /// 落点纵坐标 `y` 命中哪一行下标；落在容器外、行间距或零高锚点上返回 nil。
    func index(atY y: CGFloat) -> Int? {
        guard y >= 0, !rows.isEmpty else { return nil }
        let stride = Self.rowHeight + Self.spacing
        if let anchor = anchorIndex {
            let anchorY = CGFloat(anchor) * stride
            if y < anchorY {
                let i = Int((y / stride).rounded(.down))
                guard i >= 0, i < anchor, y - CGFloat(i) * stride < Self.rowHeight else { return nil }
                return i
            }
            let afterAnchorStart = anchorY + Self.spacing
            guard y >= afterAnchorStart else { return nil }
            let offset = y - afterAnchorStart
            let rel = Int((offset / stride).rounded(.down))
            let i = anchor + 1 + rel
            guard i < rows.count, offset - CGFloat(rel) * stride < Self.rowHeight else { return nil }
            return i
        } else {
            let i = Int((y / stride).rounded(.down))
            guard i >= 0, i < rows.count, y - CGFloat(i) * stride < Self.rowHeight else { return nil }
            return i
        }
    }

    /// 给 `RowHoverTracker` 用的几何闭包：只命中会话行与未落盘运行中行（组标题与落点锚不触发行悬停）。
    var hoverGeometry: RowGeometry {
        let layout = self
        return RowGeometry { y, _ in
            guard let i = layout.index(atY: y) else { return nil }
            switch layout.rows[i] {
            case .file, .run: return layout.rows[i].id
            case .header, .pinDropAnchor: return nil
            }
        }
    }

    /// 落点纵坐标 `y` 命中的可拖动会话行（只有 `.file` 能拖进 / 拖出置顶）。
    func draggableFile(atY y: CGFloat) -> (file: AgentHistorySessionFile, showsTool: Bool, yRange: ClosedRange<CGFloat>)? {
        guard let i = index(atY: y) else { return nil }
        guard case .file(let file, _, let showsTool) = rows[i] else { return nil }
        return (file, showsTool, yRange(at: i))
    }
}

/// 整表**一个**带位移死区的拖拽源：取代逐行 `.dragSource`。
///
/// 逐行 `.dragSource` 每滚动露出一行就常驻一个 `DragSourceProbeView` + 一个 `AppKitPlatformViewHost` +
/// 一个 `NSEvent` 本地监视器（滚过 200 行后整棵树攒出上百个 NSView，帧尾 9~13ms）。
/// 换成整表一个透明层（同 `RowClickLayerView` / `RowHoverTrackerView`）：
/// - 整份列表恒为 1 个 NSView + 1 个本地事件监视器，与行数无关；
/// - 拖过 `deadZone`（12pt）才起 `NSDraggingSession` 且此时才按需渲染 `AgentHistorySessionRowPreview`；
/// - 命中测试完全透明（`hitTest` 返回 nil）、原样放行事件，不干扰点击、右键菜单与滚动。
final class AgentHistoryRowDragLayerView: NSView, NSDraggingSource {
    struct DragHit {
        let file: AgentHistorySessionFile
        let showsTool: Bool
        let rowRect: CGRect
    }

    /// 死区阈值（默认 12pt，见 `AgentHistoryPinDragModel.deadZone`）。
    var deadZone: CGFloat = AgentHistoryPinDragModel.deadZone
    /// 列表隐藏（搜索覆盖）或窗口有浮层时关掉监视响应。
    var isEnabled = true
    /// 按落点纵坐标（容器坐标系，y 自顶向下）与容器宽度查命中的可拖行。
    var hitTestRow: ((_ y: CGFloat, _ width: CGFloat) -> DragHit?)?
    /// 按下时核对这一行此刻能不能起拖（例如正在原地重命名就不起拖）。
    var canBegin: (AgentHistorySessionFile) -> Bool = { _ in true }
    /// 鼠标在一行会话上按下了（还没松手、也还不知道是点还是拖）：列表趁这会儿先读它的记录。
    var onPress: (AgentHistorySessionFile) -> Void = { _ in }
    /// 跨过死区时创建载荷并标记 `pinDrag.begin`。
    var makeItem: (AgentHistorySessionFile) -> NSPasteboardItem? = { _ in nil }
    /// 跨过死区时懒渲染跟手预览卡片。
    var makeImage: (_ hit: DragHit, _ scale: CGFloat) -> NSImage? = { _, _ in nil }

    /// 进行中的拖拽会话保活引用，保证 `draggingSession(_:endedAt:operation:)` 一定送到。
    static var inFlight: Set<AgentHistoryRowDragLayerView> = []

    /// 单测替身：真实 `beginDraggingSession` 会卡在 AppKit 拖拽事件循环里。
    var startSession: ((_ file: AgentHistorySessionFile, _ item: NSDraggingItem, _ event: NSEvent) -> Void)?

    private struct PendingPress {
        let hit: DragHit
        let windowPoint: NSPoint
    }

    private var monitor: Any?
    private var pending: PendingPress?

    var isObserving: Bool { monitor != nil }

    /// 与 SwiftUI / `RowHoverTrackerView` / `DropInfo` 同向：y 自顶部向下增长。
    override var isFlipped: Bool { true }

    /// 对命中测试完全透明。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeMonitor()
        } else if monitor == nil {
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
            monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                self?.observe(event)
                return event
            }
        }
    }

    func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pending = nil
    }

    private func observe(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            pending = nil
            guard isEnabled, event.window === window, !event.modifierFlags.contains(.control) else { return }
            let local = convert(event.locationInWindow, from: nil)
            guard bounds.intersection(visibleRect).contains(local),
                  let hit = hitTestRow?(local.y, bounds.width),
                  canBegin(hit.file) else { return }
            pending = PendingPress(hit: hit, windowPoint: event.locationInWindow)
            if event.clickCount == 1 { onPress(hit.file) }
        case .leftMouseDragged:
            guard isEnabled, let press = pending, event.window === window else { return }
            let now = event.locationInWindow
            guard hypot(now.x - press.windowPoint.x, now.y - press.windowPoint.y) >= deadZone else { return }
            pending = nil
            beginDrag(hit: press.hit, with: event, pressedAt: press.windowPoint)
        default:
            pending = nil
        }
    }

    /// 跟着光标的那张卡片（见 `AgentHistoryDragGhost`）。
    let ghost = AgentHistoryDragGhost()

    /// 起拖时卡片在这个视图里的位置：盖在被拖的那一行上，挪过按下到此刻鼠标走的那一段。
    func cardFrame(for hit: DragHit, size: CGSize, pressedAt start: NSPoint, now: NSPoint) -> CGRect {
        let from = convert(start, from: nil)
        let to = convert(now, from: nil)
        let center = CGPoint(x: hit.rowRect.midX + to.x - from.x, y: hit.rowRect.midY + to.y - from.y)
        return CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
    }

    private func beginDrag(hit: DragHit, with event: NSEvent, pressedAt start: NSPoint) {
        guard let item = makeItem(hit.file) else { return }
        let image = makeImage(hit, window?.backingScaleFactor ?? 2)
        let frame = cardFrame(for: hit, size: image?.size ?? CGSize(width: 1, height: 1),
                              pressedAt: start, now: event.locationInWindow)
        // 交给系统的拖动图是 1×1 的透明点：卡片我们自己画在一块面板里（系统把拖动图画成半透明的）。
        let dragItem = NSDraggingItem(pasteboardWriter: item)
        dragItem.setDraggingFrame(CGRect(x: frame.midX, y: frame.midY, width: 1, height: 1),
                                  contents: AgentHistoryDragGhost.blankDragImage)
        Self.inFlight.insert(self)
        if let startSession {
            Self.inFlight.remove(self)
            startSession(hit.file, dragItem, event)
        } else {
            if let image, let window {
                ghost.show(image, at: window.convertToScreen(convert(frame, to: nil)),
                           cursor: window.convertPoint(toScreen: event.locationInWindow), above: window)
            }
            let session = beginDraggingSession(with: [dragItem], event: event, source: self)
            // 没落下（拖到别处松手、按 Esc）时系统要把拖动图「飞回」原处才结束会话；图是个透明点，飞回只是白等，
            // 卡片会停在松手的地方几百毫秒。
            session.animatesToStartingPositionsOnCancelOrFail = false
        }
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        ghost.follow(NSEvent.mouseLocation)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        ghost.close()
        Self.inFlight.remove(self)
    }
}

/// 拖动置顶时跟着光标的那张卡片，画在自己的一块无边框面板里，不交给系统当拖动图画。
///
/// 系统把拖动图（`NSDraggingItem` 的图）画成半透明的：卡片本身的底不透明（`AgentHistoryPinDragPreview`），
/// 拖起来底下那一行的字还是透上来，两行字叠在一起（2026-12-11 用户录屏）。面板里画出来就是它本来的样子。
/// 这里拖动源是 AppKit 的，位置跟着拖动会话的回调走，不用轮询。
@MainActor
final class AgentHistoryDragGhost {
    private(set) var panel: NSPanel?
    /// 光标到面板左下角的距离（屏幕坐标）：拖动中保持不变。
    private var grab = CGSize.zero

    /// 交给系统的拖动图：一个透明点。
    static let blankDragImage = NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }

    /// 在 `frame`（屏幕坐标）画出卡片；`cursor` 是此刻光标的位置，`window` 是列表所在的窗口（卡片浮在它上面）。
    func show(_ image: NSImage, at frame: CGRect, cursor: NSPoint, above window: NSWindow?) {
        close()
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        // 阴影在卡片的图里（四周留了边）。
        panel.hasShadow = false
        // 落点由系统按光标底下的窗口找：面板不能挡在中间。
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let view = NSImageView(frame: NSRect(origin: .zero, size: frame.size))
        view.image = image
        view.imageScaling = .scaleNone
        panel.contentView = view
        panel.setFrame(frame, display: true)
        if let window {
            panel.level = NSWindow.Level(rawValue: window.level.rawValue + 1)
            window.addChildWindow(panel, ordered: .above)
        } else {
            panel.level = .floating
            panel.orderFrontRegardless()
        }
        grab = CGSize(width: cursor.x - frame.minX, height: cursor.y - frame.minY)
        self.panel = panel
    }

    /// 光标到了 `cursor`（屏幕坐标）：卡片跟过去。
    func follow(_ cursor: NSPoint) {
        panel?.setFrameOrigin(NSPoint(x: cursor.x - grab.width, y: cursor.y - grab.height))
    }

    func close() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        self.panel = nil
    }
}

struct AgentHistoryRowDragLayer: NSViewRepresentable {
    let enabled: Bool
    let layout: AgentHistoryRowLayout
    let history: AgentHistoryModel
    let pinDrag: AgentHistoryPinDragModel
    let canBegin: (AgentHistorySessionFile) -> Bool
    let onPress: (AgentHistorySessionFile) -> Void

    func makeNSView(context: Context) -> AgentHistoryRowDragLayerView {
        let view = AgentHistoryRowDragLayerView()
        configure(view, colorScheme: context.environment.colorScheme)
        return view
    }

    func updateNSView(_ nsView: AgentHistoryRowDragLayerView, context: Context) {
        configure(nsView, colorScheme: context.environment.colorScheme)
    }

    static func dismantleNSView(_ nsView: AgentHistoryRowDragLayerView, coordinator: ()) {
        nsView.removeMonitor()
    }

    private func configure(_ view: AgentHistoryRowDragLayerView, colorScheme: ColorScheme) {
        view.deadZone = AgentHistoryPinDragModel.deadZone
        view.isEnabled = enabled
        let layout = layout
        let history = history
        let pinDrag = pinDrag
        view.hitTestRow = { y, width in
            guard let hit = layout.draggableFile(atY: y) else { return nil }
            let rect = CGRect(x: 0, y: hit.yRange.lowerBound,
                              width: width, height: hit.yRange.upperBound - hit.yRange.lowerBound)
            return AgentHistoryRowDragLayerView.DragHit(file: hit.file, showsTool: hit.showsTool, rowRect: rect)
        }
        view.canBegin = canBegin
        view.onPress = onPress
        view.makeItem = { file in
            pinDrag.begin(AgentHistoryPinKey(file))
            return AgentHistoryPinDragPayload.pasteboardItem()
        }
        view.makeImage = { hit, scale in
            let preview = AgentHistorySessionRowPreview(
                history: history, file: hit.file, showsTool: hit.showsTool,
                width: hit.rowRect.width > 0 ? hit.rowRect.width : nil)
                .environment(\.colorScheme, colorScheme)
            let renderer = ImageRenderer(content: preview)
            renderer.scale = scale
            return renderer.nsImage
        }
    }
}

struct AgentHistoryRowDragModifier: ViewModifier {
    let enabled: Bool
    let layout: AgentHistoryRowLayout
    let history: AgentHistoryModel
    let pinDrag: AgentHistoryPinDragModel
    let canBegin: (AgentHistorySessionFile) -> Bool
    let onPress: (AgentHistorySessionFile) -> Void

    func body(content: Content) -> some View {
        if enabled || history.pins != nil {
            content.background(
                AgentHistoryRowDragLayer(enabled: enabled, layout: layout, history: history,
                                         pinDrag: pinDrag, canBegin: canBegin, onPress: onPress)
            )
        } else {
            content
        }
    }
}
