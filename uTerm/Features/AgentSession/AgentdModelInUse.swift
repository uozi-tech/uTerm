import Foundation

/// 编码工具说它用的（或者会用的）模型和强度。没报的一项为 nil。
nonisolated struct AgentdModelInUse: Codable, Equatable, Sendable {
    var model: String
    var name: String?
    var effort: String?
    /// 这一轮开始时要的：和实际的不一样，就是编码工具自己换了。
    var askedModel: String?
    var askedEffort: String?
    /// 实际按哪种审批方式跑、要的是哪种（`AgentdApprovalMode` 的原始值）。只有 Claude Code 说；设置、组织关掉了「完全访问」时两者不一样。
    var approval: String?
    var askedApproval: String?

    init(model: String, name: String? = nil, effort: String? = nil, askedModel: String? = nil, askedEffort: String? = nil) {
        (self.model, self.name, self.effort, self.askedModel, self.askedEffort) = (model, name, effort, askedModel, askedEffort)
    }

    init?(json: [String: Any]) {
        func text(_ key: String) -> String? { (json[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        guard let model = text("model") else { return nil }
        self.init(model: model, name: text("name"), effort: text("reasoningEffort"), askedModel: text("askedModel"), askedEffort: text("askedReasoningEffort"))
        (approval, askedApproval) = (text("approvalMode"), text("askedApprovalMode"))
    }
}
