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

/// Code 右侧的面板：一排标签，同一时间只画选中的那一个。标签按项目或 bot 分开（`AgentOverviewScope.id`），换过去、换回来、重开 App 都还在。
/// 开没开、各种标签多宽记在本机。
@MainActor
@Observable
final class CodePanelModel {
    private(set) var isOpen: Bool
    /// 浮着的那一份单独记：窗口一窄、下次启动时不会自己盖上来。
    private(set) var isOverlayShown = false
    /// 此刻放不下、要浮着；布局时报来（`setCompact`）。
    private(set) var isCompact = false
    @ObservationIgnored private var keepsOverlay = false
    let overview = AgentOverviewModel()
    let files = CodePanelFiles()
    /// 键盘焦点在面板里：⌘W 关标签，不关窗口。
    @ObservationIgnored var isFocused: () -> Bool = { false }
    /// 点了标签：焦点跟过来。
    @ObservationIgnored var takeFocus: () -> Void = {}
    private var stacks: [String: CodePanelStack] = [:]
    @ObservationIgnored private var archive: CodePanelArchive
    @ObservationIgnored private var states: [String: CodePanelItemState] = [:]
    private var widths: [CodePanelItem.Kind: Double]
    /// 测试宿主和正式版共用一份偏好，不往里写。
    @ObservationIgnored private let persists: Bool
    @ObservationIgnored private let defaults: UserDefaults
    /// 是哪台机器：各台的同名目录不是一个项目。
    @ObservationIgnored private let place: String

    init(defaults: UserDefaults, place: String = "local") {
        self.defaults = defaults
        self.place = place
        persists = defaults !== UserDefaults.standard || !TestHostEnvironment.isActive
        isOpen = defaults.bool(forKey: DefaultsKey.codePanelOpen)
        archive = persists ? .load(defaults) : CodePanelArchive()
        widths = Dictionary(uniqueKeysWithValues: CodePanelItem.Kind.allCases.map { kind in
            let stored = defaults.double(forKey: kind.widthKey)
            return (kind, stored > 0 ? stored : kind.defaultWidth)
        })
    }

    // MARK: 宽

    func width(of kind: CodePanelItem.Kind) -> Double { widths[kind] ?? kind.defaultWidth }
    /// 拖动中每一下都调，松手时 `saveWidth`。
    func setWidth(_ width: Double, of kind: CodePanelItem.Kind) {
        let width = min(max(width, CodePanelLayout.minimumWidth), CodePanelLayout.maximumWidth)
        for other in CodePanelItem.Kind.allCases where other.widthKey == kind.widthKey { widths[other] = width }
    }
    func saveWidth(of kind: CodePanelItem.Kind) { if persists { defaults.set(width(of: kind), forKey: kind.widthKey) } }

    // MARK: 标签

    /// 没开过的：bot 先带着「过程」。
    func stack(in scope: AgentOverviewScope) -> CodePanelStack {
        stacks[scope.id] ?? archive[place + "|" + scope.id] ?? CodePanelStack(items: scope.isBot ? [.process] : [])
    }

    func current(in scope: AgentOverviewScope) -> CodePanelItem { stack(in: scope).current }

    /// 打开（或切到）一个标签，面板没开就打开。
    func open(_ item: CodePanelItem, in scope: AgentOverviewScope) {
        change(scope) { $0.open(item) }
        show()
    }

    /// 只切，不改面板开没开。
    func select(_ item: CodePanelItem, in scope: AgentOverviewScope) { change(scope) { $0.open(item) } }

    /// 文件的文档由调用方先关（`CodePanelFileHost.close`）。
    func close(_ id: String, in scope: AgentOverviewScope) {
        change(scope) { $0.close(id) }
        states[scope.id + "\n" + id]?.stop()
        states[scope.id + "\n" + id] = nil
    }

    func move(_ id: String, to target: String, in scope: AgentOverviewScope) { change(scope) { $0.move(id, to: target) } }
    func shift(_ id: String, by offset: Int, in scope: AgentOverviewScope) { change(scope) { $0.shift(id, by: offset) } }
    func step(_ offset: Int, in scope: AgentOverviewScope) { change(scope) { $0.step(offset) } }

    /// 名字变了：记下来，重开时先写它。
    func rename(_ id: String, to name: String, in scope: AgentOverviewScope) {
        guard !name.isEmpty, stack(in: scope).items.contains(where: { $0.id == id && $0.name != name }) else { return }
        change(scope) { stack in stack.items.firstIndex { $0.id == id }.map { stack.items[$0].name = name } }
    }

