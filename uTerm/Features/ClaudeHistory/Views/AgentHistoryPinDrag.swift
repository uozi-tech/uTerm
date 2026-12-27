import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit
import UniformTypeIdentifiers

// MARK: - 拖动置顶

extension UTType {
    /// 拖动置顶的载荷类型：只是个标记，里面没有任何东西（拖的是哪一个记在进程里的 `AgentHistoryPinDragModel`）。
    /// 只对本进程可见，拖到别的 App、终端、标签条上都不认。需在 `Info.plist` 的 `UTExportedTypeDeclarations` 里登记。
    nonisolated static let utermAgentHistoryPin = UTType(exportedAs: "com.uozi.uterm.agent-history-pin")
}

nonisolated enum AgentHistoryPinDragPayload {
    /// 不带对话内容、标题、路径、会话 ID：一个空的标记（拖动只在本 App 里移动，见 `.dragSource`）。
    static func pasteboardItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(Data(), forType: NSPasteboard.PasteboardType(UTType.utermAgentHistoryPin.identifier))
        return item
    }
}

/// 一个列表的拖动置顶状态：拖的是哪一个、此刻落在哪、各行在列表里的位置。
///
/// 拖动（`.dragSource`）没有结束回调：拖到别处松手、按 Esc 取消，`dragging` 都还留着。所以只在拖动正悬在这个列表上
/// （`isOver`，由系统的进出回调维护，会自己复位）时才画被拖的行、落点；落下时还要核对这次拖动确实是从这个列表起的
/// （`active`：最近一次开始拖动的那个列表），别的窗口的列表、上一次没落下的拖动都不算。
@MainActor
@Observable
final class AgentHistoryPinDragModel {
    /// 按下后拖过多远才起拖动（pt）。uAppKit 默认的 5pt 在侧栏里点一下行、手稍微一动就冒出预览（用户报的），放大到 12。
    static let deadZone: CGFloat = 12

    nonisolated static let space = "agentHistoryPinList"
    /// 最近一次开始拖动的那个列表。
    private static weak var active: AgentHistoryPinDragModel?

    enum Slot: Hashable {
        case strip
        case pinnedHeader
        case pinnedRow(AgentHistoryPinKey)
    }

    private(set) var dragging: AgentHistoryPinKey?
    /// 上一次松手落下的那一个（到下一次开始拖动为止）：它在新位置当场出现、旧位置当场消失，不淡入淡出（见 `AgentHistoryPinShift`）。
    private(set) var landed: AgentHistoryPinKey?
    /// 此刻落在哪；nil = 拖动不在这个列表上。
    private(set) var target: AgentHistoryPinDrop?
    var isOver: Bool { target != nil }
    /// 各个落点相关的行在列表内容里的位置（随布局变，不随滚动变）。不参与观察：只在拖动时读。
    @ObservationIgnored var frames: [Slot: CGRect] = [:]

    /// 界面画廊用：下一个建出来的列表摆成「正拖着 `dragging`、落在 `target`」的样子（拖动中的样子拍不到）。App 里始终为 nil。
    static var catalogPreset: (dragging: AgentHistoryPinKey, target: AgentHistoryPinDrop)?

    static func forList() -> AgentHistoryPinDragModel {
        let model = AgentHistoryPinDragModel()
        if let preset = catalogPreset {
            model.dragging = preset.dragging
            model.target = preset.target
        }
        return model
    }

    func begin(_ key: AgentHistoryPinKey) {
        dragging = key
        landed = nil
        settling = nil
        target = nil
        Self.active = self
    }

    /// 这一行正被拖着、悬在这个列表上：画成淡的一行。
    func isLifted(_ key: AgentHistoryPinKey) -> Bool { isOver && dragging == key }

    /// 这次拖动是这个列表起的。
    var ownsCurrentDrag: Bool { Self.active === self && dragging != nil }

    /// 落点变了、松手、离开列表时行让开 / 合拢的动画：一起滑，不跳。
    static let motion = Animation.spring(duration: 0.24, bounce: 0)

