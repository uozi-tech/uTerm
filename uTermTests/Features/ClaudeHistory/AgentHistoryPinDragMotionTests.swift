import AppKit
import SwiftUI
import UDesignKit
import XCTest
@testable import uTerm

/// 侧栏拖动置顶「动起来」的样子（用户录屏，2026-12-11）：拖起来、让开、松手落下的那几百毫秒里一帧一帧拍，
/// 每一帧都得是干净的——每一行只画在一个地方，两行字不叠在一起。
///
/// 录屏里看到的三处：
/// 1. 组里拖动，一拖起来被拖的那一行在原地慢慢淡掉，下一行已经滑上来压在它上面（两行字叠着）；
/// 2. 松手后被拖的那一行先在原来的位置冒出来、压着别的行一路滑到新位置，空档还空着；
/// 3. 拖出组松手（取消置顶），那一行当场画在它那一组里，原来占着那一格的行还没滑开，两行字叠着。
///
/// 真窗口里挂会话列表，把落点的回调当系统调（系统的拖动会话在测试宿主里驱动不了，见 `AgentHistoryPinDropLayerTests`）。
/// 每一行的名字是不同个数的「H」，按一条字带的宽度认它是哪一行：字带的个数、高度、间距、宽度都对得上才算一帧干净的。
@MainActor
final class AgentHistoryPinDragMotionTests: XCTestCase {
    private typealias Session = AgentHistoryFakeSource.Session
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        try await super.setUp()
        suite = "pin-drag-motion-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        AgentHistoryListCache.shared.removeAll()
    }

    override func tearDown() async throws {
        AgentHistoryRowActionsCatalog.hover = .none
        AgentHistoryListCache.shared.removeAll()
        defaults?.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    // MARK: 夹具

    /// 一帧里的一条字带（列表里的一行字），单位是点，y 向下。
    private struct Band {
        var minY: CGFloat
        var maxY: CGFloat
        var minX: CGFloat
        var maxX: CGFloat
        var height: CGFloat { maxY - minY }
        var width: CGFloat { maxX - minX }
        var midY: CGFloat { (minY + maxY) / 2 }
    }

    /// 拍下来的一帧。字带等拍完再读（读一帧要几十毫秒，边拍边读就拍不到几帧了）。
    private struct Frame {
        let at: Double
        let phase: String
        let image: NSBitmapImageRep
        /// 行容器在图里的纵向范围（点）。
        let top: CGFloat
        let bottom: CGFloat
    }

    @MainActor
    private final class Rig {
        let window: NSWindow
        let host: NSHostingView<AnyView>
        let drop: AgentHistoryPinDropLayerView
        let history: AgentHistoryModel
        let pins: AgentHistoryPins
        let files: [AgentHistorySessionFile]
        var frames: [Frame] = []
        let started = CFAbsoluteTimeGetCurrent()

        init(window: NSWindow, host: NSHostingView<AnyView>, drop: AgentHistoryPinDropLayerView,
             history: AgentHistoryModel, pins: AgentHistoryPins, files: [AgentHistorySessionFile]) {
            self.window = window
            self.host = host
            self.drop = drop
            self.history = history
            self.pins = pins
            self.files = files
        }

        var handler: AgentHistoryPinDropHandler { drop.handler! }
        var layout: AgentHistoryPinShiftLayout { handler.layout! }
        /// 列表内容的坐标（落点那一层）在宿主视图里的纵向起点。
        var listTop: CGFloat { drop.convert(NSPoint.zero, to: host).y }
        /// 行容器（`AgentHistoryRowLayout` 的坐标）比列表内容多 6 的内边距。
        func rowMidY(_ id: String) -> CGFloat {
            let index = layout.rowIDs.firstIndex(of: id)!
            return 6 + layout.rowTops[index] + AgentHistoryRowLayout.rowHeight / 2
        }

        func close() {
            window.contentView = NSView()
            window.orderOut(nil)
        }
    }

    private func key(_ file: AgentHistorySessionFile) -> AgentHistoryPinKey { AgentHistoryPinKey(file) }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    /// 10 个会话（s0 最新），名字是 10…19 个「H」，其中 `longest` 那一个换成 24 个（被拖的那一行最长：它压在别的行上时，
    /// 被压的那一行的宽度就认不出来了）。`pinned` 按顺序置顶。
    private func makeRig(pinned: [Int], longest: Int, hovered: Bool = false,
                         placement: ProbeWindow.Placement = .transparentOnScreen) async throws -> Rig {
        let now = Date()
        let sessions = (0..<10).map { n in
            Session(id: "s\(n)", projectID: ClaudeProjectPath.encode("/srv/a"), resumeDirectory: "/srv/a",
                    title: String(repeating: "H", count: n == longest ? 24 : 10 + n),
                    modifiedAt: now.addingTimeInterval(-TimeInterval(n * 60)))
        }
        let history = AgentHistoryModel(source: AgentHistoryFakeSource(tool: .claude, sessions: sessions),
                                        preferredDirectory: nil, followsCurrentProject: false)
        let pins = AgentHistoryPins(host: .local, defaults: defaults)
        history.pins = pins
        await history.start()
        for _ in 0..<200 where history.hasMore || history.isListing { try? await Task.sleep(for: .milliseconds(5)) }
        let files = (0..<10).map { n in history.visibleFiles.first { $0.sessionID == "s\(n)" }! }
        for (index, n) in pinned.enumerated() {
            pins.place(key(files[n]), at: index, visible: pinned.prefix(index).map { key(files[$0]) })
        }
        AgentHistoryRowActionsCatalog.hover = hovered ? .all : .none
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: 300, height: 600),
                                      key: true, placement: placement)
        let host = NSHostingView(rootView: AnyView(AgentHistorySessionList(history: history)
            .frame(width: 300, height: 600)
            .background(UD.card)))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 600)
        window.contentView = host
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
        }
        let drop = try XCTUnwrap(views(AgentHistoryPinDropLayerView.self, in: host).first)
        return Rig(window: window, host: host, drop: drop, history: history, pins: pins, files: files)
    }

    // MARK: 拍帧与读字带

    /// 拍一帧：只拍行所在的那一块（整个列表拍一次要 40ms，拍不到几帧）。多拍一格：让出空档时最后一行往下挪一格。
    private func capture(_ rig: Rig, phase: String) throws {
        let stride = AgentHistoryRowLayout.rowHeight + AgentHistoryRowLayout.spacing
        let height = 6 + CGFloat(rig.layout.rowCount + 1) * stride
        let rect = NSRect(x: 0, y: rig.listTop, width: rig.host.bounds.width, height: height)
        let rep = try XCTUnwrap(rig.host.bitmapImageRepForCachingDisplay(in: rect))
        rig.host.cacheDisplay(in: rect, to: rep)
        rig.frames.append(Frame(at: (CFAbsoluteTimeGetCurrent() - rig.started) * 1000, phase: phase,
                                image: rep, top: 6, bottom: height))
    }

    /// 每隔约 8ms 拍一帧，拍 `duration`。
    private func sample(_ rig: Rig, phase: String, for duration: Double) async throws {
        let end = CFAbsoluteTimeGetCurrent() + duration
        while CFAbsoluteTimeGetCurrent() < end {
            try capture(rig, phase: phase)
            try await Task.sleep(for: .milliseconds(8))
        }
    }

    /// 一张图里 `fromY..<toY`（点）之间的字带。只看行名那一段的横坐标（右端的「⋯」、状态点、组的会话数不算）；
    /// 和底色差得够多的像素算字（淡下去的那一行、正在淡掉的重影也算；选中的底色、落点的空档不算）。
    private func bands(_ frame: Frame) -> [Band] {
        let rep = frame.image, fromY = frame.top, toY = frame.bottom
        guard let data = rep.bitmapData else { return [] }
        let scale = CGFloat(rep.pixelsWide) / rep.size.width
        let samples = rep.samplesPerPixel, rowBytes = rep.bytesPerRow
        let first = rep.bitmapFormat.contains(.alphaFirst) ? 1 : 0
        func luminance(_ x: Int, _ y: Int) -> Double {
            let p = data + y * rowBytes + x * samples + first
            return (Double(p[0]) + Double(p[1]) + Double(p[2])) / (3 * 255)
        }
        let x0 = Int(8 * scale), x1 = min(Int(250 * scale), rep.pixelsWide - 1)
        let y0 = max(Int(fromY * scale), 0), y1 = min(Int(toY * scale), rep.pixelsHigh)
        guard y0 < y1 else { return [] }
        // 底色：最左边那一列（列表的内边距里，没有字）。
        let background = luminance(Int(2 * scale), (y0 + y1) / 2)
        var result: [Band] = []
        var open: (minY: Int, maxY: Int, minX: Int, maxX: Int)?
        var blank = 0
        for y in y0..<y1 {
            var minX = Int.max, maxX = -1, count = 0
            for x in x0...x1 where abs(luminance(x, y) - background) > 0.10 {
                minX = min(minX, x)
                maxX = max(maxX, x)
                count += 1
            }
            if count >= 2 {
                if var band = open {
                    band.maxY = y
                    band.minX = min(band.minX, minX)
                    band.maxX = max(band.maxX, maxX)
                    open = band
                } else {
                    open = (y, y, minX, maxX)
                }
                blank = 0
            } else if let band = open {
                blank += 1
                // 一条字带里允许断一两行像素（字的笔画之间）。
                if blank > 2 {
                    result.append(Band(minY: CGFloat(band.minY) / scale, maxY: CGFloat(band.maxY + 1) / scale,
                                       minX: CGFloat(band.minX) / scale, maxX: CGFloat(band.maxX + 1) / scale))
                    open = nil
                }
            }
        }
        if let band = open {
            result.append(Band(minY: CGFloat(band.minY) / scale, maxY: CGFloat(band.maxY + 1) / scale,
                               minX: CGFloat(band.minX) / scale, maxX: CGFloat(band.maxX + 1) / scale))
        }
        return result
    }

    /// 静止时每一行会话的字带有多宽（按会话 ID），和字带最高有多高。
    private func calibrate(_ rig: Rig) throws -> (widths: [String: CGFloat], maxHeight: CGFloat) {
        try capture(rig, phase: "still")
        let still = bands(rig.frames.removeLast())
        let layout = rig.layout
        XCTAssertEqual(still.count, layout.rowCount, "静止时一行一条字带")
        guard still.count == layout.rowCount else { throw XCTSkip("字带读不出来") }
        var widths: [String: CGFloat] = [:]
        for file in rig.files {
            let pinnedID = AgentHistoryListRow<AgentHistoryRunRow>.pinnedRecordID(file.path)
            guard let index = layout.rowIDs.firstIndex(of: pinnedID) ?? layout.rowIDs.firstIndex(of: file.path) else { continue }
            widths[file.sessionID] = still[index].width
        }
        XCTAssertEqual(widths.count, rig.files.count)
        XCTAssertEqual(Set(widths.values.map { Int(($0 / 4).rounded()) }).count, widths.count, "每一行的名字宽度都不一样")
        return (widths, still.map(\.height).max() ?? 0)
    }

    /// 核一段里的每一帧。`dragged`：被拖的会话；`draggedCopies`：这一段里它该画出几份（藏起来时 0，画着时 1）。
    /// 别的每一行都得正好一份。返回这一段里有没有拍到「正在动」的帧（有行不在整格的位置上）。
    @discardableResult
    private func check(_ rig: Rig, phase: String, dragged: String, draggedCopies: ClosedRange<Int>,
                       widths: [String: CGFloat], maxHeight: CGFloat,
                       file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let minRow = (widths.values.min() ?? 0) - 6
        let stride = AgentHistoryRowLayout.rowHeight + AgentHistoryRowLayout.spacing
        var failures: [String] = []
        var moving = false
        for (number, frame) in rig.frames.enumerated() where frame.phase == phase {
            var problems: [String] = []
            let found = bands(frame)
            for band in found where band.height > maxHeight + 3 {
                problems.append(String(format: "y=%.0f 的字带高 %.1f（一行字 %.1f）：两行字叠着", band.minY, band.height, maxHeight))
            }
            for (a, b) in zip(found, found.dropFirst()) where b.minY - a.maxY < 5 {
                problems.append(String(format: "y=%.0f 与 y=%.0f 两条字带只隔 %.1f：两行挤在一起", a.minY, b.minY, b.minY - a.maxY))
            }
            var copies: [String: Int] = [:]
            for band in found where band.width >= minRow {
                if let match = widths.min(by: { abs($0.value - band.width) < abs($1.value - band.width) }),
                   abs(match.value - band.width) <= 3 {
                    copies[match.key, default: 0] += 1
                } else {
                    problems.append(String(format: "y=%.0f 的字带宽 %.1f，认不出是哪一行", band.minY, band.width))
                }
                let slot = (band.midY - frame.top - AgentHistoryRowLayout.rowHeight / 2) / stride
                if abs(slot - slot.rounded()) > 0.12 { moving = true }
            }
            for id in widths.keys.sorted() {
                let count = copies[id] ?? 0
                if id == dragged {
                    if !draggedCopies.contains(count) { problems.append("被拖的 \(id) 画了 \(count) 份（该 \(draggedCopies)）") }
                } else if count != 1 {
                    problems.append("\(id) 画了 \(count) 份")
                }
            }
            if !problems.isEmpty {
                failures.append(String(format: "第 %d 帧（%.0fms）：", number, frame.at) + problems.joined(separator: "；"))
            }
        }
        if !failures.isEmpty {
            let shown = failures.prefix(6).joined(separator: "\n")
            XCTFail("「\(phase)」\(failures.count) 帧不干净（图在 \(dump(rig))）：\n\(shown)", file: file, line: line)
        } else if ProcessInfo.processInfo.environment["UTERM_PIN_MOTION_DUMP"] != nil {
            // 想看拍到的帧：`TEST_RUNNER_UTERM_PIN_MOTION_DUMP=1`。
            print("[pin-drag-motion] \(phase): \(dump(rig))")
        }
        return moving
    }

    /// 把拍到的帧写成 PNG（排查用），返回目录。
    private func dump(_ rig: Rig) -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pin-drag-motion/\(name.filter { $0.isLetter || $0.isNumber })")
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (number, frame) in rig.frames.enumerated() {
            let name = String(format: "%03d-%@-%04.0fms.png", number, frame.phase, frame.at)
            try? frame.image.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent(name))
        }
        return directory.path
    }

    // MARK: 用例

    /// 组里拖动：把第 2 个拖到最后。拖起来、让开、松手落下，每一帧都干净；置顶的个数自始至终不变。
    func testReorderingWithinPinnedNeverOverlapsRows() async throws {
        let rig = try await makeRig(pinned: [0, 1, 2, 3, 4], longest: 1)
        defer { rig.close() }
        let (widths, maxHeight) = try calibrate(rig)
        let dragged = rig.files[1]
        let lastSlot = CGPoint(x: 80, y: rig.rowMidY(AgentHistoryListRow<AgentHistoryRunRow>.pinnedRecordID(rig.files[4].path)))

        rig.handler.drag.begin(key(dragged))
        XCTAssertEqual(rig.handler.update(at: lastSlot), .pin(index: 4))
        XCTAssertEqual(rig.pins.keys.count, 5, "拖着的时候置顶的个数不变")
        try await sample(rig, phase: "lift", for: 0.4)
        XCTAssertTrue(rig.handler.perform(at: lastSlot))
        XCTAssertEqual(rig.pins.keys, [0, 2, 3, 4, 1].map { key(rig.files[$0]) })
        try await sample(rig, phase: "drop", for: 0.5)

        let moved = check(rig, phase: "lift", dragged: "s1", draggedCopies: 0...0, widths: widths, maxHeight: maxHeight)
        XCTAssertTrue(moved, "拍到了行让开途中的帧（不然这个用例什么都没核）")
        // 松手：被拖的那一行当场出现在空档里（一份），别的行一动不动。
        check(rig, phase: "drop", dragged: "s1", draggedCopies: 1...1, widths: widths, maxHeight: maxHeight)
        let landed = try XCTUnwrap(rig.frames.first { $0.phase == "drop" })
        let settled = try XCTUnwrap(rig.frames.last)
        XCTAssertEqual(bands(landed).map { ($0.midY / 2).rounded() }, bands(settled).map { ($0.midY / 2).rounded() },
                       "松手的第一帧就是最后的样子：没有哪一行还要滑")
    }

    /// 拖出组松手（取消置顶）：那一行落回它那一组，原来占着那一格的行滑开之前不压在上面。
    func testDroppingOutOfPinnedNeverOverlapsRows() async throws {
        let rig = try await makeRig(pinned: [0, 1, 2, 3, 4], longest: 1)
        defer { rig.close() }
        let (widths, maxHeight) = try calibrate(rig)
        let dragged = rig.files[1]
        let below = CGPoint(x: 80, y: rig.rowMidY(rig.files[7].path))

        rig.handler.drag.begin(key(dragged))
        XCTAssertEqual(rig.handler.update(at: below), .unpin)
        try await sample(rig, phase: "lift", for: 0.4)
        XCTAssertEqual(rig.pins.keys.count, 5, "悬着还没松手：置顶的个数不变")
        XCTAssertTrue(rig.handler.perform(at: below))
        XCTAssertEqual(rig.pins.keys, [0, 2, 3, 4].map { key(rig.files[$0]) })
        try await sample(rig, phase: "drop", for: 0.6)

        check(rig, phase: "lift", dragged: "s1", draggedCopies: 0...0, widths: widths, maxHeight: maxHeight)
        // 落下：给它让出位置之前先不画（0 份），让出来了才出现（1 份）；任何一帧都不压着别的行。
        check(rig, phase: "drop", dragged: "s1", draggedCopies: 0...1, widths: widths, maxHeight: maxHeight)
        try capture(rig, phase: "settled")
        check(rig, phase: "settled", dragged: "s1", draggedCopies: 1...1, widths: widths, maxHeight: maxHeight)
    }

    /// 组里拖着一行、拖出了列表（没落下）：行都滑回原位，被拖的那一行等占着它那一格的行让开了才出来，不压在上面。
    func testLeavingTheListPutsRowsBackWithoutOverlap() async throws {
        let rig = try await makeRig(pinned: [0, 1, 2, 3, 4], longest: 1)
        defer { rig.close() }
        let (widths, maxHeight) = try calibrate(rig)
        let lastSlot = CGPoint(x: 80, y: rig.rowMidY(AgentHistoryListRow<AgentHistoryRunRow>.pinnedRecordID(rig.files[4].path)))

        rig.handler.drag.begin(key(rig.files[1]))
        XCTAssertEqual(rig.handler.update(at: lastSlot), .pin(index: 4))
        try await sample(rig, phase: "lift", for: 0.4)
        rig.handler.exit()
        try await sample(rig, phase: "exit", for: 0.6)
        rig.handler.drag.end()

        check(rig, phase: "lift", dragged: "s1", draggedCopies: 0...0, widths: widths, maxHeight: maxHeight)
        let moved = check(rig, phase: "exit", dragged: "s1", draggedCopies: 0...1, widths: widths, maxHeight: maxHeight)
        XCTAssertTrue(moved, "拍到了行滑回去途中的帧")
        try capture(rig, phase: "settled")
        check(rig, phase: "settled", dragged: "s1", draggedCopies: 1...1, widths: widths, maxHeight: maxHeight)
        XCTAssertEqual(rig.pins.keys, [0, 1, 2, 3, 4].map { key(rig.files[$0]) }, "没落下：置顶一点没变")
    }

    /// 从下面拖进「置顶」（鼠标正悬在那一行上，右端出着「⋯」）：淡下去的那一行只画一份（录屏里原处还留着一份慢慢淡掉的），
    /// 松手后落进空档，每一帧都干净。
    func testDraggingIntoPinnedNeverDoublesTheRow() async throws {
        let rig = try await makeRig(pinned: [0, 1, 2], longest: 6, hovered: true)
        defer { rig.close() }
        let (widths, maxHeight) = try calibrate(rig)
        let dragged = rig.files[6]
        let own = CGPoint(x: 80, y: rig.rowMidY(dragged.path))
        let slot = CGPoint(x: 80, y: rig.rowMidY(AgentHistoryListRow<AgentHistoryRunRow>.pinnedRecordID(rig.files[1].path)) - 4)

        rig.handler.drag.begin(key(dragged))
        // 先悬在自己那一行上（什么都不改），紧接着（那一行还没淡完）拖进「置顶」。
        XCTAssertEqual(rig.handler.update(at: own), AgentHistoryPinDrop.none)
        try await sample(rig, phase: "hover", for: 0.03)
        XCTAssertEqual(rig.handler.update(at: slot), .pin(index: 1))
        try await sample(rig, phase: "lift", for: 0.4)
        XCTAssertEqual(rig.pins.keys.count, 3, "悬着还没松手：置顶的个数不变")
        XCTAssertTrue(rig.handler.perform(at: slot))
        XCTAssertEqual(rig.pins.keys, [0, 6, 1, 2].map { key(rig.files[$0]) })
        try await sample(rig, phase: "drop", for: 0.5)

        check(rig, phase: "hover", dragged: "s6", draggedCopies: 1...1, widths: widths, maxHeight: maxHeight)
        let moved = check(rig, phase: "lift", dragged: "s6", draggedCopies: 1...1, widths: widths, maxHeight: maxHeight)
        XCTAssertTrue(moved, "拍到了行让开途中的帧")
        check(rig, phase: "drop", dragged: "s6", draggedCopies: 1...1, widths: widths, maxHeight: maxHeight)
    }

    /// 录屏里那一下「置顶 6 → 5、今天 6 → 7」：把一行拖到组里最后一格，光标只比组的下沿低了 3pt 就算拖出去了，
    /// 松手就取消了置顶。卡片还有大半在组里时仍算组里的最后一格；越过下面那一行的一半才算拖出去。
    func testDraggingSlightlyPastTheGroupBottomStaysPinned() async throws {
        let rig = try await makeRig(pinned: [0, 1, 2, 3, 4], longest: 1)
        defer { rig.close() }
        let dragged = rig.files[1]
        let lastRow = rig.rowMidY(AgentHistoryListRow<AgentHistoryRunRow>.pinnedRecordID(rig.files[4].path))
        let bottom = lastRow + AgentHistoryRowLayout.rowHeight / 2

        rig.handler.drag.begin(key(dragged))
        XCTAssertEqual(rig.handler.update(at: CGPoint(x: 80, y: lastRow)), .pin(index: 4))
        XCTAssertEqual(rig.handler.update(at: CGPoint(x: 80, y: bottom + 8)), .pin(index: 4),
                       "比组的下沿低 8pt：卡片还有大半在组里，仍是最后一格")
        XCTAssertEqual(rig.handler.update(at: CGPoint(x: 80, y: bottom + 20)), .unpin, "越过下面那一行的一半：拖出去了")
        XCTAssertEqual(rig.handler.update(at: CGPoint(x: 80, y: bottom - 8)), .unpin,
                       "拖出去之后组收起了一格，往回一点点还在组外（不来回跳）")
        XCTAssertEqual(rig.handler.update(at: CGPoint(x: 80, y: bottom - 20)), .pin(index: 4), "回到收起后的组的下沿附近：又进来了")
        XCTAssertTrue(rig.handler.perform(at: CGPoint(x: 80, y: bottom + 8)))
        XCTAssertEqual(rig.pins.keys.count, 5, "在最后一格松手：还是 5 个置顶")
        XCTAssertEqual(rig.pins.keys.last, key(dragged))
    }
    /// 跟着光标的卡片（录屏里它是半透明的，底下那一行的字透上来，两行字叠着）：卡片的图本身不透明
    /// （`AgentHistoryPinDragLayoutTests.testDragPreviewIsAnOpaqueCard`），是系统把拖动图画成了半透明的。
    /// 所以交给系统的拖动图只是一个透明点，卡片画在我们自己的一块面板里：不透明、盖在被拖的那一行上、跟着光标走、
    /// 不挡落点、拖动结束就收掉。
    func testDragCardIsAnOpaquePanelNotTheSystemDragImage() async throws {
        // 窗口摆在屏幕外面：面板是真的一块窗口，别在用户屏幕上闪一下。
        let rig = try await makeRig(pinned: [0, 1, 2], longest: 1, placement: .offScreen)
        defer { rig.close() }
        let layer = try XCTUnwrap(views(AgentHistoryRowDragLayerView.self, in: rig.host).first)
        let file = rig.files[1]
        let rowTop = rig.layout.rowTops[try XCTUnwrap(rig.layout.rowIDs.firstIndex(
            of: AgentHistoryListRow<AgentHistoryRunRow>.pinnedRecordID(file.path)))]

        // ① 起一次拖动：交给系统的拖动图是一个透明点，不是卡片。
        var handed: [NSDraggingItem] = []
        layer.startSession = { _, item, _ in handed.append(item) }
        let start = layer.convert(NSPoint(x: 80, y: rowTop + 15), to: nil)
        let moved = NSPoint(x: start.x + 4, y: start.y - 16)
        for (type, point) in [(NSEvent.EventType.leftMouseDown, start), (.leftMouseDragged, moved)] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: rig.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NSApp.sendEvent(event)
        }
        let item = try XCTUnwrap(handed.first, "拖过死区起了拖动")
        XCTAssertEqual(item.draggingFrame.size, CGSize(width: 1, height: 1), "系统画的拖动图只是一个点")
        XCTAssertNil(layer.ghost.panel, "测试替掉了系统的拖动会话：不出面板")
        rig.handler.drag.end()

        // ② 卡片的面板：同真的拖动里那样摆出来。
        let hit = AgentHistoryRowDragLayerView.DragHit(
            file: file, showsTool: false,
            rowRect: CGRect(x: 0, y: rowTop, width: layer.bounds.width, height: AgentHistoryRowLayout.rowHeight))
        let image = try XCTUnwrap(layer.makeImage(hit, 2))
        let inLayer = layer.cardFrame(for: hit, size: image.size, pressedAt: start, now: moved)
        let frame = rig.window.convertToScreen(layer.convert(inLayer, to: nil))
        let cursor = rig.window.convertPoint(toScreen: moved)
        layer.ghost.show(image, at: frame, cursor: cursor, above: rig.window)
        defer { layer.ghost.close() }
        let panel = try XCTUnwrap(layer.ghost.panel)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.alphaValue, 1, "面板不透明")
        XCTAssertTrue(panel.ignoresMouseEvents, "不挡在光标和落点之间")
        XCTAssertEqual(rig.window.childWindows?.contains(panel), true, "浮在列表的窗口上面")
        XCTAssertEqual(panel.frame.width, frame.width, accuracy: 0.5)
        XCTAssertEqual(panel.frame.minX, frame.minX, accuracy: 0.5)
        XCTAssertEqual(panel.frame.minY, frame.minY, accuracy: 0.5)
        // 盖在被拖的那一行上、往鼠标走的方向挪了那一段（卡片四周留了 10 的阴影边）。
        let row = rig.window.convertToScreen(layer.convert(hit.rowRect, to: nil))
        XCTAssertEqual(frame.midX - row.midX, 4, accuracy: 0.5)
        XCTAssertEqual(frame.midY - row.midY, -16, accuracy: 0.5)
        XCTAssertEqual(frame.height, row.height + 20, accuracy: 1)
        // 画出来的卡片里面（字的右边）是不透明的底。
        let content = try XCTUnwrap(panel.contentView)
        let rep = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: rep)
        let alpha = try XCTUnwrap(rep.colorAt(x: Int(Double(rep.pixelsWide) * 0.9), y: rep.pixelsHigh / 2)).alphaComponent
        XCTAssertEqual(alpha, 1, accuracy: 0.01, "卡片的底不透明：底下那一行的字透不上来")

        // ③ 光标走到哪卡片跟到哪，抓着的那一点不变；拖动结束收掉。
        layer.ghost.follow(NSPoint(x: cursor.x + 30, y: cursor.y - 50))
        XCTAssertEqual(panel.frame.minX, frame.minX + 30, accuracy: 0.5)
        XCTAssertEqual(panel.frame.minY, frame.minY - 50, accuracy: 0.5)
        layer.ghost.close()
        XCTAssertNil(layer.ghost.panel)
        XCTAssertFalse(panel.isVisible)
        XCTAssertNotEqual(rig.window.childWindows?.contains(panel), true)
    }
}
