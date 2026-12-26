import MarkdownCore
import SwiftUI
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

// 嵌入槽：Metal 文档（`MarkdownDocumentView`，两端）里放活的原生视图。文字进文档（能跨段选、拷贝），要是真控件的东西
// （审批的「运行 / 跳过」、正在编辑的一条、「思考中 N 秒」）做成嵌在文档里的 SwiftUI 视图。通用，不认识聊天。
//
// - 占位：文档里一张宿主声明尺寸的行内图 `![](uterm-slot:<编号>)`，单独成一段（沿用行内图那条路，核心按尺寸排版）。
//   替代文字是空的：选字经过它拷不出东西（槽里的字是控件，不参加跨段选字）。核心要它的像素时给透明的（一个像素宽，
//   核心按 `pixels_wide` 不多要），画面上那一块空着，原生视图摆在那里。
// - 尺寸：宽 = 一栏，高按 SwiftUI 内容在这个宽下的合适高度量（`sizeThatFits`）；建好的视图里内容自己变高了（展开、
//   打字多了一行）由内容报上来（`onGeometryChange`）。高度缓存按（编号、栏宽、内容版本）。高度变了交给核心
//   （`mdcore_set_image_sizes`）：只重排那一段，读者看着的字留在原处（核心保），下面的跟着挪。
// - 位置：每次排版变了用 `mdcore_range_place` 找到那一段、`mdcore_image_at` 读出图的框（文档坐标），视图摆在那里。
//   只摆核心问过尺寸的槽（排到过的块），没排到的不去逼核心排。
// - 栏宽变了（拖分隔条、改窗口宽，一秒几十次）：露着的槽当场按新宽量、摆好，和字同一帧；别的留着旧的高，宽停稳了再分小片
//   补量、整篇重摆（`refit` / `settle`）。不叫核心忘掉重问：那样整篇每个槽都要另建一份重量一遍。
// - 生灭：只给视口上下各一屏里的槽建视图，滚远了拆掉。状态都在用处的模型里，视图随时能重建。新建一个宿主，第一次
//   更新和排版要十几毫秒：自己不带状态、很多条长一个样的槽给 `slotReuseKey`，滚出去的藏起来，下一个同键的换上内容接着用。
// - Mac 的视图在滚动视图的文档视图里、画布上面，跟着原生滚动；iOS 的在 `UIScrollView` 里、画布下面
//   （画布在那里是透明的）。

/// 文档里的一个槽：地址的写法、认地址。
nonisolated enum MarkdownDocumentSlot {
    static let prefix = "uterm-slot:"
    /// 编号里只留这些字原样，别的按百分号转义（地址照源码里的原样认，转义后才是合法的链接地址）。
    private static let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    /// 文档里的地址。
    static func address(id: String) -> String {
        prefix + (id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id)
    }

    /// 写进文档的那一段（单独成一段，前后由用处空行隔开）：替代文字是空的，选字拷不出东西。
    static func markdown(id: String) -> String { "![](\(address(id: id)))" }

    /// 地址是槽的话给出编号。
    static func id(fromAddress address: String) -> String? {
        guard address.hasPrefix(prefix) else { return nil }
        return String(address.dropFirst(prefix.count)).removingPercentEncoding
    }
}

/// 槽里放什么：用处给（聊天：审批卡、思考中、正在编辑的一条）。
@MainActor
protocol MarkdownDocumentSlotSource: AnyObject {
    /// 这一槽现在的内容；nil = 不认识（占位答 0 高，什么都不摆）。
    func slotContent(_ id: String) -> AnyView?
    /// 内容的版本：变了就重量高度（高度缓存按它作废）。内容会自己变高的（展开、打字）不必改版本，内容自己报。
    func slotVersion(_ id: String) -> Int
    /// 长一个样的槽给同一个键，滚出去的视图就留给下一个同键的用（换内容，不重建）。**槽里的视图自己带状态（`@State`、焦点）的
    /// 一律给 nil**：重用时状态会带到另一条上。
    func slotReuseKey(_ id: String) -> String?
}

extension MarkdownDocumentSlotSource {
    func slotReuseKey(_ id: String) -> String? { nil }
}