    /// 藏着的一行重新出来：等别的行（按 `motion`）差不多让开了它那一格，再很快地显出来。和让开同时显出来的话，
    /// 它的字和还没滑走的那一行的字叠在一起。
    static let reappear = Animation.easeOut(duration: 0.08).delay(0.2)

    func setTarget(_ drop: AgentHistoryPinDrop?) {
        guard target != drop else { return }
        withAnimation(Self.motion) { target = drop }
    }

    /// 刚松手的那一拍：每一行（按行 ID）松手前画在的纵坐标。行先按它挪回去，下一拍再滑到新布局的位置
    /// （见 `AgentHistoryPinDropHandler.perform`）。nil = 没在落。
    private(set) var settling: [String: CGFloat]?

    /// 松手落下：记下落的是哪一个，再结束这次拖动。`settling` 见同名属性。
    func land(_ key: AgentHistoryPinKey, settling: [String: CGFloat]? = nil) {
        landed = key
        self.settling = settling
        end()
    }

    /// 落下的第二拍：偏移归零（调用处给动画）。
    func finishSettling() {
        settling = nil
    }

    func end() {
        dragging = nil
        target = nil
        if Self.active === self { Self.active = nil }
    }

    /// 按此刻的位置算落在哪（见 `AgentHistoryPinning.drop`）。
    func drop(at location: CGPoint, pinned: [AgentHistorySessionFile], pinnedCollapsed: Bool) -> AgentHistoryPinDrop {
        guard let dragging else { return .none }
        let keys = pinned.map(AgentHistoryPinKey.init)
        let bottom: CGFloat?
        if keys.isEmpty {
            bottom = frames[.strip]?.maxY
        } else if !pinnedCollapsed, let last = keys.last, let frame = frames[.pinnedRow(last)] {
            // 位置是让出空档、收起被拖的行之前的（见 `record`），按此刻的样子挪组的下沿：让出了空档多一行，
            // 被拖的那一行收起来了少一行。光标落在空档上不会算成拖出了组、空档又收回去。
            let row = Self.previewHeight + AgentHistoryRowLayout.spacing
            let gap = previewIndex(pinned: keys) == nil ? 0 : row
            let lifted = isOver && keys.contains(dragging) ? row : 0
            bottom = frame.maxY + (keys.contains(dragging) ? Self.leaveMargin : 3) + gap - lifted
        } else {
            bottom = frames[.pinnedHeader]?.maxY
        }
        // 组折起来了、或者行还没排出来：都算在上面（落在组里就排到最后）。
        // 按「格」算：组里拖动时被拖的那一行收起来、空档跟着光标，`n` 行还是占 `n` 格，落在第几格就排第几个
        // （拿前 n - 1 格的中线比，最多排到最后）；从外面拖进来是 n 行加一格空档，拿 n 行的中线比。
        let slots = keys.contains(dragging) ? Array(keys.dropLast()) : keys
        let mids = slots.map { pinnedCollapsed ? -CGFloat.infinity : (frames[.pinnedRow($0)]?.midY ?? -CGFloat.infinity) }
        return AgentHistoryPinning.drop(at: location.y, pinnedBottom: bottom, otherRowMidYs: mids,
                                        draggedIsPinned: keys.contains(dragging))
    }

    /// 落点预览让出的空档的高度：一行。
    static let previewHeight = AgentHistoryRowLayout.rowHeight

    /// 组里的一行往下拖出「置顶」（取消置顶）要越过组的下沿多远：半行，也就是卡片大半出了组。
    /// 以前是 3pt：想拖到组里最后一格，手往下多带了一点，松手就取消了置顶、那一行跑到了下面的组里
    /// （2026-12-11 用户录屏：「置顶」的个数 6 → 5，再拖回来才是 6）。
    static let leaveMargin = AgentHistoryRowLayout.rowHeight / 2

