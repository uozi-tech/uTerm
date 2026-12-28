import AppKit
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
/// 拖到别处松手、按 Esc 取消，`dragging` 都还留着。所以只在拖动正悬在这个列表上
/// （`isOver`，由系统的进出回调维护，会自己复位）时才画被拖的行、落点；落下时还要核对这次拖动确实是从这个列表起的
/// （`active`：最近一次开始拖动的那个列表），别的窗口的列表、上一次没落下的拖动都不算。
@MainActor
final class AgentHistoryPinDragModel {
    /// 按下后拖过多远才起拖动（pt）。uAppKit 默认的 5pt 在侧栏里点一下行、手稍微一动就冒出预览（用户报的），放大到 12。
    static let deadZone: CGFloat = 12

    /// 拖的是哪个、落在哪变了：列表照着挪行（`AgentHistoryListTable`）。
    var onChange: () -> Void = {}
    /// 最近一次开始拖动的那个列表。
    private static weak var active: AgentHistoryPinDragModel?

    enum Slot: Hashable {
        case strip
        case pinnedHeader
        case pinnedRow(AgentHistoryPinKey)
    }

    private(set) var dragging: AgentHistoryPinKey?
    /// 上一次松手落下的那一个（到下一次开始拖动为止）：它在新位置当场出现、旧位置当场消失，不淡入淡出。
    private(set) var landed: AgentHistoryPinKey?
    /// 此刻落在哪；nil = 拖动不在这个列表上。
    private(set) var target: AgentHistoryPinDrop?
    var isOver: Bool { target != nil }
    /// 各个落点相关的行在列表内容里的位置（随布局变，不随滚动变）。
    var frames: [Slot: CGRect] = [:]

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

    /// 落点变了、松手、离开列表时行让开 / 合拢要多久：一起滑，不跳。
    static let motion: TimeInterval = 0.24
    /// 藏着的一行重新出来：等别的行差不多让开了它那一格，再很快地显出来。和让开同时显出来的话，
    /// 它的字和还没滑走的那一行的字叠在一起。
    static let reappearDelay: TimeInterval = 0.2
    static let reappear: TimeInterval = 0.08

    func setTarget(_ drop: AgentHistoryPinDrop?) {
        guard target != drop else { return }
        target = drop
        onChange()
    }

    /// 刚松手：每一行（按行 ID）松手前画在的纵坐标，列表从这里滑到新布局的位置。nil = 没在落。
    private(set) var settling: [String: CGFloat]?

    /// 松手落下：记下落的是哪一个，再结束这次拖动。`settling` 见同名属性。
    func land(_ key: AgentHistoryPinKey, settling: [String: CGFloat]? = nil) {
        landed = key
        self.settling = settling
        end()
    }

    /// 列表已经按 `settling` 摆好了。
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

    /// 记一个落点相关的行的位置。拖动悬在列表上时「置顶」组里的行不记：行让开是挪过去画的，
    /// 按挪过的位置算落点，空档就跟着光标来回跳。落点一律按让开之前的位置算。
    func record(_ frame: CGRect, for slot: Slot) {
        if case .pinnedRow = slot, isOver { return }
        frames[slot] = frame
    }
}

/// 落点的判断：拖动悬在列表上的哪里、松手时改什么。位置是列表内容的坐标（y 向下）。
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
        let shown = drop == .none ? nil : layout.map { $0.drawnY(plan: $0.plan(target: drag.target, dragging: key)) }
        drag.land(key, settling: shown)
        apply(drop, key: key)
        drag.onChange()
        return drop != .none
    }

    private func apply(_ drop: AgentHistoryPinDrop, key: AgentHistoryPinKey) {
        switch drop {
        case .pin(let index): pins.place(key, at: index, visible: pinned.map(AgentHistoryPinKey.init))
        case .unpin: pins.unpin(key)
        case .none: break
        }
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

    /// 与列表内容的坐标同向：y 自顶部向下。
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

extension AgentHistoryListRow {
    /// 记录行是哪一个会话（拖动置顶认它）；别的行为 nil。
    var pinKey: AgentHistoryPinKey? {
        if case .file(let file, _, _) = self { return AgentHistoryPinKey(file) }
        return nil
    }
}
