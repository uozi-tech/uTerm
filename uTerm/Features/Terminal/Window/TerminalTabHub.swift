import AppKit
import Foundation
import UPaneGroups

/// 终端窗口之间搬标签（同浏览器）：拖到别的窗口的标签条、拖到别的窗口的窗格边上、拖出成新窗口、「移到新窗口」。
///
/// 各终端窗口出现时在这里登记自己的 `TerminalWindowModel`，搬的时候按标签 id 找到来源窗口。拖出成新窗口分两步：
/// 先记下「这个新窗口要接哪个标签」（`prepareTearOff`），调用方用 `openWindow` 开窗口（只能在 Scene 环境里开），
/// 新窗口出现时认领（`claimTearOff`）。
@MainActor
final class TerminalTabHub {
    static let shared = TerminalTabHub()

    private struct WeakWindow {
        weak var model: TerminalWindowModel?
    }

    private struct TearOff {
        weak var source: TerminalWindowModel?
        let tabID: UUID
    }

    private var windows: [UUID: WeakWindow] = [:]
    private var tearOffs: [UUID: TearOff] = [:]
    /// 拖出来的新窗口摆在哪（左上角，屏幕坐标）：窗口对象出现时摆（`placeIfPending`）。
    private var placements: [UUID: NSPoint] = [:]

    init() {}

    func register(windowID: UUID, model: TerminalWindowModel) {
        windows[windowID] = WeakWindow(model: model)
        model.acceptsTabsDroppedOnPanes(via: self)
    }

    func unregister(windowID: UUID) {
        windows[windowID] = nil
        tearOffs[windowID] = nil
        placements[windowID] = nil
    }

    func model(forWindow windowID: UUID) -> TerminalWindowModel? { windows[windowID]?.model }

    /// 登记着的终端窗口。
    var models: [TerminalWindowModel] { windows.values.compactMap(\.model) }

    /// 哪个终端窗口里有这个标签。
    func window(containing tabID: UUID) -> TerminalWindowModel? {
        windows.values.lazy.compactMap(\.model).first { $0.strip.order.contains(tabID) }
    }

    /// 标签拖到 `target` 的标签条上（`slot` 是落位）：本窗口的就是重排，别的窗口的就搬过来。
    @discardableResult
    func moveTab(_ tabID: UUID, into target: TerminalWindowModel, at slot: UPaneReorderSlot) -> Bool {
        guard let source = window(containing: tabID) else { return false }
        return source.moveTab(tabID, to: target, at: slot)
    }

    /// 准备把 `source` 的一个标签拖出成新窗口：返回新窗口的 id（调用方拿它开窗口），新窗口出现时认领。
    /// 窗口里只有这一个标签时不拖出（拖出来还是同一个样子），返回 nil。
    func prepareTearOff(_ tabID: UUID, from source: TerminalWindowModel, topLeft: NSPoint? = nil) -> UUID? {
        guard source.strip.order.count > 1, source.strip.order.contains(tabID) else { return nil }
        let windowID = UUID()
        tearOffs[windowID] = TearOff(source: source, tabID: tabID)
        if let topLeft { placements[windowID] = topLeft }
        return windowID
    }

    /// 新窗口出现时认领拖出来的标签。返回 true = 这个窗口是拖出来的（不再开默认的第一个标签）。
    func claimTearOff(windowID: UUID, into target: TerminalWindowModel) -> Bool {
        guard let tearOff = tearOffs.removeValue(forKey: windowID) else { return false }
        guard let source = tearOff.source else { return false }
        return source.moveTab(tearOff.tabID, to: target, at: .end)
    }

    /// 拖出来的窗口摆到松手的地方。
    func placeIfPending(windowID: UUID, window: NSWindow) {
        guard let topLeft = placements.removeValue(forKey: windowID) else { return }
        window.setFrameTopLeftPoint(topLeft)
    }
}