    /// 「置顶」组里要让出空档的位置（不算被拖的那一行的第几个前面）；没有落进组里时为 nil。
    /// 组里拖动落回原处也让：被拖的那一行已经收起来了，空档就是它松手后的位置。
    func previewIndex(pinned: [AgentHistoryPinKey]) -> Int? {
        guard case .pin(let index) = target, dragging != nil else { return nil }
        return index
    }

    /// 记一个落点相关的行的位置。拖动悬在列表上时「置顶」组里的行不记：行让开是挪过去画的（`AgentHistoryPinShift`），
    /// 按挪过的位置算落点，空档就跟着光标来回跳。落点一律按让开之前的位置算。
    func record(_ frame: CGRect, for slot: Slot) {
        if case .pinnedRow = slot, isOver { return }
        frames[slot] = frame
    }
}

/// 把一个落点相关的行的位置记进 `AgentHistoryPinDragModel.frames`（列表内容的坐标）。`slot` 为 nil 不记。
struct AgentHistoryPinFrameProbe: ViewModifier {
    let drag: AgentHistoryPinDragModel
    let slot: AgentHistoryPinDragModel.Slot?

    func body(content: Content) -> some View {
        if let slot {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(AgentHistoryPinDragModel.space)) } action: {
                drag.record($0, for: slot)
            }
        } else {
            content
        }
    }
}

/// 整个列表一个落点：按位置算是进「置顶」（第几个）、拖出去（取消置顶）还是什么都不做。
/// 只认这个列表自己起的拖动（`ownsCurrentDrag`）；文件、标签页、别的列表拖过来的都不接。
///
/// 落点是垫在列表背后的一层 AppKit 视图（`AgentHistoryPinDropLayerView`），不用 SwiftUI 的 `.onDrop`：
/// `.onDrop` 收下之后要再过约 300ms 才让系统结束拖动会话，这段时间跟着光标的卡片停在原地、列表也不重画，
/// 看着就是松手后迟迟没反应（用户录屏；2026-12 macOS 27.2 实测：`.onDrop` 303ms，AppKit 的落点 1ms）。
struct AgentHistoryPinDropTarget: ViewModifier {
    let drag: AgentHistoryPinDragModel
    let pins: AgentHistoryPins?
    let pinned: [AgentHistorySessionFile]
    let pinnedCollapsed: Bool
    let layout: AgentHistoryPinShiftLayout

    func body(content: Content) -> some View {
        if let pins {
            content.background(AgentHistoryPinDropLayer(
                handler: AgentHistoryPinDropHandler(drag: drag, pins: pins, pinned: pinned,
                                                    pinnedCollapsed: pinnedCollapsed, layout: layout)))
        } else {
            content
        }
    }
}

/// 落点的判断：拖动悬在列表上的哪里、松手时改什么。位置是列表内容的坐标（`AgentHistoryPinDragModel.space`，y 向下）。
@MainActor
struct AgentHistoryPinDropHandler {
    let drag: AgentHistoryPinDragModel
    let pins: AgentHistoryPins
    let pinned: [AgentHistorySessionFile]
    let pinnedCollapsed: Bool
    /// 此刻列表的行（松手时按它记下每一行画在哪，见 `perform`）。nil = 不记，落下时直接动画。
    var layout: AgentHistoryPinShiftLayout? = nil

    /// 悬在 `location`：记下落点，返回接不接。
    @discardableResult
    func update(at location: CGPoint) -> AgentHistoryPinDrop {
        guard drag.ownsCurrentDrag else {
            drag.setTarget(nil)
            return .none
        }
        let drop = drag.drop(at: location, pinned: pinned, pinnedCollapsed: pinnedCollapsed)
        drag.setTarget(drop)
        return drop
    }

    func exit() { drag.setTarget(nil) }

