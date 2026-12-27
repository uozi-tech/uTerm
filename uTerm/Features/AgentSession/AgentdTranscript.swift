import Foundation

/// `agentd` 一轮的快照换成的记录条目（`AgentTranscriptItem`），和历史会话的记录用同一套画法。
nonisolated struct AgentdTranscript: Equatable, Sendable {
    var items: [AgentTranscriptItem] = []
    /// 工具调用的编号 → 它动的命令或路径（审批只给编号时从这里找，`AgentdApproval.toolItemID`）。
    var toolTargets: [String: String] = [:]
    /// 每一段写完时已经有几个条目：不是每一段都画出来，插进来的话靠它找位置。
    var ends: [String: Int] = [:]
    /// 主对话里每一次工具调用的编号。
    var callIDs: Set<String> = []
    /// 有一份写好的计划（Codex 的计划模式）。
    var hasPlan = false
    /// 上下文用了多少、窗口多大；还不知道窗口为 nil。
    var context: AgentTurnUsage?
    /// 改了哪些文件，子代理改的也算。
    var changedFiles: Set<String> = []

    init(items: [AgentTranscriptItem] = [], toolTargets: [String: String] = [:]) {
        self.items = items
        self.toolTargets = toolTargets
    }

    init(json: [String: Any]) {
        context = AgentTurnUsage(contextWindow: (json["tokenUsage"] as? [String: Any])?["contextWindow"] as? [String: Any])
        let parts = json["parts"] as? [[String: Any]] ?? []
        for part in parts {
            guard let call = part["toolCall"] as? [String: Any], call["status"] as? String == "completed" else { continue }
            changedFiles.formUnion((call["fileChanges"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String })
        }
        // 子代理自己的调用不摊在主对话里：收在派出它的那次调用下面（`AgentRun.steps`）。
        var children: [String: [AgentTranscriptItem]] = [:]
        for part in parts {
            guard let call = part["toolCall"] as? [String: Any], let parent = call["parentId"] as? String, !parent.isEmpty,
                  let id = part["id"] as? String, let kind = Self.item(for: call, id: id, target: Self.target(of: call), run: nil) else { continue }
            children[parent, default: []].append(Self.timed(AgentTranscriptItem(id: id, kind: kind), by: call))
        }
        for part in parts {
            guard let id = part["id"] as? String, let type = part["type"] as? String else { continue }
            defer { ends[id] = items.count }
            let text = part["text"] as? String ?? ""
            let call = part["toolCall"] as? [String: Any]
            switch type {
            case "text":
                guard !text.isEmpty else { continue }
                items.append(AgentTranscriptItem(id: id, kind: .assistantText(
                    AgentClippedText(text, limit: AgentTranscriptLimits.textCharacters).text)))
            case "reasoning":
                let thinking = text.isEmpty ? call?["output"] as? String ?? "" : text
                guard !thinking.isEmpty else { continue }
                items.append(Self.timed(AgentTranscriptItem(id: id, kind: .thinking(
                    AgentClippedText(thinking, limit: AgentTranscriptLimits.thinkingCharacters))), by: call ?? [:]))
            default:
                guard let call else { continue }
                // Codex 的计划：是写给用户看的正文，不折成一次工具调用。
                if call["name"] as? String == "Plan", let plan = call["output"] as? String, !plan.isEmpty {
                    hasPlan = true
                    items.append(AgentTranscriptItem(id: id, kind: .assistantText(
                        AgentClippedText(plan, limit: AgentTranscriptLimits.textCharacters).text)))
                    continue
                }
                if call["itemType"] as? String == "notice", call["name"] as? String == "Context compaction" {
                    items.append(AgentTranscriptItem(id: id, kind: .compactSummary(AgentClippedText("", limit: 0))))
                    continue
                }
                if call["itemType"] as? String == "reasoning" {
                    guard let thinking = call["output"] as? String, !thinking.isEmpty else { continue }
                    items.append(Self.timed(AgentTranscriptItem(id: id, kind: .thinking(
                        AgentClippedText(thinking, limit: AgentTranscriptLimits.thinkingCharacters))), by: call))
                    continue
                }
                if let parent = call["parentId"] as? String, !parent.isEmpty { continue }
                let target = Self.target(of: call)
                if let callID = call["id"] as? String, !target.isEmpty { toolTargets[callID] = target }
                let run = AgentRun(call: call, steps: (call["id"] as? String).flatMap { children[$0] } ?? [])
                if run == nil, call["itemType"] as? String == "subagent", call["input"] as? [String: Any] == nil,
                   (call["subagent"] as? [String: Any])?["background"] as? Bool == true {
                    continue // 更早的一轮派出的子代理报进度：它在派出它的那次调用上。
                }
                if let callID = call["id"] as? String { callIDs.insert(callID) }
                if let kind = Self.item(for: call, id: id, target: target, run: run) {
                    items.append(Self.timed(AgentTranscriptItem(id: id, kind: kind), by: call))
                }
            }
        }
    }

    private static func timed(_ item: AgentTranscriptItem, by call: [String: Any]) -> AgentTranscriptItem {
        var item = item
        item.timestamp = (call["startedAt"] as? String).flatMap(AgentdAuto.date)
        item.endedAt = (call["completedAt"] as? String).flatMap(AgentdAuto.date)
        return item
    }

    private static func item(for call: [String: Any], id: String, target: String, run: AgentRun?) -> AgentTranscriptItem.Kind? {
        let status = call["status"] as? String ?? ""
        let output = call["output"] as? String ?? ""
        let exitCode = call["exitCode"] as? Int
        let failed = status == "failed" || call["outputIndicatesFailure"] as? Bool == true || (exitCode ?? 0) != 0
        // 工具自己的提示（缺省配置的警告之类）：出错的才说。
        if ["system", "internal"].contains(call["visibility"] as? String) {
            guard failed, !output.isEmpty else { return nil }
            return .status(.init(text: ClaudeSessionScan.singleLine(output), symbol: "exclamationmark.triangle", isError: true))
        }

        let input = call["input"] as? [String: Any]
        var result: AgentToolResult?
        if ["completed", "failed", "denied", "interrupted"].contains(status) {
            let diff = (call["fileChanges"] as? [[String: Any]] ?? []).compactMap { $0["diff"] as? String }
                .filter { !$0.isEmpty }.joined(separator: "\n")
            let content = diff.isEmpty || failed ? output : diff
            if !content.isEmpty || failed {
                result = AgentToolResult(toolUseID: id, content: AgentClippedText(content, limit: AgentTranscriptLimits.toolResultCharacters),
                                         isError: failed, imageCount: 0)
            }
        }
        let name = name(of: call)
        let toolUseID = call["id"] as? String ?? id
        // 待办清单、计划：内核归好的几步，不是参数。
        if let steps = AgentPlanSteps.steps((call["plan"] as? [String: Any])?["steps"], titleKeys: ["title"]) {
            return .toolCall(AgentToolCall(toolUseID: toolUseID, name: "update_plan", summary: AgentPlanSteps.headline(steps), result: result,
                                           input: AgentPlanSteps.checklist(steps)))
        }
        if let input, let message = ClaudeToolSummary.message(name: name, input: input) {
            var tool = AgentToolCall(toolUseID: toolUseID, name: name, summary: message, result: result)
            tool.input = AgentToolCall.fullInput(input["message"] as? String, summary: message)
            tool.isRunning = status == "running"
            return .toolCall(tool)
        }
        let summary = ClaudeSessionScan.singleLine(target, limit: AgentTranscriptLimits.summaryCharacters)
        var tool = AgentToolCall(toolUseID: toolUseID, name: name, summary: summary, result: result)
        tool.run = run
        tool.isRunning = status == "running"
        tool.caption = AgentToolCall.caption(input?["description"])
        tool.input = AgentToolCall.fullInput(target, summary: summary)
        tool.isSkipped = status == "denied" || status == "interrupted"
        if failed, let exitCode, exitCode != 0 { tool.errorLabel = String(localized: "退出码 \(String(exitCode))") }
        return .toolCall(tool)
    }

    /// 各家的工具名 `AgentToolPresentation` 大多认得；认不出的按归好的类给一个它认得的。
    private static func name(of call: [String: Any]) -> String {
        let name = call["name"] as? String ?? ""
        // MCP 工具按归好的服务和名称显示；放在按类认的前面：叫 `search` 的不是在代码里搜。
        if let tool = mcpName(of: call, name: name) { return tool }
        guard case .other = AgentToolPresentation.kind(of: name) else { return name }
        switch call["category"] as? String {
        case "terminal": return "bash"
        case "read", "image": return "read"
        case "edit": return "edit"
        case "create": return "write"
        case "delete": return "delete"
        case "search": return "grep"
        case "list": return "ls"
        case "web": return "websearch"
        case "agent": return "task"
        case "plan": return "update_plan"
        default: return name
        }
    }

    /// 写成 `mcp__服务__工具`，和 Claude Code 记录里的一样；不是 MCP 工具为 nil。
    private static func mcpName(of call: [String: Any], name: String) -> String? {
        guard let shown = call["presentation"] as? [String: Any], let source = shown["source"] as? [String: Any],
              source["kind"] as? String == "mcp", let server = source["name"] as? String, !server.isEmpty else { return nil }
        let title = shown["title"] as? String ?? ""
        if title.isEmpty, name.hasPrefix("mcp__") { return name }
        let own = name.lowercased().hasPrefix("mcp.") ? shown["subtitle"] as? String ?? "" : name
        return ["mcp", server, title.isEmpty ? own : title].filter { !$0.isEmpty }.joined(separator: "__")
    }

    /// 这次调用对着什么：命令、路径、搜索词；都没有就是整个参数表（折起来那一行不显示 JSON，展开里有）。
    private static func target(of call: [String: Any]) -> String {
        if let command = call["command"] as? String, !command.isEmpty { return command }
        let paths = (call["fileChanges"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        if !paths.isEmpty { return paths.joined(separator: ", ") }
        let input = call["input"] as? [String: Any] ?? [:]
        for key in ["file_path", "path", "pattern", "query", "url", "prompt", "skill", "subject", "cron", "description", "caption"] {
            if let value = input[key] as? String, !value.isEmpty { return value }
        }
        guard !input.isEmpty, let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

nonisolated extension AgentTurnUsage {
    /// `transcript.tokenUsage.contextWindow`。
    init?(contextWindow json: [String: Any]?) {
        guard let used = json?["usedTokens"] as? Int, let limit = json?["maxTokens"] as? Int, used > 0, limit > 0 else { return nil }
        self.init(model: json?["model"] as? String, contextTokens: used, outputTokens: 0, contextWindow: limit)
    }
}

nonisolated extension AgentRun {
    /// 这次调用派出的子代理；不是派子代理的（包括 Codex 的等待、关闭）为 nil。
    init?(call: [String: Any], steps: [AgentTranscriptItem]) {
        guard call["itemType"] as? String == "subagent" || call["category"] as? String == "agent" else { return nil }
        let subagent = call["subagent"] as? [String: Any] ?? [:], input = call["input"] as? [String: Any] ?? [:]
        func text(_ key: String) -> String { subagent[key] as? String ?? "" }
        let action = text("action")
        guard !input.isEmpty || !text("prompt").isEmpty, ["", "spawn", "spawnAgent", "spawn_agent"].contains(action),
              let callID = call["id"] as? String else { return nil }
        let output = call["output"] as? String ?? ""
        var status: Status = switch call["status"] as? String {
        case "completed": .completed
        case "failed": .failed
        case "interrupted", "denied", "cancelled": .interrupted
        default: .running
        }
        var step = text("summary"), id = text("taskId")
        // Codex：这次调用做完只是派出去了，它自己怎样在 `agentsStates` 里。
        if let states = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: [String: Any]], let state = states[text("threadId")] ?? states.values.first {
            step = state["message"] as? String ?? step
            status = switch state["status"] as? String {
            case "completed", "shutdown": .completed
            case "errored", "notFound": .failed
            case "interrupted": .interrupted
            default: .running
            }
        }
        if id.isEmpty { id = text("threadId").isEmpty ? callID : text("threadId") }
        let name = [text("description"), input["description"] as? String ?? "", text("agentName")].first { !$0.isEmpty } ?? ""
        self.init(id: id, toolCallID: callID, name: ClaudeSessionScan.singleLine(name.isEmpty ? text("prompt") : name, limit: AgentTranscriptLimits.summaryCharacters),
                  prompt: [text("prompt"), input["prompt"] as? String ?? ""].first { !$0.isEmpty } ?? "", status: status,
                  step: status == .completed ? "" : ClaudeSessionScan.singleLine(status == .failed && step.isEmpty ? output : step, limit: AgentTranscriptLimits.summaryCharacters),
                  startedAt: (call["startedAt"] as? String).flatMap(AgentdAuto.date), completedAt: (call["completedAt"] as? String).flatMap(AgentdAuto.date),
                  steps: steps, failedSteps: steps.count(where: \.hasFailed))
    }

    /// `background.updated` 里的一个（`protocol.BackgroundTask`）。
    init?(background json: [String: Any]) {
        guard let id = json["id"] as? String, let state = json["status"] as? String else { return nil }
        func text(_ key: String) -> String { json[key] as? String ?? "" }
        func date(_ json: [String: Any], _ key: String) -> Date? { (json[key] as? String).flatMap(AgentdAuto.date) }
        let status: Status = switch state {
        case "completed": .completed
        case "failed": .failed
        case "interrupted": .interrupted
        default: .running
        }
        let steps = (json["steps"] as? [[String: Any]] ?? []).compactMap { step -> AgentTranscriptItem? in
            guard let id = step["id"] as? String, let name = step["name"] as? String else { return nil }
            let state = step["status"] as? String, target = step["target"] as? String ?? ""
            let summary = ClaudeSessionScan.singleLine(target, limit: AgentTranscriptLimits.summaryCharacters)
            var call = AgentToolCall(toolUseID: id, name: name, summary: summary, caption: AgentToolCall.caption(step["description"]),
                                     input: AgentToolCall.fullInput(target, summary: summary))
            call.isRunning = state == "running"
            call.isSkipped = state == "interrupted"
            if !call.isRunning {
                call.result = AgentToolResult(toolUseID: id, content: AgentClippedText(step["error"] as? String ?? "", limit: AgentTranscriptLimits.toolResultCharacters),
                                              isError: state == "failed", imageCount: 0)
            }
            return AgentTranscriptItem(id: id, kind: .toolCall(call), timestamp: date(step, "startedAt"), endedAt: date(step, "completedAt"))
        }
        self.init(id: id, toolCallID: text("toolCallId"), kind: text("kind") == "subagent" ? .subagent : text("kind") == "command" ? .command : .workflow,
                  name: [text("description"), text("agentName"), id].first { !$0.isEmpty } ?? id, prompt: text("prompt"), status: status,
                  step: status == .running ? text("step") : status == .failed ? text("summary") : json["stopped"] as? Bool == true ? AgentdReport.stoppedText : "",
                  startedAt: date(json, "startedAt"), completedAt: date(json, "completedAt"), steps: steps, failedSteps: json["failedSteps"] as? Int ?? 0, summary: text("summary"),
                  parentID: text("parentId").isEmpty ? nil : text("parentId"))
    }
}
