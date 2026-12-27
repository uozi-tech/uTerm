import Foundation

/// 「在这个目录里，照这样选，会用哪个模型」。
nonisolated struct AgentModelQuery: Hashable, Sendable {
    var tool: AgentHistoryTool
    var directory: String
    var model: String?
    var effort: String?
    /// 接着哪个会话聊、又没说跟着设置走：编码工具沿用那个会话自己的模型。
    var sessionID: String?
    /// 问这种审批方式实际会变成哪种。
    var approval: AgentdApprovalMode?

    var parameters: [String: Any] {
        var parameters = ["provider": tool.rawValue, "directory": directory]
        parameters["model"] = model
        parameters["reasoningEffort"] = effort
        parameters["nativeSessionId"] = sessionID
        parameters["approvalMode"] = approval?.rawValue
        return parameters
    }
}

nonisolated enum AgentModelAnswer: Equatable, Sendable {
    case loading
    case found(AgentdModelInUse)
    case unavailable

    var model: AgentdModelInUse? { if case .found(let model) = self { model } else { nil } }
}

/// 模型菜单说的是哪里的会话：在哪个目录、上一轮实际用了什么。
nonisolated struct AgentModelPlace: Equatable, Sendable {
    var tool: AgentHistoryTool
    var directory: String
    /// 没选模型时沿用哪个会话自己的；跟着设置走的为 nil。
    var keptSession: String?
    var inUse: AgentdModelInUse?

    func query(_ options: AgentdTurnOptions) -> AgentModelQuery {
        AgentModelQuery(tool: tool, directory: directory, model: options.model, effort: options.effort, sessionID: options.model == nil ? keptSession : nil)
    }

    /// 会被编码工具的设置、组织关掉的那两种才问，别的说到做到。
    func approvalQuery(_ options: AgentdTurnOptions) -> AgentModelQuery? {
        guard tool == .claude, !options.isPlanning, options.approvalMode == .fullAccess || options.approvalMode == .ai else { return nil }
        return AgentModelQuery(tool: tool, directory: directory, approval: options.approvalMode)
    }

    /// 选了 `options.approvalMode`，实际是另一种；一样、还不知道为 nil。跑起来之后以它报的为准。
    func effectiveApproval(_ options: AgentdTurnOptions, answers: [AgentModelQuery: AgentModelAnswer]) -> AgentdApprovalMode? {
        guard let query = approvalQuery(options) else { return nil }
        let reported = inUse.flatMap { $0.askedApproval == options.approvalMode.rawValue ? $0.approval : nil } ?? answers[query]?.model?.approval
        return reported.flatMap(AgentdApprovalMode.init(rawValue:)).flatMap { $0 == options.approvalMode ? nil : $0 }
    }

    /// 什么都不选会用的。
    var following: AgentModelQuery { query(AgentdTurnOptions()) }
}

extension AgentdSession {
    var modelPlace: AgentModelPlace {
        // 旧的 `agentd` 不报模型，用量里有。
        let reported = modelInUse ?? contextUsage?.usage.model.map { AgentdModelInUse(model: $0) }
        return AgentModelPlace(tool: tool, directory: directory, keptSession: followsSettings ? nil : nativeSessionID, inUse: reported)
    }
}

/// 按钮上写什么：总是实际的模型和强度。选了的写选的，没选的写编码工具会用的，跑起来之后以它自己报的为准。
struct AgentModelShown: Equatable, Sendable {
    nonisolated enum State: Equatable, Sendable { case known, loading, unavailable }

    var state = State.known
    var id: String?
    var name = ""
    /// 编码工具的叫法（`high`）；这个模型不分强度、它没说为 nil。
    var effort: String?
    /// 实际用的和要的不一样：要的是什么。
    var asked: String?

    init(_ options: AgentdTurnOptions, at place: AgentModelPlace, models: [AgentdModel], answers: [AgentModelQuery: AgentModelAnswer]) {
        let answer = answers[place.query(options)]
        func use(_ model: AgentdModelInUse) {
            id = model.model
            // 能在列表里点到的，名字和列表里一样。
            name = models.model(options.model ?? model.model).flatMap { $0.id == model.model || $0.resolvedID == model.model ? $0.name : nil } ?? models.model(model.model)?.name ?? model.name ?? model.model
            effort = model.effort
        }
        if let wanted = answer?.model {
            if let inUse = place.inUse, inUse.askedModel == wanted.model, inUse.askedEffort == wanted.effort {
                use(inUse)
                if inUse.model != wanted.model || inUse.effort != wanted.effort {
                    asked = [models.model(wanted.model)?.name ?? wanted.name ?? wanted.model, wanted.effort.map(AgentSessionText.effort)].compactMap { $0 }.joined(separator: " · ")
                }
            } else {
                use(wanted)
            }
            // Claude 的 Ultrathink 写在话里，设置里看不出来。
            if let chosen = options.effort, chosen == "ultrathink" { effort = chosen }
        } else if let chosen = options.model {
            // 用户选的不用问也知道；没选的强度不猜。
            id = chosen
            name = models.model(chosen)?.name ?? chosen
            effort = options.effort
        } else if let inUse = place.inUse {
            use(inUse)
            effort = options.effort ?? effort
        } else {
            // 新建 bot 还没选目录：没什么可问的。
            state = answer == .unavailable || place.directory.isEmpty ? .unavailable : .loading
        }
    }

    /// 「Opus · 高」。
    var text: String {
        switch state {
        case .known: [name, effortText].compactMap { $0 }.joined(separator: " · ")
        case .loading: AgentSessionText.readingModel
        case .unavailable: AgentSessionText.noModel
        }
    }

    var effortText: String? { effort.map(AgentSessionText.effort) }
}