    /// 在 `location` 松手：改置顶。没改（不是这个列表起的、落在不改的地方）返回 false。
    func perform(at location: CGPoint) -> Bool {
        guard drag.ownsCurrentDrag, let key = drag.dragging else { return false }
        let drop = drag.drop(at: location, pinned: pinned, pinnedCollapsed: pinnedCollapsed)
        guard drop != .none else {
            withAnimation(AgentHistoryPinDragModel.motion) { drag.land(key) }
            return false
        }
        guard let layout else {
            withAnimation(AgentHistoryPinDragModel.motion) {
                drag.land(key)
                apply(drop, key: key)
            }
            return true
        }
        // 分两拍（2026-12-11 用户：从下面拖进「置顶」松手时还有残影）。插进「置顶」、从原来那一组拿走会真的改懒栈的布局：
        // 中间那些行换了位置，带着动画改，懒栈就把它们画成旧位置淡出、新位置淡入的重影（拖得越远、隔的行越多）。
        // 第一拍不带动画改布局，每一行先按松手前画在的地方挪回去（`settling`），看着一点没动；下一拍只把这些偏移
        // 动画归零，真要挪的行（原位置拿走后下面要补上来的）滑过去，不碰布局。
        let shown = layout.drawnY(plan: layout.plan(target: drag.target, dragging: key))
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) {
            drag.land(key, settling: shown)
            apply(drop, key: key)
        }
        // 等一帧：和第一拍并进同一次更新的话，布局的改动又跟着这次的动画走了。
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) {
            withAnimation(AgentHistoryPinDragModel.motion) { drag.finishSettling() }
        }
        return true
    }

    private func apply(_ drop: AgentHistoryPinDrop, key: AgentHistoryPinKey) {
        switch drop {
        case .pin(let index): pins.place(key, at: index, visible: pinned.map(AgentHistoryPinKey.init))
        case .unpin: pins.unpin(key)
        case .none: break
        }
    }
}

struct AgentHistoryPinDropLayer: NSViewRepresentable {
    let handler: AgentHistoryPinDropHandler

    func makeNSView(context: Context) -> AgentHistoryPinDropLayerView {
        let view = AgentHistoryPinDropLayerView()
        view.handler = handler
        return view
    }

    func updateNSView(_ nsView: AgentHistoryPinDropLayerView, context: Context) {
        nsView.handler = handler
    }
}

/// 垫在列表背后、和列表内容一样大的落点。点击照常穿过（`hitTest` 返回 nil），拖放照样送到这里（系统找落点不看 `hitTest`）。
final class AgentHistoryPinDropLayerView: NSView {
    var handler: AgentHistoryPinDropHandler?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([NSPasteboard.PasteboardType(UTType.utermAgentHistoryPin.identifier)])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 与列表内容的坐标（`AgentHistoryPinDragModel.space`）同向：y 自顶部向下。
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func location(_ info: any NSDraggingInfo) -> CGPoint { convert(info.draggingLocation, from: nil) }