/// 文档源码里每个槽占的字节（UTF-8，同核心的偏移），按顺序。换文档时整篇扫一遍，换掉一段时只扫换上来的那段、挪动后面的。
nonisolated struct MarkdownSlotIndex: Equatable, Sendable {
    nonisolated struct Entry: Equatable, Sendable {
        let id: String
        let address: String
        var range: Range<Int>
    }

    private(set) var entries: [Entry] = []

    init() {}

    init(source: String) {
        entries = Self.scan(source, base: 0)
    }

    /// 把 `start..<end` 换成 `text` 之后的样子。
    mutating func replace(start: Int, end: Int, with text: String) {
        let delta = text.utf8.count - (end - start)
        var next: [Entry] = []
        next.reserveCapacity(entries.count)
        var inserted = false
        for var entry in entries {
            if entry.range.upperBound <= start {
                next.append(entry)
            } else if entry.range.lowerBound >= end {
                if !inserted {
                    next += Self.scan(text, base: start)
                    inserted = true
                }
                entry.range = entry.range.lowerBound + delta..<entry.range.upperBound + delta
                next.append(entry)
            }
            // 和换掉的那一段有交叠的丢掉（换上来的那段里有的话重新扫到）。
        }
        if !inserted { next += Self.scan(text, base: start) }
        entries = next
    }

    /// 找出 `![](uterm-slot:<编号>)`。按字节找，一篇几百 KB 也只要零点几毫秒。
    static func scan(_ text: String, base: Int) -> [Entry] {
        var text = text
        text.makeContiguousUTF8()
        let marker = Array("![](\(MarkdownDocumentSlot.prefix)".utf8)
        return text.withUTF8 { bytes -> [Entry] in
            var found: [Entry] = []
            guard bytes.count >= marker.count else { return found }
            var index = 0
            let last = bytes.count - marker.count
            while index <= last {
                guard bytes[index] == marker[0] else {
                    index += 1
                    continue
                }
                var matches = true
                for offset in 1..<marker.count where bytes[index + offset] != marker[offset] {
                    matches = false
                    break
                }
                guard matches else {
                    index += 1
                    continue
                }
                let addressStart = index + 4
                var cursor = index + marker.count
                while cursor < bytes.count, bytes[cursor] != UInt8(ascii: ")"), bytes[cursor] != UInt8(ascii: "\n") {
                    cursor += 1
                }
                guard cursor < bytes.count, bytes[cursor] == UInt8(ascii: ")") else {
                    index = cursor
                    continue
                }
                let address = String(decoding: UnsafeBufferPointer(rebasing: bytes[addressStart..<cursor]), as: UTF8.self)
                if let id = MarkdownDocumentSlot.id(fromAddress: address), !id.isEmpty {
                    found.append(Entry(id: id, address: address, range: base + index..<base + cursor + 1))
                }
                index = cursor + 1
            }
            return found
        }
    }
}

nonisolated private extension ClosedRange<CGFloat> {
    func shifted(by distance: Double) -> Self { lowerBound + distance...upperBound + distance }
}

#if canImport(AppKit)
typealias MarkdownSlotPlatformView = NSView
private typealias MarkdownSlotController = NSHostingController<MarkdownSlotRoot>
#else
typealias MarkdownSlotPlatformView = UIView
private typealias MarkdownSlotController = UIHostingController<MarkdownSlotRoot>
#endif

extension EnvironmentValues {
    /// 这一份槽的内容只拿来量高度、不在界面上：别抢焦点，也别往模型里报东西。
    @Entry var isMeasuringMarkdownSlot = false
}

/// 槽里正在打字的那一块：哪个槽、在槽里的位置（`MarkdownSlotRoot.space`）。
nonisolated struct MarkdownHeldArea: Equatable, Sendable {
    var slot: String
    var rect: CGRect
}

/// 槽里的 SwiftUI：内容按自己合适的高度排（竖着不撑满），顶对齐；建好的视图里内容高度变了报上来。
struct MarkdownSlotRoot: View {
    /// 槽自己的坐标（左上角是原点）。
    nonisolated static let space = "markdown-slot"

    let content: AnyView
    /// nil = 量高度用的那一份（不撑满，`sizeThatFits` 才给得出内容的高）。
    var report: ((CGFloat) -> Void)?

