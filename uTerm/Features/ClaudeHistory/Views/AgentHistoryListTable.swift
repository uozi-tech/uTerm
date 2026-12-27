import AppKit
import SwiftUI
import UDesignKit

/// 会话列表的行：按组拍平，跑着的会话在它那一行上标着状态，能拖进 / 拖出「置顶」。
///
/// 行是定高的（`AgentHistoryRowLayout`），位置直接算出来，不用自动布局；只给看得见的几十行建视图，滚出去的收回来重用。
/// 拖动置顶时行让开是挪过去画的，松手后从画着的地方滑到新位置，动画自己一帧一帧算（`Motion`）。
final class AgentHistoryListTable: NSView {
    typealias Row = AgentHistoryListRow<AgentHistoryRunRow>

    private static let padding: CGFloat = 6
    /// 看得见的范围上下多备的一截：滚动时先有行再露出来。
    private static let overscan: CGFloat = 96

    private let history: AgentHistoryModel
    private let running: AgentHistoryRunning?
    private let grouping: () -> AgentHistoryGrouping
    private let renaming: AgentHistoryRenaming
    private let onResume: ((AgentHistorySessionFile) -> Void)?
    private let onDelete: (AgentHistorySessionFile) -> Void

    private let scroll = NSScrollView()
    private let document = Document()
    private let dropLayer = AgentHistoryPinDropLayerView()
    private let dragLayer = AgentHistoryRowDragLayerView()
    private let gap = FillView(NSColor(UD.fillSoft))
    private let strip = AgentHistoryPinDropStrip()
    private let footer: AgentHistoryListFooter
    let drag = AgentHistoryPinDragModel.forList()

    private var rows: [Row] = []
    private var geometry = AgentHistoryRowLayout(rows: [])
    private var shift = AgentHistoryPinShiftLayout(pinnedKeys: [], pinnedRows: [], rowCount: 0)
    private var runs: [AgentHistoryRunRow] = []
    private var groups: [AgentHistoryGroup] = []
    private var runsByPath: [String: AgentHistoryRunRow] = [:]
    private var hostStatus: [String: CodeRunStatus] = [:]
    private var pinKeys: [AgentHistoryPinKey] = []

    private var visible: [String: NSView] = [:]
    private var spareRows: [AgentHistoryRowView] = []
    private var spareHeaders: [AgentHistoryGroupHeaderView] = []
    private var motion: Motion?
    /// 藏着的一行几时开始重新显出来（见 `AgentHistoryPinDragModel.reappearDelay`）。
    private var reappearing: [String: TimeInterval] = [:]
    private var link: CADisplayLink?

    private var observations: [UDObservation] = []
    private var pendingReveal: AgentHistoryReveal?
    /// 选中的跑着的会话那份记录还没露出来（它那一组收着、还没列到）：列表变了再试。
    private var pendingRunReveal: String?
    private var lastSelectedRun: String?
    private var lastLeadingGroup: String?