    /// 标签切走时画的东西都拆掉，只留它：滚到哪、展开了哪些、读着的记录。
    func state(of id: String, in scope: AgentOverviewScope) -> CodePanelItemState {
        let key = scope.id + "\n" + id
        if let state = states[key] { return state }
        let made = CodePanelItemState()
        states[key] = made
        return made
    }

    private func change(_ scope: AgentOverviewScope, _ edit: (inout CodePanelStack) -> Void) {
        let old = stack(in: scope)
        var stack = old
        edit(&stack)
        if stack != old { store(stack, for: scope.id) }
    }

    private func store(_ stack: CodePanelStack, for scope: String) {
        stacks[scope] = stack
        guard persists else { return }
        // 别的窗口可能存过别的项目：读最新的一份再改。
        archive = .load(defaults)
        archive.set(stack, for: place + "|" + scope)
        archive.save(defaults)
    }

    /// 文件的文档关掉了：它的标签跟着没了，不管开在哪个项目里。
    func forgetFile(_ buffer: FileBuffer) {
        for scope in files.scopes(of: buffer.id) {
            files.remove(buffer.id)
            guard var stack = stacks[scope] else { continue }
            stack.close(CodePanelItem.file(buffer.remotePath).id)
            store(stack, for: scope)
        }
    }

    // MARK: 开关

    var isShown: Bool { isCompact ? isOverlayShown : isOpen }

    func toggle() { isShown ? close() : show() }

    func show() { if isCompact { isOverlayShown = true } else { setOpen(true) } }

    func close() {
        if isCompact { isOverlayShown = false } else { setOpen(false) }
    }

    /// 已经在看它就收起，否则切过去。
    func toggle(_ item: CodePanelItem, in scope: AgentOverviewScope) {
        if isShown, current(in: scope).id == item.id { close() } else { open(item, in: scope) }
    }

    /// 浮着时点了一个会话：收起浮层。
    func dismissOverlay() { isOverlayShown = false }

    func setCompact(_ isCompact: Bool) {
        self.isCompact = isCompact
        if !keepsOverlay { isOverlayShown = false }
    }

    /// 画廊：不管窗口多宽都打开着。
    func catalogOpen(_ item: CodePanelItem, in scope: AgentOverviewScope) {
        select(item, in: scope)
        (isOpen, isOverlayShown, keepsOverlay) = (true, true, true)
    }

    private func setOpen(_ isOpen: Bool) {
        self.isOpen = isOpen
        if persists { defaults.set(isOpen, forKey: DefaultsKey.codePanelOpen) }
    }
}

/// 一个标签切走之后留着的。
@MainActor
@Observable
final class CodePanelItemState {
    @ObservationIgnored let feeds = ChatFeedCache { (session: AgentdSession) in AgentdSessionFeed(session: session) }
    @ObservationIgnored let control = AgentTranscriptMetalControl(keepsPosition: true)
    @ObservationIgnored let process = AgentProcessState()
    /// 历史记录、子代理的完整记录。
    var transcript: AgentTranscriptModel?

    func stop() { transcript?.setFollowing(false) }
}

/// 面板里开着的文件，各归打开它的项目或 bot。文档的读写、自动保存归窗口的 `FilePreviewModel`，这里只记哪个路径是哪一份。
@MainActor
@Observable
final class CodePanelFiles {
    private var buffers: [String: [String: FileBuffer]] = [:]

    func buffer(at path: String, in scope: AgentOverviewScope) -> FileBuffer? { buffers[scope.id]?[path] }
    func add(_ buffer: FileBuffer, in scope: AgentOverviewScope) { buffers[scope.id, default: [:]][buffer.remotePath] = buffer }

    func scopes(of id: UUID) -> [String] { buffers.filter { $0.value.values.contains { $0.id == id } }.map(\.key) }

    func remove(_ id: UUID) {
        for (scope, mine) in buffers { mine.first { $0.value.id == id }.map { buffers[scope]?[$0.key] = nil } }
    }

    /// bot 删了、Code 关了：它开的都拿出来，由调用方存好、放掉。
    func removeAll(where isGone: (_ scope: String) -> Bool = { _ in true }) -> [FileBuffer] {
        let gone = buffers.filter { isGone($0.key) }
        for scope in gone.keys { buffers[scope] = nil }
        return gone.values.flatMap(\.values)
    }
}