    var body: some View {
        let fitted = content
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        if let report {
            fitted
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in report(height) }
                .frame(maxHeight: .infinity, alignment: .top)
                .coordinateSpace(.named(Self.space))
        } else {
            fitted.environment(\.isMeasuringMarkdownSlot, true)
        }
    }
}

/// 宿主视图里管槽的那一份（两端共用）：认文档里的槽、答尺寸、摆位置、建拆视图。宿主在这几个时候叫它：
/// 换文档 / 换掉一段（`reset` / `replace`）、核心要尺寸（`size(of:columnWidth:)`，经 `MarkdownDocumentImages`）、
/// 排版变了（`place`）、滚动了（`updateLive`）、核心忘了图（`forgetSizes`）。
@MainActor
final class MarkdownDocumentSlots {
    weak var source: (any MarkdownDocumentSlotSource)? {
        didSet { if oldValue !== source { dropSpares() } }
    }
    /// 槽的视图放进哪个视图（Mac：页面；iOS：滚动视图）。
    weak var container: MarkdownSlotPlatformView?
    /// Mac：视图摆在画布上面。
    weak var above: MarkdownSlotPlatformView?
    /// 新的尺寸交给核心（`mdcore_set_image_sizes`）。
    var giveSizes: (([(address: String, size: CGSize)]) -> Void)?
    /// 交了新尺寸之后：宿主更新页面范围、画一帧、重摆（核心重排了那一段）。
    var didResize: (() -> Void)?

    private(set) var index = MarkdownSlotIndex()
    private struct Measured: Equatable {
        var width: CGFloat
        var version: Int
        var height: CGFloat
    }
    /// 量过的高（按编号；栏宽、版本不对就作废）。
    private var measured: [String: Measured] = [:]
    /// 核心手里的尺寸（问过、或者后来补交的）。核心问过尺寸 = 它排到过那一块：只摆这些。
    private var given: [String: CGSize] = [:]
    /// 摆好的位置（文档坐标）。
    private(set) var frames: [String: CGRect] = [:]
    /// 建好的槽的 SwiftUI 宿主。
    private var live: [String: MarkdownSlotController] = [:]
    /// 用完留着的宿主，按 `slotReuseKey`：藏在容器里，不算建着的。
    private var spares: [String: [MarkdownSlotController]] = [:]
    private static let sparesPerKey = 4
    private var measurer: MarkdownSlotController?
    /// 栏宽变了、高度还是按旧宽量的槽：停稳了再量。
    private var stale: Set<String> = []
    /// 非 nil = 栏宽还在变（拖分隔条、改窗口宽），或者刚停下、还没收完尾：只摆视口附近的槽（`near`）。
    private var settling: Task<Void, Never>?
    /// 栏宽停下来这么久算停稳。
    private static let settleDelay: Duration = .milliseconds(200)
    /// 主线程上一次最多连着干这么久，再让一让（滚动、打字）。
    private static let settleSlice: Duration = .milliseconds(4)
    /// 栏宽还在变时，视口附近（`updateLive` 的那一段）的槽是 `index.entries` 里的哪几个；nil = 不知道，整篇摆一遍。
    private var near: Range<Int>?
    /// 上一次建拆视图按的那一段、那时的视口（文档坐标）。
    private var lastWindow: ClosedRange<CGFloat>?
    private var lastVisible: ClosedRange<CGFloat> = 0...0
    /// 叫核心把这一段排出来（读者看着的字留在原处）。
    var layOut: ((Range<Int>) -> Void)?
    /// 栏宽停稳后宿主自己要补的活（视口外面的行内图按新宽重画），一次一件；没有了返回 false。
    var catchUp: (() -> Bool)?
    /// 栏宽停稳了：每个槽按新宽量过、整篇按新宽排过，宿主全部重摆一遍。
    var didSettle: (() -> Void)?

    // MARK: 文档

    func reset(source text: String) {
        index = MarkdownSlotIndex(source: text)
        near = nil
        dropMissing()
        dropSpares()
    }

    func replace(start: Int, end: Int, with text: String) {
        guard !index.entries.isEmpty || text.utf8.count >= MarkdownDocumentSlot.prefix.utf8.count else { return }
        index.replace(start: start, end: end, with: text)
        dropMissing()
    }

