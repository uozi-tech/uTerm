import Foundation
import Observation

/// 一个 bot：在某个目录里长期留着同一个会话（Claude Code、Codex 或 Antigravity），由常驻的 `agentd` 跑。只存本机，不跨设备同步：
/// 目录、编码工具与它们的登录都是这台 Mac 上的。说明见 `docs/bots.md`。
nonisolated struct BotProfile: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// 能跑 bot 的编码工具。
    static let tools: [AgentHistoryTool] = [.claude, .codex, .antigravity]

    var id: UUID
    var name: String
    /// 绝对路径。会话在这里跑，项目的规则与技能从这里读。
    var directory: String
    /// 新会话里自动说的第一句话，通常是一个技能（如 `/triage`）。可以空着。
    var startPrompt: String
    var tool: AgentHistoryTool
    /// nil = 编码工具自己的缺省。派出的任务用什么模型由 bot 自己选，不受它限制。
    var model: String?
    /// 推理强度；nil = 编码工具自己的缺省。
    var effort: String?
    /// `AgentdApprovalMode` 的原始值。
    var approval: String
    /// 一直接着往下聊的那个会话；还没有过为 nil。
    var sessionID: String?
    /// 用户停掉了：消息排着，不交。
    var isStopped: Bool
    /// 换走的工具各自的会话：换回来接着用。
    var parked: [String: Parked]?
    /// 换了工具、还没说过话：下一句带上之前的聊天。
    var carry: Carry?
    /// 到了定好的时间自己开始。nil = 从旧控制台迁来、旧版建的，用户还没决定过：不自己开始，聊天顶上问一次。只有 Claude Code 有。
    var runsAlone: Bool?
    /// 审批方式是谁定的；nil = 迁移时一律写成「每次询问」的，可能和原来在终端里的不一样。
    var approvalSource: ApprovalSource?
    /// 现在这个工具是什么时候接手的；一直没换过为 nil。
    var joinedAt: Date?

    enum ApprovalSource: String, Codable, Hashable, Sendable {
        /// 刚从旧控制台迁来：接上 `agentd` 之后照原来在终端里的来。
        case console
        /// 用户定的，或者已经照原来的来了。
        case settled
    }

    struct Parked: Codable, Equatable, Hashable, Sendable {
        var sessionID: String
        var leftAt: Date
    }

    struct Carry: Codable, Equatable, Hashable, Sendable {
        /// 之前是谁在聊（称呼）。
        var from: String
        /// 只带这之后的（换回来的，之前的它自己记得）；nil = 从最近的往前带。
        var since: Date?
    }

    init(id: UUID = UUID(), name: String, directory: String, startPrompt: String = "", tool: AgentHistoryTool = .claude,
         model: String? = nil, approvalMode: AgentdApprovalMode = .ask, sessionID: String? = nil, isStopped: Bool = false) {
        self.id = id
        self.name = name
        self.directory = directory
        self.startPrompt = startPrompt
        self.tool = tool
        self.model = model
        approval = approvalMode.rawValue
        self.sessionID = sessionID
        self.isStopped = isStopped
        runsAlone = true
        approvalSource = .settled
    }

    /// 这种工具有没有自动运行。
    var canRunAlone: Bool { tool == .claude }

    var approvalMode: AgentdApprovalMode {
        get { AgentdApprovalMode(rawValue: approval) ?? .ask }
        set { approval = newValue.rawValue }
    }

    /// 新建时给的缺省名：目录的最后一段。
    static func defaultName(for directory: String) -> String {
        let last = (directory as NSString).lastPathComponent
        return last.isEmpty ? directory : last
    }

    /// 换了工具或目录：原来的会话接不上（记录是按工具、按目录存的），要开新的。
    func continuesSession(of other: BotProfile) -> Bool { tool == other.tool && directory == other.directory }

    /// 从 `old` 换成现在的工具：各工具的会话不能互相续接，原来的留着，换回来的接着用，之前的聊天随下一句带过去。
    /// 换了目录的不带：说的是别处的事。
    mutating func takeOver(from old: BotProfile, at date: Date) {
        guard directory == old.directory else {
            (sessionID, parked, carry, joinedAt) = (nil, nil, nil, nil)
            return
        }
        var parked = old.parked ?? [:]
        if let sessionID = old.sessionID { parked[old.tool.rawValue] = Parked(sessionID: sessionID, leftAt: date) }
        let back = parked.removeValue(forKey: tool.rawValue)
        sessionID = back?.sessionID
        carry = Carry(from: old.tool.agentName, since: back?.leftAt)
        joinedAt = date
        self.parked = parked.isEmpty ? nil : parked
    }

    enum Problem: Error, Equatable {
        case directory
        case model
    }

    /// 存之前整理：去掉首尾空白，名字空着用目录名。
    var normalized: BotProfile {
        var copy = self
        copy.directory = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.startPrompt = startPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.model = model.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        copy.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.name.isEmpty { copy.name = Self.defaultName(for: copy.directory) }
        return copy
    }

    /// 存不了的原因；目录空着不算错，只是还不能存。
    var problem: Problem? {
        if !directory.isEmpty, !directory.hasPrefix("/") || directory.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return .directory
        }
        // `claude-opus-5-5`、`opus[1m]`、`gpt-6.3-astra` 这类。
        if let model, model.range(of: #"^[A-Za-z0-9][A-Za-z0-9._\[\]/:-]{0,99}$"#, options: .regularExpression) == nil { return .model }
        return nil
    }
}

/// bot 列表。存在本机偏好里（`DefaultsKey.botProfiles`，JSON）。
@MainActor
@Observable
final class BotStore {
    static let shared = BotStore()

    private(set) var profiles: [BotProfile]
    @ObservationIgnored let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        profiles = defaults.data(forKey: DefaultsKey.botProfiles)
            .flatMap { try? JSONDecoder().decode([BotProfile].self, from: $0) } ?? []
    }

    func profile(_ id: UUID) -> BotProfile? { profiles.first { $0.id == id } }

    func upsert(_ profile: BotProfile) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            guard profiles[index] != profile else { return }
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        save()
    }

    func update(_ id: UUID, _ change: (inout BotProfile) -> Void) {
        guard var profile = profile(id) else { return }
        change(&profile)
        upsert(profile)
    }

    func remove(_ id: UUID) {
        profiles.removeAll { $0.id == id }
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        defaults.set(data, forKey: DefaultsKey.botProfiles)
    }
}
