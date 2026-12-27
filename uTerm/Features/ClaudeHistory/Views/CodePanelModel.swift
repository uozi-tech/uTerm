import Foundation
import Observation

/// Code 右侧面板摆在哪、多宽。
nonisolated enum CodePanelLayout {
    enum Placement: Equatable, Sendable {
        /// 和对话并排。
        case inline(Double)
        /// 放不下：浮在对话上面，对话、输入框一点不挤。
        case overlay(Double)

        var width: Double {
            switch self {
            case .inline(let width), .overlay(let width): width
            }
        }
    }

    static let minimumWidth = 280.0
    static let maximumWidth = 960.0
    /// 浮着的时候左边至少露出这么多，点一下收起。
    static let overlayMargin = 40.0

    /// `available`：对话和面板一共多宽。对话至少留 `CodeTabLayout.minimumDetailWidth`，用户要的更宽就先压面板。
    static func placement(available: Double, wanted: Double) -> Placement {
        let room = available - CodeTabLayout.minimumDetailWidth - 1
        if room >= minimumWidth { return .inline(min(max(wanted, minimumWidth), room)) }
        return .overlay(min(max(wanted, minimumWidth), max(available - overlayMargin, 0)))
    }
}

/// Code 右侧的面板：会话总览、bot 的过程、旁边打开的文件，同一时间只有一块。开没开、各个标签多宽记在本机。
@MainActor
@Observable
final class CodePanelModel {
    nonisolated enum Tab: String, CaseIterable, Sendable {
        case sessions, process, files

        var widthKey: String {
            switch self {
            case .sessions: DefaultsKey.codePanelSessionsWidth
            case .process: DefaultsKey.codePanelProcessWidth
            case .files: DefaultsKey.codePanelFilesWidth
            }
        }

        var defaultWidth: Double {
            switch self {
            case .sessions: 330
            case .process: 420
            case .files: 520
            }
        }
    }

    private(set) var isOpen: Bool
    /// 浮着的那一份单独记：窗口一窄、下次启动时不会自己盖上来。
    private(set) var isOverlayShown = false
    /// 点了哪个标签；此刻没有这个标签（离开了 bot）时由 `shownTab` 换成「会话」。
    private(set) var tab = Tab.sessions
    /// 此刻放不下、要浮着；布局时报来（`setCompact`）。
    private(set) var isCompact = false
    @ObservationIgnored private var keepsOverlay = false
    let overview = AgentOverviewModel()
    let files: CodePanelFiles
    private var widths: [Tab: Double]
    /// 测试宿主和正式版共用一份偏好，不往里写。
    @ObservationIgnored private let persists: Bool
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        persists = defaults !== UserDefaults.standard || !TestHostEnvironment.isActive
        files = CodePanelFiles()
        isOpen = defaults.bool(forKey: DefaultsKey.codePanelOpen)
        widths = Dictionary(uniqueKeysWithValues: Tab.allCases.map { tab in
            let stored = defaults.double(forKey: tab.widthKey)
            return (tab, stored > 0 ? stored : tab.defaultWidth)
        })
    }

    func width(of tab: Tab) -> Double { widths[tab] ?? tab.defaultWidth }
    /// 拖动中每一下都调，松手时 `saveWidth`。
    func setWidth(_ width: Double, of tab: Tab) { widths[tab] = min(max(width, CodePanelLayout.minimumWidth), CodePanelLayout.maximumWidth) }
    func saveWidth(of tab: Tab) { if persists { defaults.set(width(of: tab), forKey: tab.widthKey) } }

    var isShown: Bool { isCompact ? isOverlayShown : isOpen }

    func shownTab(among tabs: [Tab]) -> Tab { tabs.contains(tab) ? tab : .sessions }

    func toggle() { isShown ? close() : open(tab) }

    func open(_ tab: Tab) {
        self.tab = tab
        if isCompact { isOverlayShown = true } else { setOpen(true) }
    }

    func close() {
        if isCompact { isOverlayShown = false } else { setOpen(false) }
    }

    /// 已经在看它就收起，否则切过去。
    func toggle(_ tab: Tab, among tabs: [Tab]) {
        if isShown, shownTab(among: tabs) == tab { close() } else { open(tab) }
    }

    /// 浮着时点了一个会话：收起浮层。
    func dismissOverlay() { isOverlayShown = false }

    func setCompact(_ isCompact: Bool) {
        self.isCompact = isCompact
        if !keepsOverlay { isOverlayShown = false }
    }

    /// 画廊：不管窗口多宽都打开着。
    func catalogOpen(_ tab: Tab) {
        self.tab = tab
        (isOpen, isOverlayShown, keepsOverlay) = (true, true, true)
    }

    private func setOpen(_ isOpen: Bool) {
        self.isOpen = isOpen
        if persists { defaults.set(isOpen, forKey: DefaultsKey.codePanelOpen) }
    }
}

/// 面板「文件」标签里开着的文件，各归开它的会话：换了会话只看得见它自己的，换回来还在。
/// 文档的读写、自动保存归窗口的 `FilePreviewModel`，这里只记谁开了哪几个。
@MainActor
@Observable
final class CodePanelFiles {
    private var buffers: [UUID: [FileBuffer]] = [:]
    private var selected: [UUID: UUID] = [:]
    /// 键盘焦点在文件里：⌘W 关它，不关窗口。
    @ObservationIgnored var isFocused: () -> Bool = { false }

    func list(of owner: UUID?) -> [FileBuffer] { owner.flatMap { buffers[$0] } ?? [] }

    func current(of owner: UUID?) -> FileBuffer? {
        let list = list(of: owner)
        return list.first { $0.id == owner.flatMap { selected[$0] } } ?? list.last
    }

    func buffer(at path: String, of owner: UUID) -> FileBuffer? { buffers[owner]?.first { $0.remotePath == path } }

    /// 放进来并显示。上一个只是看看的（没改过）就地顶掉，返回它，由调用方放掉文档。
    func add(_ buffer: FileBuffer, owner: UUID) -> FileBuffer? {
        let replaced = current(of: owner).flatMap { $0.isDirty ? nil : $0 }
        var list = buffers[owner] ?? []
        if let index = list.firstIndex(where: { $0.id == replaced?.id }) { list[index] = buffer } else { list.append(buffer) }
        buffers[owner] = list
        selected[owner] = buffer.id
        return replaced
    }

    func select(_ id: UUID, owner: UUID) { selected[owner] = id }

    func remove(_ id: UUID) {
        for (owner, list) in buffers where list.contains(where: { $0.id == id }) {
            let rest = list.filter { $0.id != id }
            buffers[owner] = rest.isEmpty ? nil : rest
        }
    }

    /// 会话没了：它开的都拿出来，由调用方存好、放掉。
    func removeAll(where isGone: (UUID) -> Bool) -> [FileBuffer] {
        let gone = buffers.filter { isGone($0.key) }
        for owner in gone.keys { (buffers[owner], selected[owner]) = (nil, nil) }
        return gone.values.flatMap(\.self)
    }
}