    /// 文档里没有了的槽：拆掉视图、不再摆（核心手里的尺寸留着：同一个槽再出现时核心不再问）。
    private func dropMissing() {
        let ids = Set(index.entries.map(\.id))
        for id in live.keys where !ids.contains(id) { retire(id) }
        for id in frames.keys where !ids.contains(id) { frames[id] = nil }
    }

    /// 核心忘了全部的图（外观变了）：之后会重新问尺寸。
    func forgetSizes() {
        given = [:]
        stale = []
        settling?.cancel()
        settling = nil
    }

    // MARK: 尺寸

    /// 核心问这一槽多大：宽是一栏，高按内容量。不认识的答 0。
    func size(of id: String, columnWidth: CGFloat) -> CGSize {
        let size = CGSize(width: max(columnWidth, 1), height: height(of: id, width: columnWidth) ?? 0)
        given[id] = size
        return size
    }

    /// 这一槽在这个宽下多高（点，向上取整）；不认识为 nil。量过、版本没变的用量过的。
    private func height(of id: String, width: CGFloat) -> CGFloat? {
        guard let source else { return nil }
        let version = source.slotVersion(id)
        if let known = measured[id], known.width == width, known.version == version { return known.height }
        guard let content = source.slotContent(id) else { return nil }
        if let slot = live[id] {
            slot.rootView = root(content, id: id)
        }
        let measurer = measurer ?? Self.controller(root(content, id: nil))
        self.measurer = measurer
        measurer.rootView = root(content, id: nil)
        fits += 1
        let height = Self.fit(measurer, width: width)
        // 量完放掉：它抓着内容（内容又抓着用处的模型）。
        measurer.rootView = MarkdownSlotRoot(content: AnyView(EmptyView()))
        measured[id] = Measured(width: width, version: version, height: height)
        return height
    }

    /// 一个槽最高多高（画布的纹理有上限；内容撑不满的不会到这么高）。
    static let maxHeight: CGFloat = 8_000

    private static func fit(_ controller: MarkdownSlotController, width: CGFloat) -> CGFloat {
        let size = controller.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        return clampedHeight(size.height)
    }

    private static func clampedHeight(_ height: CGFloat) -> CGFloat {
        guard height.isFinite else { return 1 }
        return min(max(ceil(height), 1), maxHeight)
    }