    private func proposal(_ info: any NSDraggingInfo) -> NSDragOperation {
        guard let handler else { return [] }
        return handler.update(at: location(info)) == .none ? [] : .move
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { proposal(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { proposal(sender) }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { handler?.exit() }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        handler?.perform(at: location(sender)) ?? false
    }
}

/// 落点那一条的位置：拖动悬在列表上时才出来。拖动的状态只在这里和 `AgentHistoryPinDragRowState` 里读——
/// 落点每变一次只重画这几处，不连带整个列表（列表那一层要按上千份记录分组，拖动时每一下都重算就掉帧）。
struct AgentHistoryPinDropStripSlot: View {
    let drag: AgentHistoryPinDragModel

    var body: some View {
        if drag.isOver {
            AgentHistoryPinDropStrip(isTargeted: drag.target == .pin(index: 0))
                .modifier(AgentHistoryPinFrameProbe(drag: drag, slot: .strip))
        }
    }
}

/// 一行在拖动置顶时的样子：被拖着、悬在列表上时，「置顶」里的那一行藏起来（空档跟着光标走，像把它从组里拿了出来），
/// 别的组里的淡下去（松手只是置顶，它还在原处）。只改透明度、不改大小：让开是 `AgentHistoryPinShift` 挪过去画的。
///
/// 藏起来、再出来都不跟着让开的动画淡出淡入（2026-12-11 用户录屏：淡到一半的字和正滑进这一格的那一行的字叠在一起）：
/// - 拖起来当场藏掉（卡片已经在光标底下了）；
/// - 没落下、行都回原位时，等占着它那一格的行让开了再出来（`AgentHistoryPinDragModel.reappear`）；
/// - 松手落进「置顶」那一拍不带动画（`AgentHistoryPinDropHandler.perform`），当场出现在空档里；
/// - 松手落回原来那一组（拖出「置顶」，取消置顶）：那一格上还画着别的行（它下面的行第二拍才滑下去给它让位置），
///   先不画（`settling` 里没有它这一行的记录：它是这一拍才有的），第二拍等让开了再出来。
struct AgentHistoryPinDragRowState: ViewModifier {
    let drag: AgentHistoryPinDragModel
    let key: AgentHistoryPinKey
    let inPinned: Bool
    /// 这一行在拍平列表里的 ID（`AgentHistoryListRow.id`）。
    let rowID: String

    func body(content: Content) -> some View {
        let lifted = drag.isLifted(key)
        let awaitsRoom = !inPinned && drag.landed == key && drag.settling.map { $0[rowID] == nil } == true
        let hidden = awaitsRoom || (lifted && inPinned)
        content
            .opacity(hidden ? 0 : (lifted ? 0.4 : 1))
            .transaction(value: hidden) { transaction in
                guard !transaction.disablesAnimations, transaction.animation != nil else { return }
                transaction.animation = hidden ? nil : AgentHistoryPinDragModel.reappear
            }
    }
}

/// 拖动置顶时各行怎么让开：按「行」算，每一行挪几行（`AgentHistoryRowLayout` 的定高行距）、空档画在哪一行上。
///
/// 只挪画出来的位置（`.offset`），不改布局：在懒栈里改行高（插一行空档、把被拖的那一行收起来），懒栈不会把下面的行
/// 滑过去，而是旧位置淡出一份、新位置淡入一份（2026-12 用户录屏逐帧看到的重影，而且要过好几帧才开始动）。
nonisolated struct AgentHistoryPinShiftLayout: Equatable {
    /// 「置顶」组里的会话（按顺序）和它们在拍平列表里的下标。组收着时为空：不让。
    let pinnedKeys: [AgentHistoryPinKey]
    let pinnedRows: [Int]
    let rowCount: Int
    /// 每一行的 ID 与在布局里的上沿（行容器坐标，见 `AgentHistoryRowLayout.yRange`）：松手时记下各行画在哪用。
    let rowIDs: [String]
    let rowTops: [CGFloat]

    init(pinnedKeys: [AgentHistoryPinKey], pinnedRows: [Int], rowCount: Int,
         rowIDs: [String] = [], rowTops: [CGFloat] = []) {
        self.pinnedKeys = pinnedKeys
        self.pinnedRows = pinnedRows
        self.rowCount = rowCount
        self.rowIDs = rowIDs
        self.rowTops = rowTops
    }

    @MainActor
    init(rows: [AgentHistoryListRow<AgentHistoryRunRow>]) {
        let layout = AgentHistoryRowLayout(rows: rows)
        self.init(generic: rows, rowTops: rows.indices.map { layout.yRange(at: $0).lowerBound })
    }

    /// 每一行此刻画在的纵坐标（布局位置加上让开挪的）。
    @MainActor
    func drawnY(plan: Plan) -> [String: CGFloat] {
        let stride = AgentHistoryRowLayout.rowHeight + AgentHistoryRowLayout.spacing
        var drawn: [String: CGFloat] = [:]
        for (index, id) in rowIDs.enumerated() where index < rowTops.count && index != plan.liftedRow {
            drawn[id] = rowTops[index] + CGFloat(Self.shift(index, in: plan)) * stride
        }
        // 组里被拖着的那一行藏着，屏幕上代替它的是空档：记空档的位置。落回组里就落在空档上——偏移为零，当场出现，
        // 别的行一动不动。记成它藏起来之前的那一格的话，松手时它先在旧位置冒出来、压着别的行一路滑到新位置
        // （2026-12-11 用户录屏）。没有空档（正拖出组）就不记：松手后组里没有这一行了。
        if let lifted = plan.liftedRow, lifted < rowIDs.count, let gap = plan.gapRow, gap < rowTops.count {
            let above = rowTops[gap] + CGFloat(Self.shift(gap, in: plan)) * stride
            drawn[rowIDs[lifted]] = above + (plan.above ? -stride : stride)
        }
        return drawn
    }

    init<Run>(generic rows: [AgentHistoryListRow<Run>], rowTops: [CGFloat] = []) {
        var keys: [AgentHistoryPinKey] = [], indices: [Int] = []
        for (index, row) in rows.enumerated() {
            guard case .file(let file, let inPinned, _) = row else { continue }
            // 「置顶」一组在最上面：出了组就不用再往下看。
            guard inPinned else { if !keys.isEmpty { break } else { continue } }
            keys.append(AgentHistoryPinKey(file))
            indices.append(index)
        }
        self.init(pinnedKeys: keys, pinnedRows: indices, rowCount: rows.count,
                  rowIDs: rows.map(\.id), rowTops: rowTops)
    }

    struct Plan: Equatable {
        /// 空档画在这一行上；`above`：画在它上面一格（否则下面一格：组是列表最后一样、后面没有行了）。
        var gapRow: Int?
        var above = true
        /// 藏起来的那一行（在组里被拖着的）：它后面的行都往上挪一行。
        var liftedRow: Int?

        static let none = Plan()
    }

    func plan(target: AgentHistoryPinDrop?, dragging: AgentHistoryPinKey?) -> Plan {
        guard let target, let dragging, !pinnedKeys.isEmpty else { return .none }
        var plan = Plan()
        plan.liftedRow = pinnedKeys.firstIndex(of: dragging).map { pinnedRows[$0] }
        guard case .pin(let index) = target else { return plan }
        let others = zip(pinnedKeys, pinnedRows).filter { $0.0 != dragging }.map(\.1)
        if index < others.count {
            plan.gapRow = others[index]
        } else if let last = others.last {
            if last + 1 < rowCount {
                plan.gapRow = last + 1
            } else {
                plan.gapRow = last
                plan.above = false
            }
        } else {
            // 组里只有被拖的这一个：空档就在它原来那一格。
            plan.gapRow = plan.liftedRow
        }
        return plan
    }

    /// 第 `row` 行往下挪几行（负数往上）。
    static func shift(_ row: Int, in plan: Plan) -> Int {
        var shift = 0
        if let gap = plan.gapRow, plan.above ? row >= gap : row > gap { shift += 1 }
        if let lifted = plan.liftedRow, row > lifted { shift -= 1 }
        return shift
    }
}

/// 挂在拍平列表的每一行上：拖动置顶悬在列表上时按 `AgentHistoryPinShiftLayout` 挪开、在让出来的那一格画空档。
/// 动画由改落点的那一处给（`AgentHistoryPinDragModel.motion`），整个列表一起滑。
///
/// 被拖的那一行在旧位置消失、在新位置出现都不淡入淡出：它在列表里已经藏起来 / 淡下去了，新位置那里空档正等着它，
/// 再淡一下就是一份重影（2026-12 用户录屏）。别的行照旧（展开 / 收起分组时淡入淡出）。
struct AgentHistoryPinShift: ViewModifier {
    let drag: AgentHistoryPinDragModel
    let index: Int
    /// 记录行是哪一个会话；组标题、跑着的会话那一行为 nil。
    let key: AgentHistoryPinKey?
    let layout: AgentHistoryPinShiftLayout
    let enabled: Bool

    /// 刚松手那一拍：这一行先回到松手前画在的地方（新出现的行没有记录，照新位置画）。
    private var settlingOffset: CGFloat? {
        guard let settling = drag.settling, index < layout.rowIDs.count, index < layout.rowTops.count,
              let shown = settling[layout.rowIDs[index]] else { return nil }
        return shown - layout.rowTops[index]
    }

    func body(content: Content) -> some View {
        if enabled {
            let plan = layout.plan(target: drag.target, dragging: drag.dragging)
            let stride = AgentHistoryRowLayout.rowHeight + AgentHistoryRowLayout.spacing
            content
                .overlay(alignment: .top) {
                    if plan.gapRow == index {
                        AgentHistoryPinDropPreview().offset(y: plan.above ? -stride : stride)
                    }
                }
                .offset(y: settlingOffset ?? CGFloat(AgentHistoryPinShiftLayout.shift(index, in: plan)) * stride)
                .transition(key != nil && (key == drag.dragging || key == drag.landed) ? .identity : .opacity)
        } else {
            content
        }
    }
}

extension AgentHistoryListRow {
    /// 记录行是哪一个会话（拖动置顶认它）；别的行为 nil。
    var pinKey: AgentHistoryPinKey? {
        if case .file(let file, _, _) = self { return AgentHistoryPinKey(file) }
        return nil
    }
}

/// 拖进「置顶」时落点那里让出的一格空档：浅灰（用户定，不用强调色）。
struct AgentHistoryPinDropPreview: View {
    var body: some View {
        RoundedRectangle(cornerRadius: AgentHistoryListStyle.platform.rowRadius, style: .continuous)
            .fill(UD.fillSoft)
            .frame(height: AgentHistoryRowLayout.rowHeight)
            .frame(maxWidth: .infinity)
            .transition(.opacity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// 还没有置顶的会话、正拖着一个会话时列表顶上那一条：「拖到这里置顶」，拖到上面时高亮。
struct AgentHistoryPinDropStrip: View {
    let isTargeted: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "pin")
                .font(.system(size: 11, weight: .medium))
            Text(AgentHistoryText.dropToPin)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(isTargeted ? UD.accentInk : UD.text3)
        .frame(maxWidth: .infinity)
        .frame(height: 30)
        .background { RoundedRectangle(cornerRadius: 6).fill(isTargeted ? UD.accentSoft : UD.fillSoft) }
        // 盖在列表上（不占位置）：底下垫一层不透明的，免得透出下面那一行的字。
        .background { RoundedRectangle(cornerRadius: 6).fill(UD.card) }
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
    }
}

/// 拖动置顶时跟着光标的那一行：不透明、带阴影的卡片（不然字直接叠在别的行上，两行重影读不清）。
struct AgentHistorySessionRowPreview: View {
    let history: AgentHistoryModel
    let file: AgentHistorySessionFile
    var showsTool = false
    /// 列表里这一行有多宽：卡片同宽，拖起来不缩小。量到之前用 `AgentHistoryPinDragPreview.width`。
    var width: CGFloat? = nil

    var body: some View {
        AgentHistorySessionRow(history: history, file: file, metadata: history.metadata[file.path],
                               showsTool: showsTool, isSelected: false)
            .frame(width: width ?? AgentHistoryPinDragPreview.width, alignment: .leading)
            .modifier(AgentHistoryPinDragPreview())
    }
}

/// 拖动置顶时跟着光标的那张卡片：不透明的底、细描边、阴影（同 Mac 列表里拖起来的行）。
struct AgentHistoryPinDragPreview: ViewModifier {
    static let width: CGFloat = 260

    func body(content: Content) -> some View {
        content
            .background { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(UD.card) }
            .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(UD.border) }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            // 设计库最轻的一档（卡片 / 行悬停）：浅色 0.10 / 半径 4 / 下移 2，深色随外观加重。
            .udShadow(.sm)
            // 留够阴影淡完的地方（2.5 倍半径再加下移的 2），不然图的边上会切出一条直边。
            .padding(12)
    }
}
