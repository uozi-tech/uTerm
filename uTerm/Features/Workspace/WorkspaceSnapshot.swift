import UPaneGroups
import UPaneTree
import Foundation

/// 持久化用的布局树快照。叶子记录 `serverProfileID`。
nonisolated indirect enum NodeSnapshot: Codable, Equatable, Sendable {
    case leaf(serverProfileID: UUID)
    case split(direction: SplitDirection, fraction: Double,
               first: NodeSnapshot, second: NodeSnapshot)
}

// 自定义 Codable —— `leaf` 解码时兼容含 kind 字段的 pane-types 时期旧快照。
// 冲突说明：把 `Codable` 写在主声明（`nonisolated` 类型）上而非扩展上，
// 否则在 main-actor 默认隔离的模块里扩展会让该 conformance 变成 main-actor 隔离。
extension NodeSnapshot {
    private enum CodingKeys: String, CodingKey { case leaf, split }
    private enum LeafKeys: String, CodingKey { case serverProfileID, kind }  // kind 保留键名，仅为兼容旧 JSON
    private enum SplitKeys: String, CodingKey { case direction, fraction, first, second }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.leaf) {
            let leaf = try container.nestedContainer(keyedBy: LeafKeys.self, forKey: .leaf)
            // 老 JSON 可能含 kind 字段（pane-types 时期），统一忽略。
            self = .leaf(serverProfileID: try leaf.decode(UUID.self, forKey: .serverProfileID))
        } else if container.contains(.split) {
            let split = try container.nestedContainer(keyedBy: SplitKeys.self, forKey: .split)
            self = .split(
                direction: try split.decode(SplitDirection.self, forKey: .direction),
                fraction: try split.decode(Double.self, forKey: .fraction),
                first: try split.decode(NodeSnapshot.self, forKey: .first),
                second: try split.decode(NodeSnapshot.self, forKey: .second))
        } else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "NodeSnapshot 既非 leaf 也非 split"))
        }
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .leaf(let serverProfileID):
            var leaf = container.nestedContainer(keyedBy: LeafKeys.self, forKey: .leaf)
            try leaf.encode(serverProfileID, forKey: .serverProfileID)
        case .split(let direction, let fraction, let first, let second):
            var split = container.nestedContainer(keyedBy: SplitKeys.self, forKey: .split)
            try split.encode(direction, forKey: .direction)
            try split.encode(fraction, forKey: .fraction)
            try split.encode(first, forKey: .first)
            try split.encode(second, forKey: .second)
        }
    }
}

extension NodeSnapshot {
    /// 深度优先摊平成 `serverProfileID` 序列（保序）。老快照迁移时，非活动标签的
    /// 每个窗格各降成第一个组里的一个标签，用的就是这个序列。
    nonisolated var leafServerIDs: [UUID] {
        switch self {
        case .leaf(let serverProfileID):
            return [serverProfileID]
        case .split(_, _, let first, let second):
            return first.leafServerIDs + second.leafServerIDs
        }
    }
}

/// 一个标签的快照。
nonisolated struct TabSnapshot: Codable, Equatable, Sendable {
    var title: String
    var layout: NodeSnapshot
}

/// 终端组树里一个标签的快照 —— 组件 `UPaneGroupsSnapshot` 的泛型载荷。
/// 记「连哪台服务器 + 标题」和会话 id。会话本身在 `uterm-holder` 里，还活着就接回，不在了就按这个 id 重新连。
nonisolated struct TerminalTabSnapshot: Codable, Equatable, Sendable {
    var serverProfileID: UUID
    var title: String
    /// 旧快照没有这个键。
    var sessionID: UUID?
}

/// 终端区的组树快照：一棵组树 + 每组的标签列表 + 每组 `activeIndex` + 活动组。
/// 编解码全部复用组件自带的 `UPaneGroupsModel.snapshot(_:)` / `restore(_:make:)`，
/// 这里只定标签载荷。快照里**不存 UUID** —— 组 id 与分屏节点 id 恢复时重新铸造。
typealias TerminalGroupsSnapshot = UPaneGroupsSnapshot<TerminalTabSnapshot>

/// 预览/编辑区打开文件的轻量快照。只保存远程路径和加载元信息；
/// 重连后内容通过 SFTP 重新读取，不保存编辑器正文或未保存修改。
nonisolated struct OpenFileSnapshot: Codable, Equatable, Sendable {
    var remotePath: String
    /// nil 表示保存快照时远端大小未知。Optional 同时兼容旧快照中的整数值。
    var byteSize: Int64?
    var mtimeWhenLoaded: Date?
}

// `AgentSnapshot` 已抽到共享文件 `Features/Agent/AgentSnapshot.swift`
// （随 `AssistantModel` 一并进入移动端 target）。