    /// 栏宽变了，核心手里的尺寸换成新宽。拖着的时候一秒变几十次，只量露在视口里的，而且就用它们自己量：
    /// 另建一份量要好几毫秒一个（卡片里的字各是一个 Metal 文档），整篇一两百个就是半秒。别的先留着旧的高、
    /// 停稳了再量（`settle`）；那之前露出来的，按新宽排过自己会报（`reported`）。
    func refit(columnWidth: CGFloat) -> [(address: String, size: CGSize)] {
        let width = max(columnWidth, 1)
        var sizes: [(address: String, size: CGSize)] = []
        for (id, old) in given where old.width != width {
            var size = CGSize(width: width, height: old.height)
            if let slot = live[id], let frame = frames[id], isVisible(frame) {
                size.height = remeasure(slot, id: id, width: width)
                stale.remove(id)
            } else if old.height > 0 {
                stale.insert(id)
            }
            given[id] = size
            sizes.append((MarkdownDocumentSlot.address(id: id), size))
        }
        if settling == nil || near == nil { near = entriesNearby() }
        settling?.cancel()
        settling = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled else { return }
            await self?.settle()
        }
        return sizes
    }

    /// 用建着的那份自己量它在这个宽下多高。它在高度上撑满（`MarkdownSlotRoot`）：给 0 高，答的是内容自己的高。
    private func remeasure(_ slot: MarkdownSlotController, id: String, width: CGFloat) -> CGFloat {
        let height = Self.clampedHeight(slot.sizeThatFits(in: CGSize(width: width, height: 0)).height)
        measured[id] = Measured(width: width, version: source?.slotVersion(id) ?? 0, height: height)
        return height
    }

    private func isVisible(_ frame: CGRect) -> Bool {
        frame.maxY >= lastVisible.lowerBound && frame.minY <= lastVisible.upperBound
    }

    /// 栏宽停稳了：留着旧高的按新宽量，整篇按新宽排完（问到哪核心才排到哪，一次排完要上百毫秒），再一起交给核心、全部重摆。
    /// 干一会儿让一让；宽又变了就停下，`refit` 已经重新记下了。
    private func settle() async {
        var changed: [(String, CGSize)] = []
        var sliceStart = ContinuousClock.now
        func rest() async -> Bool {
            if ContinuousClock.now - sliceStart > Self.settleSlice {
                try? await Task.sleep(for: Self.settleSlice)
                sliceStart = .now
            }
            return !Task.isCancelled
        }
        while let id = stale.popFirst() {
            if let size = given[id],
               let height = live[id].map({ remeasure($0, id: id, width: size.width) }) ?? height(of: id, width: size.width),
               abs(height - size.height) > 0.5 {
                changed.append((id, CGSize(width: size.width, height: height)))
            }
            guard await rest() else { return }
        }
        var next = 0
        while next < index.entries.count {
            layOut?(index.entries[next].range)
            next += 1
            guard await rest() else { return }
        }
        while catchUp?() == true {
            guard await rest() else { return }
        }
        settling = nil
        give(changed)
        didSettle?()
    }

    private func root(_ content: AnyView, id: String?) -> MarkdownSlotRoot {
        MarkdownSlotRoot(content: content, report: id.map { id in { [weak self] height in self?.reported(id, height: height) } })
    }

    /// 建好的视图里内容的高度变了（展开、多了一行）。
    private func reported(_ id: String, height: CGFloat) {
        let height = Self.clampedHeight(height)
        guard live[id] != nil, let size = given[id], abs(size.height - height) > 0.5, let source else { return }
        measured[id] = Measured(width: size.width, version: source.slotVersion(id), height: height)
        give([(id, CGSize(width: size.width, height: height))])
    }

    /// 这几槽的内容变了（模型的状态变了）：建好的换上新内容，量过的重量；高度变了的交给核心。
    func refresh(_ ids: some Sequence<String>) {
        guard let source else { return }
        var changed: [(String, CGSize)] = []
        for id in ids {
            let content = source.slotContent(id)
            if let slot = live[id], let content {
                slot.rootView = root(content, id: id)
            }
            measured[id] = nil
            guard let size = given[id] else { continue }
            let height = content == nil ? 0 : (self.height(of: id, width: size.width) ?? 0)
            if abs(height - size.height) > 0.5 { changed.append((id, CGSize(width: size.width, height: height))) }
        }
        give(changed)
    }

    private func give(_ sizes: [(String, CGSize)]) {
        guard !sizes.isEmpty else { return }
        for (id, size) in sizes { given[id] = size }
        giveSizes?(sizes.map { (MarkdownDocumentSlot.address(id: $0.0), $0.1) })
        didResize?()
    }

    // MARK: 提前量

    private(set) var aheadOfTime: Task<Void, Never>?
    /// 视图还没排过、不知道一栏多宽时要量的：第一次排完再量。
    private(set) var waitingForWidth: [String] = []
    /// 另建一份量过几次（测试用）。
    private(set) var fits = 0

    /// 马上要接进来的一页里的槽（往上翻时的前一页）：先一个个量好，接的那一下就不用再量。量一张卡片要两三毫秒，
    /// 十来张连着量就掉几帧；量一会儿让一让，用户正滚着也不卡。
    func measureAhead(_ ids: [String], columnWidth: CGFloat) {
        aheadOfTime?.cancel()
        waitingForWidth = columnWidth > 1 ? [] : ids
        guard !ids.isEmpty, columnWidth > 1 else { return }
        aheadOfTime = Task { [weak self] in
            for id in ids {
                try? await Task.sleep(for: Self.settleSlice)
                // 栏宽在变时让给 `settle`；下一次换文档还会再叫。
                guard !Task.isCancelled, let self, self.settling == nil else { return }
                _ = self.height(of: id, width: columnWidth)
            }
        }
    }

    // MARK: 位置

    /// 排版变了：问核心每个排到过的槽在哪（`range_place` 找那一块、`image_at` 读图的框）。
    /// `columnLeft` / `columnWidth`：一栏在视图里从哪起、多宽（读图的框时点在一栏中间）。
    /// `shift`：排到视口上面的槽把读者看着的字推走了多少，宿主挪滚动位置补上。
    /// `window` / `visible`：同 `updateLive`（补之前的位置）。
    func place(core: MarkdownCoreHandle, columnLeft: CGFloat, columnWidth: CGFloat, window: ClosedRange<CGFloat>,
               visible: ClosedRange<CGFloat>, shift: inout MarkdownReaderShift) {
        guard !index.entries.isEmpty else {
            if !frames.isEmpty { frames = [:] }
            return
        }
        func frame(of entry: MarkdownSlotIndex.Entry) -> CGRect? {
            guard let size = given[entry.id], size.height > 0,
                  let place = core.place(of: entry.range, shift: &shift) else { return nil }
            let probe = CGPoint(x: columnLeft + min(size.width, columnWidth) / 2, y: (place.top + place.bottom) / 2)
            if let image = core.image(at: probe), image.address == entry.address { return image.frame }
            if let image = core.image(at: CGPoint(x: columnLeft + 2, y: probe.y)), image.address == entry.address { return image.frame }
            return nil
        }
        var entries = index.entries[...]
        if settling != nil, let start = near {
            near = entriesNearby(from: start.clamped(to: 0..<entries.count), window: window) { entry in
                // 排到上面的把这一块推下去多少，视口就要跟着挪多少：按挪之前的位置比。
                frame(of: entry)?.offsetBy(dx: 0, dy: -shift.distance)
            }
            entries = near.map { index.entries[$0] } ?? []
        }
        var placed: [String: CGRect] = [:]
        for entry in entries where placed[entry.id] == nil {
            placed[entry.id] = frame(of: entry)
        }
        frames = placed
        lastWindow = window.shifted(by: shift.distance)
        lastVisible = visible.shifted(by: shift.distance)
        for (id, slot) in live {
            if let frame = placed[id] { setFrame(slot, frame) } else { retire(id) }
        }
    }

    /// 上一次建拆视图的那一段里是哪几个槽；一个都没有时是空的一段，位置在视口那里。按摆好的位置算，不问核心。
    private func entriesNearby() -> Range<Int>? {
        guard let window = lastWindow else { return nil }
        let entries = index.entries
        let low = entries.firstIndex { entry in frames[entry.id].map { $0.maxY >= window.lowerBound } ?? false } ?? entries.count
        let high = entries.lastIndex { entry in frames[entry.id].map { $0.minY <= window.upperBound } ?? false }.map { $0 + 1 } ?? 0
        return low..<max(low, high)
    }

    /// 栏宽还在变：从 `start`（变之前视口附近的那几个）往上往下找，到出了 `window` 为止。每问一个核心就排到那里，
    /// 整篇都问的话每一步都是整篇重排一遍。
    private func entriesNearby(from start: Range<Int>, window: ClosedRange<CGFloat>,
                               frame: (MarkdownSlotIndex.Entry) -> CGRect?) -> Range<Int> {
        let entries = index.entries
        var low = start.lowerBound, high = start.upperBound
        while low > 0 {
            if let above = frame(entries[low - 1]), above.maxY < window.lowerBound { break }
            low -= 1
        }
        while high < entries.count {
            if let below = frame(entries[high]), below.minY > window.upperBound { break }
            high += 1
        }
        while low < high, let first = frame(entries[low]), first.maxY < window.lowerBound { low += 1 }
        while low < high, let last = frame(entries[high - 1]), last.minY > window.upperBound { high -= 1 }
        return low..<high
    }

    /// 这个高度上是哪个槽（它在源码里从哪个字节起）；不在槽上为 nil。槽上没有字，问核心离哪个字近会落空。
    func sourceOffset(atY y: CGFloat) -> Int? {
        guard let id = frames.first(where: { $0.value.minY <= y && y < $0.value.maxY })?.key else { return nil }
        return index.entries.first { $0.id == id }?.range.lowerBound
    }

    /// 建拆视图：`window`（文档坐标，视口 `visible` 上下各一屏）里的槽建好、摆好，外面的拆掉。滚动时只用摆好的位置算，不问核心。
    /// 栏宽还在变时只建露在视口里的：重排会让边上的在一屏开外进进出出，每进一次就新建一遍。
    func updateLive(window: ClosedRange<CGFloat>, visible: ClosedRange<CGFloat>) {
        lastWindow = window
        lastVisible = visible
        guard let container, let source else { return }
        func inside(_ frame: CGRect) -> Bool { frame.maxY >= window.lowerBound && frame.minY <= window.upperBound }
        // 先收出去的：进来的正好用上它们。
        for id in live.keys {
            if let frame = frames[id], !inside(frame) { retire(id) }
        }
        if settling != nil {
            // 原来在视口外、只挪了位置的，露出来了按新宽排。
            for (id, slot) in live { if let frame = frames[id] { setFrame(slot, frame) } }
        }
        for (id, frame) in frames where live[id] == nil && (settling == nil ? inside(frame) : isVisible(frame)) {
            guard let content = source.slotContent(id) else { continue }
            if let key = source.slotReuseKey(id), let spare = spares[key]?.popLast() {
                live[id] = spare
                spare.rootView = root(content, id: id)
                setFrame(spare, frame)
                spare.view.isHidden = false
                continue
            }
            let controller = Self.controller(root(content, id: id))
            live[id] = controller
            setFrame(controller, frame)
            #if canImport(AppKit)
            if let above { container.addSubview(controller.view, positioned: .above, relativeTo: above) } else {
                container.addSubview(controller.view)
            }
            #else
            container.addSubview(controller.view)
            #endif
        }
    }

    /// 这个槽的视图用完了：能重用的藏起来留几个，别的拆掉。
    private func retire(_ id: String) {
        guard let slot = live.removeValue(forKey: id) else { return }
        if let key = source?.slotReuseKey(id), spares[key, default: []].count < Self.sparesPerKey {
            // 先藏再给别的槽用：藏起来键盘焦点才离开。直接换内容的话，焦点留在「撤回」上，按空格撤回的就是新的那一条。
            slot.view.isHidden = true
            spares[key, default: []].append(slot)
        } else {
            slot.view.removeFromSuperview()
        }
    }

    /// 放掉留着的宿主（换了文档、换了用处、离开窗口）：它们抓着最后画的内容，内容又抓着用处的模型。
    func dropSpares() {
        for slot in spares.values.joined() { slot.view.removeFromSuperview() }
        spares = [:]
    }

    private func setFrame(_ slot: MarkdownSlotController, _ frame: CGRect) {
        let view: MarkdownSlotPlatformView = slot.view
        var frame = frame
        // 栏宽还在变、没露在视口里：只挪过去，不叫它按新宽重排。
        if settling != nil, !isVisible(frame) { frame.size = view.frame.size }
        if view.frame != frame { view.frame = frame }
    }

    private static func controller(_ root: MarkdownSlotRoot) -> MarkdownSlotController {
        let controller = MarkdownSlotController(rootView: root)
        #if canImport(AppKit)
        controller.sizingOptions = []
        controller.view.wantsLayer = true
        #else
        controller.sizingOptions = []
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        #endif
        return controller
    }

    // MARK: 给宿主、测试

    /// 建好的槽的视图，按文档里的顺序（读屏把它们插在文档的各项之间）。
    var liveViews: [(id: String, offset: Int, view: MarkdownSlotPlatformView)] {
        index.entries.compactMap { entry in
            live[entry.id].map { slot -> (id: String, offset: Int, view: MarkdownSlotPlatformView) in
                let view: MarkdownSlotPlatformView = slot.view
                return (entry.id, entry.range.lowerBound, view)
            }
        }
    }

    /// 把建好的槽按它在文档里的位置插进读屏的各项（`elements`，按文档的顺序；`offset`：那一项从哪个字节起）。
    func interleaved<Element>(with elements: [Element], offset: (Element) -> Int) -> [Any] {
        var merged: [Any] = []
        var pending = liveViews[...]
        for element in elements {
            let start = offset(element)
            while let slot = pending.first, slot.offset < start {
                merged.append(slot.view)
                pending = pending.dropFirst()
            }
            merged.append(element)
        }
        return merged + pending.map(\.view)
    }

    /// 这一点落在哪个建好的槽的视图里（iOS 的点按、长按让开它）。
    func contains(_ view: MarkdownSlotPlatformView?) -> Bool {
        var current = view
        while let candidate = current {
            if live.values.contains(where: { $0.view === candidate }) { return true }
            current = candidate.superview
        }
        return false
    }

    var liveIDs: Set<String> { Set(live.keys) }
    /// 藏着等重用的视图（不进读屏）。
    var spareViews: [MarkdownSlotPlatformView] { spares.values.joined().map(\.view) }
    func givenSize(_ id: String) -> CGSize? { given[id] }
}
