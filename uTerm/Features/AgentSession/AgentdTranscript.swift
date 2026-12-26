import Foundation

/// `agentd` 一轮的快照换成的记录条目（`AgentTranscriptItem`），和历史会话的记录用同一套画法。
nonisolated struct AgentdTranscript: Equatable, Sendable {
    var items: [AgentTranscriptItem] = []
    /// 工具调用的编号 → 它动的命令或路径（审批只给编号时从这里找，`AgentdApproval.toolItemID`）。
    var toolTargets: [String: String] = [:]
    /// 每一段写完时已经有几个条目：不是每一段都画出来，插进来的话靠它找位置。
    var ends: [String: Int] = [:]
    /// 有一份写好的计划（Codex 的计划模式）。
    var hasPlan = false

    init(items: [AgentTranscriptItem] = [], toolTargets: [String: String] = [:]) {
        self.items = items
        self.toolTargets = toolTargets
    }

    init(json: [String: Any]) {
        for part in json["parts"] as? [[String: Any]] ?? [] {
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
                items.append(AgentTranscriptItem(id: id, kind: .thinking(
                    AgentClippedText(thinking, limit: AgentTranscriptLimits.thinkingCharacters))))
            default:
                guard let call else { continue }
                // Codex 的计划：是写给用户看的正文，不折成一次工具调用。
                if call["name"] as? String == "Plan", let plan = call["output"] as? String, !plan.isEmpty {
                    hasPlan = true
                    items.append(AgentTranscriptItem(id: id, kind: .assistantText(
                        AgentClippedText(plan, limit: AgentTranscriptLimits.textCharacters).text)))
                    continue
                }
                let target = Self.target(of: call)
                if let callID = call["id"] as? String, !target.isEmpty { toolTargets[callID] = target }
                if let kind = Self.item(for: call, id: id, target: target) {
                    items.append(AgentTranscriptItem(id: id, kind: kind))
                }
            }
        }
    }

    private static func item(for call: [String: Any], id: String, target: String) -> AgentTranscriptItem.Kind? {
        // 子代理自己的调用不摊在主对话里（同历史记录）。
        if let parent = call["parentId"] as? String, !parent.isEmpty { return nil }
        let status = call["status"] as? String ?? ""
        let output = call["output"] as? String ?? ""
        let exitCode = call["exitCode"] as? Int
        let failed = status == "failed" || call["outputIndicatesFailure"] as? Bool == true || (exitCode ?? 0) != 0
        // 工具自己的提示（缺省配置的警告之类）：出错的才说。
        if call["visibility"] as? String == "system" {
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
        let summary = ClaudeSessionScan.singleLine(target, limit: AgentTranscriptLimits.summaryCharacters)
        var tool = AgentToolCall(toolUseID: id, name: name(of: call), summary: summary, result: result)
        tool.caption = AgentToolCall.caption(input?["description"])
        tool.input = AgentToolCall.fullInput(target, summary: summary)
        tool.isSkipped = status == "denied" || status == "interrupted"
        if failed, let exitCode, exitCode != 0 { tool.errorLabel = String(localized: "退出码 \(String(exitCode))") }
        return .toolCall(tool)
    }

    /// 各家的工具名 `AgentToolPresentation` 大多认得；认不出的按归好的类给一个它认得的。
    private static func name(of call: [String: Any]) -> String {
        let name = call["name"] as? String ?? ""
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

    /// 这次调用对着什么：命令、路径、搜索词；都没有就是整个参数表（折起来那一行不显示 JSON，展开里有）。
    private static func target(of call: [String: Any]) -> String {
        if let command = call["command"] as? String, !command.isEmpty { return command }
        let paths = (call["fileChanges"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        if !paths.isEmpty { return paths.joined(separator: ", ") }
        let input = call["input"] as? [String: Any] ?? [:]
        for key in ["file_path", "path", "pattern", "query", "url", "prompt"] {
            if let value = input[key] as? String, !value.isEmpty { return value }
        }
        guard !input.isEmpty, let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