/// 整个工作区的快照。
nonisolated struct WorkspaceSnapshot: Codable, Equatable, Sendable {
    /// **最早的格式**：一个窗口级标签一棵窗格树。
    ///
    /// 读：只在 `terminalTabs` 与 `terminalGroups` 都缺失时用（`convertingLegacyTabs`，分屏保留）。
    /// 写：**仍然写**，作为降级回滚通道 —— 一个窗格一条、layout 恒为单叶，会话一条不丢。
    var tabs: [TabSnapshot]
    var activeTabIndex: Int?
    /// **上一版的格式**：终端区的一棵编辑组树。新版照写一份（每个窗格依次排进一个组）给上一版读；
    /// 新版只在 `terminalTabs` 缺失时用它迁移。
    var terminalGroups: TerminalGroupsSnapshot?
    /// **新格式**：终端区的标签条，每个标签一棵分屏树（`TerminalTabsModel`）。nil = 更早的快照。
    var terminalTabs: TerminalTabsSnapshot<TerminalTabSnapshot>?
    /// 窗口的 UI 状态（sidebar / inspector / 预览-终端比例）。
    /// 老的 workspace-<id>.json 没有这个字段，解码后为 nil，由 `WorkspaceModel`
    /// 用默认 `WorkspaceUIState()` 接住。
    var uiState: WorkspaceUIState?
    /// 左侧 SFTP 当前目录。nil 表示让连接逻辑使用远端 home。
    var fileBrowserPath: String?
    /// 预览/编辑区已打开的远程文件 tab。
    var openFiles: [OpenFileSnapshot]?
    var activeFileIndex: Int?
    /// 右侧 Agent 对话框状态。nil 表示旧快照或没有可恢复状态。
    var agentState: AgentSnapshot?

    init(tabs: [TabSnapshot],
         activeTabIndex: Int?,
         terminalGroups: TerminalGroupsSnapshot? = nil,
         terminalTabs: TerminalTabsSnapshot<TerminalTabSnapshot>? = nil,
         uiState: WorkspaceUIState? = nil,
         fileBrowserPath: String? = nil,
         openFiles: [OpenFileSnapshot]? = nil,
         activeFileIndex: Int? = nil,
         agentState: AgentSnapshot? = nil) {
        self.tabs = tabs
        self.activeTabIndex = activeTabIndex
        self.terminalGroups = terminalGroups
        self.terminalTabs = terminalTabs
        self.uiState = uiState
        self.fileBrowserPath = fileBrowserPath
        self.openFiles = openFiles
        self.activeFileIndex = activeFileIndex
        self.agentState = agentState
    }
}

// MARK: - 终端区：新格式优先，老格式迁移

extension WorkspaceSnapshot {
    /// 终端区该恢复成什么样的标签。
    ///
    /// 新快照直接取 `terminalTabs`；上一版的快照（只有 `terminalGroups`）每个窗格变成一个标签（旧的分屏丢掉）；
    /// 更早的快照（只有 `tabs`）本来就是「每个标签一棵窗格树」，原样转过来，分屏保留。
    nonisolated var terminalTabsForRestore: TerminalTabsSnapshot<TerminalTabSnapshot> {
        if let terminalTabs { return terminalTabs }
        if let terminalGroups { return TerminalTabsSnapshot(legacy: terminalGroups) }
        return Self.convertingLegacyTabs(tabs, activeTabIndex: activeTabIndex)
    }

    /// 最早的格式（每个窗口级标签一棵窗格树）→ 标签条：一一对应，树里每个叶子一格。
    nonisolated static func convertingLegacyTabs(
        _ tabs: [TabSnapshot], activeTabIndex: Int?) -> TerminalTabsSnapshot<TerminalTabSnapshot> {
        let converted = tabs.map { tab -> UPaneGroupsSnapshot<TerminalTabSnapshot> in
            var groups: [TerminalGroupsSnapshot.Group] = []
            func convert(_ node: NodeSnapshot) -> TerminalGroupsSnapshot.Node {
                switch node {
                case .leaf(let serverProfileID):
                    groups.append(.init(tabs: [TerminalTabSnapshot(serverProfileID: serverProfileID, title: tab.title)],
                                        activeIndex: 0))
                    return .leaf(groupIndex: groups.count - 1)
                case .split(let direction, let fraction, let first, let second):
                    let lhs = convert(first)
                    let rhs = convert(second)
                    return .split(direction: direction, fraction: fraction, first: lhs, second: rhs)
                }
            }
            let root = convert(tab.layout)
            return UPaneGroupsSnapshot(root: root, groups: groups, activeGroupIndex: 0)
        }
        let active = activeTabIndex.flatMap { converted.indices.contains($0) ? $0 : nil } ?? (converted.isEmpty ? nil : 0)
        return TerminalTabsSnapshot(tabs: converted, activeTab: active)
    }
}