    init(history: AgentHistoryModel, running: AgentHistoryRunning?, grouping: @escaping () -> AgentHistoryGrouping, reveal: @escaping () -> AgentHistoryReveal?,
         renaming: AgentHistoryRenaming, onResume: ((AgentHistorySessionFile) -> Void)?, onDelete: @escaping (AgentHistorySessionFile) -> Void) {
        self.history = history
        self.running = running
        self.grouping = grouping
        self.renaming = renaming
        self.onResume = onResume
        self.onDelete = onDelete
        footer = AgentHistoryListFooter(history: history)
        super.init(frame: .zero)

        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        // 展开 / 收起分组时内容高度在变，滚动条一会儿出现一会儿消失，看着像列表在跳；侧栏不显示滚动条。
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .allowed
        scroll.documentView = document
        scroll.contentView.postsBoundsChangedNotifications = true
        fill(with: scroll)
        for view in [dropLayer, dragLayer, gap, strip, footer] as [NSView] { document.addSubview(view) }
        gap.wantsLayer = true
        gap.layer?.cornerRadius = AgentHistoryRowView.radius
        gap.layer?.masksToBounds = true
        gap.setAccessibilityElement(false)
        gap.isHidden = true
        strip.isHidden = true
        document.rows = { [weak self] in self?.accessibleRows ?? [] }
        document.onHover = { [weak self] in self?.hover(at: $0) }

        drag.onChange = { [weak self] in self?.dragChanged() }
        dragLayer.canBegin = { [weak self] in self?.history.pins != nil && self?.renaming.editing?.path != $0.path }
        // 跑着的会话那一行点了是回它的终端，不读记录。
        dragLayer.onPress = { [weak self] in if self?.runsByPath[$0.path] == nil { self?.history.prefetch($0) } }
        dragLayer.makeItem = { [weak self] in
            self?.drag.begin(AgentHistoryPinKey($0))
            return AgentHistoryPinDragPayload.pasteboardItem()
        }
        dragLayer.makeImage = { [weak self] hit, scale in self?.card(for: hit, scale: scale) }

        observations = [
            UDObservation { [weak self] in self?.reload() },
            UDObservation(reading: { reveal() }) { [weak self] request in
                self?.pendingReveal = request
                self?.tryReveal()
            },
        ]
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        center.addObserver(self, selector: #selector(scrollEnded), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 数据

    private func reload() {
        let runs = running?.rows() ?? []
        let snapshot = history.listSnapshot
        let listed = history.groups(by: grouping())
        // 跑着的会话不另起一块：有记录的在那一行上；还没有记录行的（刚开的新会话）在它那一组的最上面，
        // 哪一组都对不上的才在列表最顶上。
        let placement = AgentHistoryRunPlacement(runs: runs, path: \.path, directory: \.directory, tool: \.tool, groups: listed)
        self.runs = runs
        groups = AgentHistoryListing.liftingNewRuns(listed, placement: placement, status: { $0.status.read() })
        runsByPath = placement.inList
        hostStatus = snapshot.hostRunStatuses
        let pinned = listed.first?.kind == .pinned ? listed[0].files : [], pins = history.pins
        rows = AgentHistoryListing.rows(groups: groups, placement: placement, tool: \.tool, collapsed: history.collapsedGroups, isMultiTool: history.isMultiTool,
                                        pinDropAnchor: pins != nil && pinned.isEmpty)
        geometry = AgentHistoryRowLayout(rows: rows)
        shift = AgentHistoryPinShiftLayout(rows: rows)
        dropLayer.handler = pins.map {
            AgentHistoryPinDropHandler(drag: drag, pins: $0, pinned: pinned, pinnedCollapsed: history.collapsedGroups.contains(AgentHistoryGroup.pinnedID), layout: shift)
        }
        let settling = drag.settling
        drag.finishSettling()
        let keys = pins?.keys ?? []
        // 置顶、取消置顶、松手：行滑过去。别的（展开收起、换分组、重列）当场换好。
        let moved = keys != pinKeys && !visible.isEmpty
        pinKeys = keys
        arrange(animated: moved || settling != nil, from: settling?.mapValues { $0 + Self.padding })
        for (id, view) in visible { if let row = rowIndex[id] { bind(view, to: rows[row], placement: placement) } }
        self.placement = placement

        let selected = runs.first(where: \.isSelected)?.path, leading = placement.groupID(ofLeading: \.isSelected)
        if selected != lastSelectedRun {
            lastSelectedRun = selected
            pendingRunReveal = selected
        }
        if leading != lastLeadingGroup {
            lastLeadingGroup = leading
            if let leading, history.collapsedGroups.contains(leading) {
                expand(leading)
                // 自己改的这一下观察不到，接着重算。
                return reload()
            }
        }
        tryReveal()
        tryRevealRun()
    }

    private var placement: AgentHistoryRunPlacement<AgentHistoryRunRow>?
    private var rowIndex: [String: Int] = [:]

    private func expand(_ id: String) {
        guard history.collapsedGroups.contains(id) else { return }
        history.collapsedGroups.remove(id)
    }

    /// 选中了一个跑着的会话（重启后还原、新会话对上了记录……）：它那一组收着就打开，滚到看得见。
    private func tryRevealRun() {
        guard let path = pendingRunReveal, let id = AgentHistoryListing.groupID(ofRecord: path, in: groups) else { return }
        pendingRunReveal = nil
        guard history.collapsedGroups.contains(id) else { return }
        expand(id)
        reload()
        scrollTo(id == AgentHistoryGroup.pinnedID ? Row.pinnedRecordID(path) : path, atTop: false)
    }

    /// 定位到终端当前目录那一组：展开它并滚过去。还没列到它就等列表变了再试。
    private func tryReveal() {
        guard let request = pendingReveal, grouping() == .project, let id = AgentHistoryListing.groupID(containing: request.directory, in: groups) else { return }
        pendingReveal = nil
        if history.collapsedGroups.contains(id) {
            expand(id)
            reload()
        }
        scrollTo(id, atTop: true)
    }

    private func scrollTo(_ id: String, atTop: Bool) {
        guard let index = rowIndex[id] else { return }
        layoutSubtreeIfNeeded()
        let range = geometry.yRange(at: index), rect = NSRect(x: 0, y: range.lowerBound + Self.padding, width: 1, height: range.upperBound - range.lowerBound)
        guard atTop else { return _ = document.scrollToVisible(rect) }
        let limit = max(0, document.frame.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(limit, rect.minY)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    // MARK: - 摆

    private struct Motion {
        let start: TimeInterval
        /// 每一行（按 ID）开始时偏离新位置多少。
        let offsets: [String: CGFloat]

        func remaining(_ now: TimeInterval) -> CGFloat {
            let t = min(1, max(0, (now - start) / AgentHistoryPinDragModel.motion))
            return CGFloat(pow(1 - t, 3))
        }
    }

    private var plan: AgentHistoryPinShiftLayout.Plan { shift.plan(target: drag.target, dragging: drag.dragging) }
    private var stride: CGFloat { AgentHistoryRowLayout.rowHeight + AgentHistoryRowLayout.spacing }

    private func target(_ index: Int, _ plan: AgentHistoryPinShiftLayout.Plan) -> CGFloat {
        geometry.yRange(at: index).lowerBound + Self.padding + CGFloat(AgentHistoryPinShiftLayout.shift(index, in: plan)) * stride
    }

    private func dragChanged() {
        if drag.settling != nil { return reload() }
        arrange(animated: true)
    }

    /// 按此刻的数据和拖动把行摆好。`from`：每一行从哪里滑过来，没给就从此刻画着的地方。
    private func arrange(animated: Bool, from start: [String: CGFloat]? = nil) {
        let now = CACurrentMediaTime(), plan = plan
        let old = start ?? visible.mapValues(\.frame.minY)
        rowIndex = Dictionary(rows.indices.map { (rows[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        var offsets: [String: CGFloat] = [:]
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            for (id, y) in old {
                guard let index = rowIndex[id] else { continue }
                let offset = y - target(index, plan)
                if abs(offset) > 0.5 { offsets[id] = offset }
            }
        }
        motion = offsets.isEmpty ? nil : Motion(start: now, offsets: offsets)
        updateHidden(plan, landedFrom: start, now: now)

        let gapRow = plan.gapRow
        gap.isHidden = gapRow == nil
        if let gapRow { gap.frame = rowFrame(y: target(gapRow, plan) + (plan.above ? -stride : stride)) }
        let anchor = drag.isOver ? geometry.anchorIndex : nil
        strip.isHidden = anchor == nil
        strip.isTargeted = drag.target == .pin(index: 0)
        if let anchor { strip.frame = rowFrame(y: geometry.yRange(at: anchor).lowerBound + Self.padding) }
        recordDropFrames(anchor)
        needsLayout = true
        tile()
        if motion != nil || !reappearing.isEmpty { startLink() }
    }

    private func rowFrame(y: CGFloat) -> NSRect {
        NSRect(x: Self.padding, y: y, width: max(0, document.bounds.width - Self.padding * 2), height: AgentHistoryRowLayout.rowHeight)
    }

    /// 落点按行让开之前的位置算。
    private func recordDropFrames(_ anchor: Int?) {
        for (key, index) in zip(shift.pinnedKeys, shift.pinnedRows) { drag.record(rowFrame(y: geometry.yRange(at: index).lowerBound + Self.padding), for: .pinnedRow(key)) }
        if let index = rowIndex[AgentHistoryGroup.pinnedID] { drag.record(rowFrame(y: geometry.yRange(at: index).lowerBound + Self.padding), for: .pinnedHeader) }
        if let anchor { drag.record(rowFrame(y: geometry.yRange(at: anchor).lowerBound + Self.padding), for: .strip) }
    }

    private var liftedRows: Set<String> = []

    /// 被拖着、悬在列表上时，「置顶」里的那一行藏起来（空档跟着光标走，像把它从组里拿了出来）。
    /// 藏掉是当场的；重新出来要等占着它那一格的行让开（松手落进「置顶」的除外：空档正等着它）。
    private func updateHidden(_ plan: AgentHistoryPinShiftLayout.Plan, landedFrom start: [String: CGFloat]?, now: TimeInterval) {
        let next = Set(plan.liftedRow.map { [rows[$0].id] } ?? [])
        for id in liftedRows.subtracting(next) where start == nil && rowIndex[id] != nil { reappearing[id] = now + AgentHistoryPinDragModel.reappearDelay }
        // 拖出「置顶」：它落回原来那一组的那一格上还画着别的行。
        if let start, let landed = drag.landed, let row = rows.first(where: { $0.pinKey == landed }), case .file(_, false, _) = row, start[row.id] == nil {
            reappearing[row.id] = now + AgentHistoryPinDragModel.reappearDelay
        }
        next.forEach { reappearing[$0] = nil }
        liftedRows = next
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { reappearing = [:] }
    }

    private func alpha(_ id: String, _ row: Row, now: TimeInterval) -> CGFloat {
        if liftedRows.contains(id) { return 0 }
        if let start = reappearing[id] { return min(1, max(0, (now - start) / AgentHistoryPinDragModel.reappear)) }
        // 别的组里的淡下去：松手只是置顶，它还在原处。
        if let key = row.pinKey, drag.isLifted(key) { return 0.4 }
        return 1
    }

    override func layout() {
        super.layout()
        let view = scroll.contentView.bounds, content = layoutHeight
        let footerHeight = footer.height(width: view.width - Self.padding * 2)
        let size = NSSize(width: view.width, height: max(view.height, Self.padding * 2 + content + (footerHeight > 0 ? footerHeight + AgentHistoryRowLayout.spacing : 0)))
        if document.frame.size != size { document.setFrameSize(size) }
        dropLayer.frame = document.bounds
        dragLayer.frame = NSRect(x: Self.padding, y: Self.padding, width: max(0, size.width - Self.padding * 2), height: content)
        footer.frame = NSRect(x: Self.padding, y: Self.padding + content + AgentHistoryRowLayout.spacing, width: max(0, size.width - Self.padding * 2), height: footerHeight)
        if gap.frame.width != dragLayer.frame.width { for view in [gap, strip] as [NSView] { view.frame.size.width = dragLayer.frame.width } }
        tile()
    }

    private var layoutHeight: CGFloat { rows.isEmpty ? 0 : geometry.yRange(at: rows.count - 1).upperBound }

    /// 给看得见的行备好视图、放到此刻的位置，滚出去的收回来。
    private func tile() {
        let view = scroll.contentView.bounds
        guard view.height > 0, document.bounds.width > 0 else { return }
        let now = CACurrentMediaTime(), plan = plan, remaining = motion?.remaining(now) ?? 0
        let area = view.insetBy(dx: 0, dy: -Self.overscan)
        let first = max(0, Int((area.minY - Self.padding) / stride) - 1), last = min(rows.count - 1, Int((area.maxY - Self.padding) / stride) + 1)
        var keep: Set<String> = []
        if first <= last {
            for index in first...last {
                let row = rows[index]
                guard !row.isPinDropAnchor else { continue }
                keep.insert(row.id)
                let cell = visible[row.id] ?? make(row)
                let frame = rowFrame(y: target(index, plan) + (motion?.offsets[row.id] ?? 0) * remaining)
                if cell.frame != frame { cell.frame = frame }
                let alpha = alpha(row.id, row, now: now)
                if cell.alphaValue != alpha { cell.alphaValue = alpha }
            }
        }
        for id in visible.keys where !keep.contains(id) { recycle(id) }
        footer.isInView = footer.frame.height > 0 && footer.frame.intersects(view)
        if remaining == 0 { motion = nil }
        reappearing = reappearing.filter { now < $0.value + AgentHistoryPinDragModel.reappear }
    }

    private func make(_ row: Row) -> NSView {
        let view: NSView
        if case .header = row {
            let header = spareHeaders.popLast() ?? AgentHistoryGroupHeaderView(frame: .zero)
            header.id = row.id
            view = header
        } else {
            let cell = spareRows.popLast() ?? AgentHistoryRowView(frame: .zero)
            cell.id = row.id
            view = cell
        }
        visible[row.id] = view
        // 顶上那条落点盖在行上。
        document.addSubview(view, positioned: .below, relativeTo: strip)
        bind(view, to: row, placement: placement)
        return view
    }

    private func recycle(_ id: String) {
        guard let view = visible.removeValue(forKey: id) else { return }
        view.removeFromSuperview()
        if let cell = view as? AgentHistoryRowView {
            cell.observation = nil
            cell.showsMore = false
            cell.toolTip = nil
            cell.show(.init(title: ""))
            if spareRows.count < 40 { spareRows.append(cell) }
        } else if let header = view as? AgentHistoryGroupHeaderView {
            header.observation = nil
            if spareHeaders.count < 20 { spareHeaders.append(header) }
        }
        if hovered == id { hovered = nil }
    }

    // MARK: - 动画

    private func startLink() {
        guard link == nil, window != nil else { return }
        let link = displayLink(target: self, selector: #selector(step))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func step() {
        tile()
        if motion == nil, reappearing.isEmpty { stopLink() }
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window == nil else { return }
        stopLink()
        motion = nil
        reappearing = [:]
    }

    // MARK: - 行

    /// 行自己跟着它读到的（名字、状态、改名）变，不连带整个列表。
    private func bind(_ view: NSView, to row: Row, placement: AgentHistoryRunPlacement<AgentHistoryRunRow>?) {
        switch row {
        case .pinDropAnchor: break
        case .header(let group, let collapsed):
            guard let header = view as? AgentHistoryGroupHeaderView else { return }
            header.onToggle = { [weak self] in self?.toggle(group.id) }
            header.observation = UDObservation { [weak self, weak header] in
                let runs = collapsed ? placement?.statuses(in: group, status: { $0.status.read() }, host: { self?.hostStatus[$0] }) ?? [] : []
                let mark = CodeRunGroupMark(runs)
                header?.show(.init(title: AgentHistoryText.groupTitle(group), count: group.files.count, isCollapsed: collapsed,
                                   help: [mark.flatMap { $0.waitingRecord == nil ? nil : AgentHistoryText.groupRunsNote($0) }, AgentHistoryText.groupHelp(group)].compactMap { $0 }.joined(separator: "\n"),
                                   waiting: mark?.waitingRecord != nil, accessibility: AgentHistoryText.groupAccessibility(group, collapsed: collapsed, runs: mark)))
            }
        case .run(let run, let showsTool):
            guard let cell = view as? AgentHistoryRowView else { return }
            let place = (run.directory as NSString).lastPathComponent
            cell.detail = { showsTool ? "\(run.tool.displayName) · \(place)" : place }
            cell.onPress = { [weak self] in self?.running?.onSelect(run.id) }
            cell.onMouseDown = { _ in }
            cell.onMouseDragged = { _ in false }
            cell.onMouseUp = {}
            cell.makeMenu = { [weak self] in self?.menu(run: run, file: nil) }
            cell.observation = UDObservation { [weak cell] in
                cell?.show(.init(title: run.title, tool: showsTool ? run.tool : nil, isSelected: run.isSelected, indicator: AgentHistoryRunIndicator(run.status.read())))
            }
        case .file(let file, _, let showsTool):
            guard let cell = view as? AgentHistoryRowView else { return }
            let run = runsByPath[file.path], host = hostStatus[file.path]
            cell.detail = { [history] in
                AgentHistoryText.sessionSubtitle(file, metadata: history.metadata[file.path], showsProject: true, activity: history.liveActivity(of: file))
            }
            cell.onPress = { [weak self] in if let run { self?.running?.onSelect(run.id) } else { self?.history.select(file) } }
            cell.onMouseDown = { [weak self, weak cell] event in
                guard let self, let cell else { return }
                dragLayer.press(.init(file: file, showsTool: showsTool, rowRect: dragLayer.convert(cell.bounds, from: cell)), with: event)
            }
            cell.onMouseDragged = { [dragLayer] in dragLayer.drag(with: $0) }
            cell.onMouseUp = { [dragLayer] in dragLayer.release() }
            cell.makeMenu = { [weak self] in self?.menu(run: run, file: file) }
            cell.observation = UDObservation { [weak cell, history, renaming] in
                let rename = renaming.state(of: file, in: history)
                let title: String = if case .saving(let title) = rename { title } else { AgentHistoryText.sessionTitle(file, metadata: history.metadata[file.path]) }
                let editor: AgentHistoryTitleEditor? = if case .editing(let editor) = rename { editor } else { nil }
                cell?.show(.init(title: title, tool: showsTool ? file.tool : nil, isSelected: history.selectedFile?.path == file.path || run?.isSelected == true,
                                 indicator: AgentHistoryRunIndicator(CodeRunStatus.merging(run?.status.read(), host: host)), editor: editor))
            }
        }
        if let cell = view as? AgentHistoryRowView {
            let showsMore = hovered == row.id || AgentHistoryRowActionsCatalog.hovers(isRun: isRun(row))
            cell.showsMore = showsMore && canShowMenu(row) && !(row.pinKey.map(drag.isLifted) ?? false)
        }
    }

    private func isRun(_ row: Row) -> Bool {
        switch row {
        case .run: true
        case .file(let file, _, _): runsByPath[file.path] != nil
        default: false
        }
    }

    /// 跑着的会话没给操作时（只能点一下回到它）没有菜单。
    private func canShowMenu(_ row: Row) -> Bool { !isRun(row) || running?.actions != nil }

    private func toggle(_ id: String) {
        if history.collapsedGroups.contains(id) { history.collapsedGroups.remove(id) } else { history.collapsedGroups.insert(id) }
    }

    private var accessibleRows: [NSView] {
        visible.values.sorted { $0.frame.minY < $1.frame.minY } + (footer.frame.height > 0 ? [footer] : [])
    }

    // MARK: - 悬停

    private var hovered: String?
    private var isScrolling = false
    private var settle: DispatchWorkItem?

    /// 整个列表一块跟踪区。滚动期间行的悬停（右端的「⋯」与悬停提示）不跟着指针一行行亮起又灭，停下后光标底下那一行再亮。
    private func hover(at point: NSPoint?) {
        guard !isScrolling else { return }
        let id = point.flatMap { point -> String? in
            guard let index = geometry.index(atY: point.y - Self.padding), document.visibleRect.contains(point) else { return nil }
            switch rows[index] {
            case .file, .run: return rows[index].id
            case .header, .pinDropAnchor: return nil
            }
        }
        guard id != hovered else { return }
        for (key, isOn) in [(hovered, false), (id, true)] {
            guard let key, let cell = visible[key] as? AgentHistoryRowView, let index = rowIndex[key] else { continue }
            cell.showsMore = isOn && canShowMenu(rows[index])
            cell.toolTip = isOn ? help(rows[index]) : nil
        }
        hovered = id
    }

    private func help(_ row: Row) -> String? {
        switch row {
        case .run(let run, _): run.directory
        case .file(let file, _, _): AgentHistoryText.sessionRowHelp(file, metadata: history.metadata[file.path], activity: history.liveActivity(of: file))
        default: nil
        }
    }

    @objc private func scrolled() {
        tile()
        hover(at: nil)
        isScrolling = true
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.scrollEnded() }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    @objc private func scrollEnded() {
        isScrolling = false
        guard let window else { return }
        let point = document.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        hover(at: document.visibleRect.contains(point) && window.isKeyWindow ? point : nil)
    }

    // MARK: - 菜单

    /// 右键和「⋯」弹的是同一份。跑着的会话那几样（查看记录 / 返回终端、移到新标签页）在最前面。
    private func menu(run: AgentHistoryRunRow?, file: AgentHistorySessionFile?) -> NSMenu? {
        let menu = NSMenu()
        let pins = history.pins
        if let run {
            guard let actions = running?.actions else { return nil }
            if run.canShowRecord {
                menu.addItem(run.showsRecord ? .run(AgentHistoryText.backToTerminal) { actions.showTerminal(run.id) } : .run(AgentHistoryText.viewRecord) { actions.showRecord(run.id) })
            }
            if let move = actions.moveToTab { menu.addItem(.run(AgentHistoryText.moveToTerminalWindow) { move(run.id) }) }
        }
        let items = AgentHistorySessionMenuItem.items(
            hasRecord: file != nil, canResume: file.map { onResume != nil && history.resumeCommand(for: $0) != nil } ?? false, canPin: pins != nil,
            isPinned: file.flatMap { pins?.isPinned($0) } ?? false, isRunning: run != nil, canDelete: file.map(history.canDelete) ?? false, canRename: file.map(history.canRename) ?? false)
        let title = file.map { AgentHistoryText.sessionTitle($0, metadata: history.metadata[$0.path]) } ?? run?.title ?? ""
        for item in items {
            if item.isDestructive, menu.numberOfItems > 0 { menu.addItem(.separator()) }
            switch item {
            case .resume: menu.addItem(.run(AgentHistoryText.resumeSession, symbol: "play") { [onResume] in file.map { onResume?($0) } })
            case .pin(let isPinned): menu.addItem(.run(AgentHistoryText.pinAction(isPinned: isPinned), symbol: isPinned ? "pin.slash" : "pin") { file.map { pins?.toggle($0) } })
            case .rename: menu.addItem(.run(AgentHistoryText.renameSession, symbol: "pencil") { [renaming] in file.map(renaming.start) })
            // 别用 `textformat`：它跟着界面语言换字形，中文下画出来是「格式」两个字（`LocalizedSymbolLintTests`）。
            case .copyTitle: menu.addItem(.run(AgentHistoryText.copySessionTitle, symbol: "doc.on.doc") { AgentHistoryPasteboard.copy(title) })
            case .copySessionID: menu.addItem(.run(AgentHistoryText.copySessionID, symbol: "number") { file.map { AgentHistoryPasteboard.copy($0.sessionID) } })
            case .delete: menu.addItem(.run(AgentHistoryText.deleteSession, symbol: "trash") { [onDelete] in file.map(onDelete) })
            case .endSession: menu.addItem(.run(AgentHistoryText.endSession, symbol: "xmark.circle") { [running] in run.map { running?.actions?.end($0.id) } })
            }
        }
        return menu
    }

    // MARK: - 跟手的卡片

    /// 拖起来的那一行：不透明、细描边、淡阴影，和列表里一样宽，四周留够阴影淡完的地方，不然图的边上会切出一条直边。
    func card(for hit: AgentHistoryRowDragLayerView.DragHit, scale: CGFloat) -> NSImage? {
        let cell = AgentHistoryRowView(frame: NSRect(origin: .zero, size: hit.rowRect.size))
        cell.show(.init(title: AgentHistoryText.sessionTitle(hit.file, metadata: history.metadata[hit.file.path]), tool: hit.showsTool ? hit.file.tool : nil))
        let margin: CGFloat = 12, size = NSSize(width: hit.rowRect.width + margin * 2, height: hit.rowRect.height + margin * 2)
        guard hit.rowRect.width > 0, let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
                                                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        bitmap.size = size
        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return }
            let flipped = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
            flipped.cgContext.translateBy(x: 0, y: size.height)
            flipped.cgContext.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = flipped
            let shape = NSBezierPath(roundedRect: NSRect(x: margin, y: margin, width: hit.rowRect.width, height: hit.rowRect.height), xRadius: 8, yRadius: 8)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = .black.withAlphaComponent(0.10)
            shadow.shadowBlurRadius = 4
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            shadow.set()
            UDNSColor.card.setFill()
            shape.fill()
            NSGraphicsContext.restoreGraphicsState()
            UDNSColor.border.setStroke()
            NSBezierPath(roundedRect: NSRect(x: margin + 0.5, y: margin + 0.5, width: hit.rowRect.width - 1, height: hit.rowRect.height - 1), xRadius: 7.5, yRadius: 7.5).stroke()
            flipped.cgContext.translateBy(x: margin, y: margin)
            cell.draw(cell.bounds)
        }
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }

    // MARK: - 内容视图

    private final class Document: NSView {
        var rows: () -> [NSView] = { [] }
        var onHover: (NSPoint?) -> Void = { _ in }

        override init(frame: NSRect) {
            super.init(frame: frame)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }
        override func mouseMoved(with event: NSEvent) { onHover(convert(event.locationInWindow, from: nil)) }
        override func mouseEntered(with event: NSEvent) { onHover(convert(event.locationInWindow, from: nil)) }
        override func mouseExited(with event: NSEvent) { onHover(nil) }
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .list }
        override func accessibilityChildren() -> [Any]? { rows() }
    }
}

/// 还没有置顶的会话、正拖着一个会话时列表顶上那一条：「拖到这里置顶」，拖到上面时高亮。盖在列表上，不占位置。
final class AgentHistoryPinDropStrip: NSView {
    var isTargeted = false { didSet { if isTargeted != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds, xRadius: AgentHistoryRowView.radius, yRadius: AgentHistoryRowView.radius)
        // 底下垫一层不透明的，免得透出下面那一行的字。
        UDNSColor.card.setFill()
        shape.fill()
        (isTargeted ? NSColor(UD.accentSoft) : NSColor(UD.fillSoft)).setFill()
        shape.fill()
        let ink = isTargeted ? UDNSColor.accentInk : UDNSColor.text3, style = UDTextStyle(size: 12, line: 16, weight: .medium)
        let width = min(bounds.width - 40, ceil(NSAttributedString(string: AgentHistoryText.dropToPin, attributes: style.attributes(color: ink)).size().width) + 1)
        let x = (bounds.width - width - 18) / 2
        AgentHistoryRowView.drawSymbol("pin", size: 11, weight: .medium, ink, in: NSRect(x: x, y: (bounds.height - 12) / 2, width: 12, height: 12))
        AgentHistoryRowView.drawLine(AgentHistoryText.dropToPin, style, ink, in: NSRect(x: x + 18, y: (bounds.height - style.line) / 2, width: width, height: style.line))
    }
}

/// 列表底部：滚到底露出来就再读一批；读完了说一句隐藏了几份；某种工具的记录读不出来（别的照常列着）。
final class AgentHistoryListFooter: NSView {
    private let history: AgentHistoryModel
    private let stack = UDDialogStack.group([], spacing: 0)
    private var observations: [UDObservation] = []
    private var isEmpty = true
    /// 上一次要更多时列出了几份：变了（且底部仍露着）就再要一次，格子高、读完一批它还露着时也会接着读
    ///（上一批没读够时 `loadMore` 自己不起作用，不会一露出来就一路读下去）。
    private var asked: Int?

    var isInView = false { didSet {
        guard isInView != oldValue else { return }
        asked = nil
        loadMore()
    } }

    init(history: AgentHistoryModel) {
        self.history = history
        super.init(frame: .zero)
        fill(with: stack)
        observations = [
            UDObservation(reading: { (history.hasMore, history.hiddenCount, AgentHistoryTool.allCases.filter { history.toolFailures[$0] != nil }) }) { [weak self] in self?.show($0, $1, $2) },
            UDObservation(reading: { (history.hasMore, history.listSnapshot.visibleFiles.count) }) { [weak self] _ in self?.loadMore() },
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func height(width: CGFloat) -> CGFloat {
        guard !isEmpty, width > 0 else { return 0 }
        stack.layoutSubtreeIfNeeded()
        return stack.fittingSize.height
    }

    private func loadMore() {
        let count = history.listSnapshot.visibleFiles.count
        guard isInView, history.hasMore, asked != count else { return }
        asked = count
        Task { [history] in history.loadMore() }
    }

    private func show(_ hasMore: Bool, _ hiddenCount: Int, _ failures: [AgentHistoryTool]) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var lines: [NSView] = []
        if hasMore {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            lines.append(UDDialogStack.row([spinner, UDLabel(String(localized: "正在读取…"), style: .label, color: UDNSColor.text4, lines: 1), UDDialogStack.spacer()], spacing: 6))
        } else if hiddenCount > 0 {
            lines.append(UDLabel(AgentHistoryText.hiddenNote(hiddenCount), style: .label, color: UDNSColor.text4, yieldsWidth: true))
        }
        var boxes = lines.map { line in
            let box = NSView()
            box.fill(with: line, insets: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
            return box
        }
        boxes += failures.map { UDSettingsNoteView(tone: .warning, text: AgentHistoryText.toolFailure($0, message: history.toolFailures[$0] ?? "")) }
        for box in boxes {
            stack.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        isEmpty = boxes.isEmpty
        superview?.superview?.superview?.needsLayout = true
        if let table = sequence(first: self as NSView, next: \.superview).first(where: { $0 is AgentHistoryListTable }) { table.needsLayout = true }
    }
}
