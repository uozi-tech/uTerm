import Foundation

/// Code 右侧面板里的一个标签。`id` 认的是同一样东西：名字变了、会话接回来换了对象，还是同一个标签。
nonisolated struct CodePanelItem: Codable, Identifiable, Equatable, Sendable {
    nonisolated enum Kind: String, Codable, CaseIterable, Sendable {
        /// 会话总览，固定在最前。
        case sessions
        /// bot 正在做的每一步。
        case process
        /// 一个会话、派出的任务、一份记录；`ref` 见 `CodeTabModel.panelItem(of:)`。
        case chat
        /// 一个子代理、后台命令；`session` 是谁派的，`ref` 是它的编号。
        case agent
        /// 一个文件；`ref` 是路径。
        case file

        var widthKey: String {
            switch self {
            case .sessions: DefaultsKey.codePanelSessionsWidth
            case .process: DefaultsKey.codePanelProcessWidth
            case .chat, .agent: DefaultsKey.codePanelChatWidth
            case .file: DefaultsKey.codePanelFilesWidth
            }
        }

        var defaultWidth: Double {
            switch self {
            case .sessions: 330
            case .process: 420
            case .chat, .agent: 480
            case .file: 520
            }
        }
    }

    var kind: Kind
    var ref = ""
    var session: String?
    /// 上次看到的名字：重开之后、会话还没接回来时先写它。
    var name = ""

    var id: String { [kind.rawValue, session ?? "", ref].joined(separator: "\n") }
    var isClosable: Bool { kind != .sessions }
    /// 还没有会话 ID 的新会话只在内存里认得。
    var isPersistent: Bool { !ref.hasPrefix(Self.temporary) && session?.hasPrefix(Self.temporary) != true }

    static let sessions = CodePanelItem(kind: .sessions)
    static let process = CodePanelItem(kind: .process)
    static let temporary = "chat:"
    static func file(_ path: String) -> CodePanelItem { CodePanelItem(kind: .file, ref: path, name: (path as NSString).lastPathComponent) }
}

/// 一个项目、一个 bot 打开的标签，不含固定的「会话」。
nonisolated struct CodePanelStack: Codable, Equatable, Sendable {
    /// 开得再多也只留这些，先关最久以前开的、没在看的。
    static let limit = 40

    var items: [CodePanelItem] = []
    /// nil = 「会话」。
    var selected: String?

    var all: [CodePanelItem] { [.sessions] + items }
    var current: CodePanelItem { items.first { $0.id == selected } ?? .sessions }

    /// 已经开着的切过去，不重复开。
    mutating func open(_ item: CodePanelItem) {
        selected = item.id
        guard item.isClosable else { return selected = nil }
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            if !item.name.isEmpty { items[index].name = item.name }
        } else {
            items.append(item)
        }
    }

    /// 超出 `limit` 的，由调用方关（文件要先存）。
    var overflow: [CodePanelItem] {
        guard items.count > Self.limit else { return [] }
        return Array(items.filter { $0.id != selected && $0.kind != .process }.prefix(items.count - Self.limit))
    }

    /// 关掉正在看的，看它右边那个，没有就左边那个。
    mutating func close(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items.remove(at: index)
        if selected == id { selected = items.isEmpty ? nil : items[min(index, items.count - 1)].id }
    }

    /// 挪到 `target` 那一格。
    mutating func move(_ id: String, to target: String) {
        guard id != target, let from = items.firstIndex(where: { $0.id == id }), let to = items.firstIndex(where: { $0.id == target }) else { return }
        items.insert(items.remove(at: from), at: to)
    }

    /// 往左（-1）、往右（1）换一格，读屏用。
    mutating func shift(_ id: String, by offset: Int) {
        guard let from = items.firstIndex(where: { $0.id == id }), items.indices.contains(from + offset) else { return }
        items.swapAt(from, from + offset)
    }

    /// 上一个、下一个，到头绕回去。
    mutating func step(_ offset: Int) {
        let all = all, index = all.firstIndex { $0.id == current.id } ?? 0
        let next = all[(index + offset + all.count) % all.count]
        selected = next.isClosable ? next.id : nil
    }

    var persistent: CodePanelStack { CodePanelStack(items: items.filter(\.isPersistent), selected: selected) }
}

/// 各个项目、bot 的标签存在这台 Mac，最近用过的在后面。
nonisolated struct CodePanelArchive: Codable, Equatable, Sendable {
    nonisolated struct Entry: Codable, Equatable, Sendable {
        /// 哪台机器、哪个项目或 bot。
        var scope: String
        var stack: CodePanelStack
    }

    static let limit = 60
    var entries: [Entry] = []

    subscript(scope: String) -> CodePanelStack? { entries.last { $0.scope == scope }?.stack }

    mutating func set(_ stack: CodePanelStack, for scope: String) {
        entries.removeAll { $0.scope == scope }
        entries.append(Entry(scope: scope, stack: stack.persistent))
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }

    static func load(_ defaults: UserDefaults) -> CodePanelArchive {
        defaults.data(forKey: DefaultsKey.codePanelTabs).flatMap { try? JSONDecoder().decode(CodePanelArchive.self, from: $0) } ?? CodePanelArchive()
    }

    func save(_ defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: DefaultsKey.codePanelTabs) }
    }
}
