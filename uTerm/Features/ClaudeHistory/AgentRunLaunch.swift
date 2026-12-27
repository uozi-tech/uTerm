import Foundation

/// 一个后台命令、工作流在会话记录里留下的：跑的是什么，输出写在哪个文件。`agentd` 只报名称和状态，这两样从 Claude Code 自己的记录里找。
nonisolated struct AgentRunLaunch: Equatable, Sendable {
    var command: String?
    var outputPath: String?
    /// 输出文件是一份 JSON（工作流结束时写的），不是一行行的输出。
    var isWorkflow = false

    /// 往前最多找这么多：派出它的那次调用一般就在末尾不远。
    static let searchLimit: UInt64 = 64 * 1024 * 1024
    static let chunk = 1024 * 1024

    /// 从记录末尾往前找，找到派出它的那次调用就停。`runID` 是后台任务的编号；调用的编号从「已在后台运行」的那条结果里得到。
    static func find(runID: String, in path: String, provider: any SFTPProviding) async throws -> AgentRunLaunch? {
        guard !runID.isEmpty else { return nil }
        let size = UInt64(max(0, try await provider.stat(path).size))
        let floor = size > searchLimit ? size - searchLimit : 0
        var scanner = ClaudeReverseLineScanner(fileSize: size), record: AgentRunLaunch?, call: String?, ended: String?
        while scanner.cursor > floor, let range = scanner.nextRange(chunkSize: chunk) {
            try Task.checkCancellation()
            let data = try await provider.readRange(path, offset: range.offset, length: range.length)
            guard data.count == range.length else { break }
            var lines = scanner.feed(data)
            if scanner.cursor == 0, let first = scanner.finish() { lines.append(first) }
            for line in lines where !line.isTruncated {
                if let id = call {
                    if let command = command(in: line.bytes, call: id) { record?.command = command; return record }
                } else if let found = launch(in: line.bytes, runID: runID) {
                    (record, call) = found
                    if record?.outputPath == nil { record?.outputPath = ended }
                } else if ended == nil { ended = notice(in: line.bytes, runID: runID) }
            }
        }
        return record
    }

    /// 「已在后台运行」的那条结果。
    private static func launch(in line: Data, runID: String) -> (AgentRunLaunch, call: String)? {
        guard line.range(of: Data(runID.utf8)) != nil, line.range(of: Data(#""tool_result""#.utf8)) != nil,
              let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let result = json["toolUseResult"] as? [String: Any],
              result["backgroundTaskId"] as? String == runID || result["taskId"] as? String == runID,
              let block = blocks(json).first(where: { $0["type"] as? String == "tool_result" }), let call = block["tool_use_id"] as? String else { return nil }
        let text = block["content"] as? String ?? (block["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
        let path = result["backgroundOutputPath"] as? String ?? text.firstMatch(of: #/written to: (/.+?\.output)\b/#).map { String($0.1) }
        let isWorkflow = result["taskType"] as? String == "local_workflow"
        return (AgentRunLaunch(outputPath: path.flatMap { isOutput($0, of: runID) ? $0 : nil }, isWorkflow: isWorkflow), call)
    }

    /// 做完时的通知里也写着输出文件。工作流派出时不说，只有这里有。
    private static func notice(in line: Data, runID: String) -> String? {
        guard line.range(of: Data("<output-file>".utf8)) != nil, line.range(of: Data(runID.utf8)) != nil,
              let end = line.range(of: Data("/tasks/\(runID).output".utf8)), let start = line[..<end.lowerBound].range(of: Data("<output-file>".utf8), options: .backwards) else { return nil }
        let path = String(decoding: line[start.upperBound..<end.upperBound], as: UTF8.self)
        return isOutput(path, of: runID) ? path : nil
    }

    /// 只读 Claude Code 给这个任务写的那个文件，记录里写着别的路径时不跟过去。
    static func isOutput(_ path: String, of runID: String) -> Bool {
        path.hasPrefix("/") && path.hasSuffix("/tasks/\(runID).output") && !path.contains("/../")
    }

    private static func command(in line: Data, call: String) -> String? {
        guard line.range(of: Data(call.utf8)) != nil, let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let input = blocks(json).first(where: { $0["type"] as? String == "tool_use" && $0["id"] as? String == call })?["input"] as? [String: Any] else { return nil }
        return ["command", "script", "name", "scriptPath"].lazy.compactMap { input[$0] as? String }.first { !$0.isEmpty } ?? ""
    }

    private static func blocks(_ json: [String: Any]) -> [[String: Any]] { (json["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? [] }
}

/// 输出的末尾一段，整理成能看的样子。
nonisolated enum AgentRunOutputText {
    static let bytes = 32 * 1024
    static let lines = 200

    /// `isWhole`：从文件开头读起的；不是的话第一行多半是半截，不要。回来的 `isClipped`：前面还有没显示的。
    static func tail(_ data: Data, isWhole: Bool) -> (text: String, isClipped: Bool) {
        var text = ClaudeUserText.stripTerminalEscapes(String(decoding: data, as: UTF8.self)).replacingOccurrences(of: "\r\n", with: "\n")
        if !isWhole, let end = text.firstIndex(of: "\n") { text = String(text[text.index(after: end)...]) }
        // 进度条用回车覆盖同一行：只留最后一次写的。
        var rows = text.split(separator: "\n", omittingEmptySubsequences: false).map { line in line.split(separator: "\r").last ?? ""  }
        while rows.last?.allSatisfy(\.isWhitespace) == true { rows.removeLast() }
        return (AgentSecretMask.mask(rows.suffix(lines).joined(separator: "\n")), !isWhole || rows.count > lines)
    }

    /// 工作流结束时写的那份 JSON：给用户看它的日志和结果。
    static func workflow(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func text(_ value: Any) -> String {
            if let value = value as? String { return value }
            guard !(value is NSNull), let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        let parts = (json["logs"] as? [Any] ?? []).map(text) + [json["result"].map(text) ?? "", json["error"].map(text) ?? ""]
        return AgentSecretMask.mask(parts.filter { !$0.isEmpty }.joined(separator: "\n"))
    }
}

/// 命令和输出里像密钥、令牌、密码的，显示时遮住。宁可多遮；原文件不动。
nonisolated enum AgentSecretMask {
    static let mask = "••••••"

    static func mask(_ text: String) -> String {
        var text = text
        for (pattern, template) in rules { text = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template) }
        return text
    }

    private static let rules: [(NSRegularExpression, String)] = [
        (#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|$)"#, mask),
        (#"\b(sk-|sk_live_|sk_test_|rk_live_|gh[pousr]_|github_pat_|glpat-|xox[abprs]-|AKIA|ASIA|AIza)[A-Za-z0-9_\-]{12,}"#, "$1" + mask),
        (#"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}(\.[A-Za-z0-9_\-]*)?"#, mask),
        (#"(?i)\b(bearer|basic)(\s+)[A-Za-z0-9+/_.=~\-]{8,}"#, "$1$2" + mask),
        (#"(://[^/\s:@]+:)[^/\s@]+@"#, "$1" + mask + "@"),
        // `API_KEY=…`、`"token": "…"`、`--password …`。值是变量（`$TOKEN`）的留着。
        (#"(?i)((?:[A-Z0-9_\-]*(?:password|passwd|secret|token|api[_\-]?key|access[_\-]?key|private[_\-]?key|credentials?))["']?\s*[=:]\s*)("[^"$]+"|'[^'$]+'|[^\s"'$&;,|]+)"#, "$1" + mask),
        (#"(?i)(--(?:password|passwd|secret|token|api-key|access-key)\s+)("[^"$]+"|'[^'$]+'|[^\s"'$\-][^\s"']*)"#, "$1" + mask),
    ].compactMap { pattern, template in (try? NSRegularExpression(pattern: pattern)).map { ($0, template) } }
}
