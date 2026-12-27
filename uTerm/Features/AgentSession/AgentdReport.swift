import Foundation

/// 派出的任务做完了，`agentd` 把结果当成一句用户的话发给主会话（或者附在用户下一句话前面）。界面上不当成用户说的：
/// 只写一句「结果已送回」，任务自己的卡片上看得到内容。
nonisolated enum AgentdReport {
    /// `agentd` 写在最前面的那几个字，和它接上用户的话的那一行（协议的一部分，见 `docs/agent-session.md`）。
    static let prefix = "[agentd task report:"
    /// `agentd` 让它接着做没做完的事时说的那句的开头。
    static let continuePrefix = "[agentd continue:"
    static let userMarker = "\n\n[Message from the user]\n"

    /// 记录里的一句用户的话换成什么；不是任务的结果为 nil。
    static func items(for item: AgentTranscriptItem, text: String) -> [AgentTranscriptItem]? {
        if text.hasPrefix(continuePrefix) {
            return [notice(id: item.id, text: continueText, timestamp: item.timestamp)]
        }
        // 用户停下一轮时编码工具自己记的一句。
        if text == "[Request interrupted by user]" || text == "[Request interrupted by user for tool use]" {
            return [AgentTranscriptItem(id: item.id, kind: .status(.init(text: String(localized: "已停止"), symbol: "stop.circle")), timestamp: item.timestamp)]
        }
        guard text.hasPrefix(prefix) else { return nil }
        var items = [notice(id: item.id + ".report", timestamp: item.timestamp)]
        // 结果里可能正好有同样的一行：用户的话总在最后。
        if let marker = text.range(of: userMarker, options: .backwards) {
            items.append(AgentTranscriptItem(id: item.id, kind: .userText(String(text[marker.upperBound...])),
                                             timestamp: item.timestamp))
        }
        return items
    }

    static var noticeText: String { String(localized: "任务结果已送回", comment: "Code 会话：派出的任务做完了，结果交回给主会话") }

    /// 子代理是被停掉的，不是和会话一起断了。
    static var stoppedText: String { String(localized: "已停止", comment: "对话：一个子代理被停掉了") }
    static var continueText: String { String(localized: "接着做没做完的事", comment: "Code 会话：没人说话，它自己开始的一轮") }

    static func notice(id: String, text: String = noticeText, timestamp: Date? = nil) -> AgentTranscriptItem {
        AgentTranscriptItem(id: id, kind: .status(.init(
            text: text,
            symbol: "arrow.turn.down.left")), timestamp: timestamp)
    }

    /// 一次「派任务」的工具调用派出了哪个任务（从它的结果里认）；不是这种调用、还没有结果为 nil。
    static func dispatchedTask(by call: AgentToolCall) -> String? {
        guard call.name.hasSuffix("dispatch_task"), let result = call.result?.content.text,
              let match = result.firstMatch(of: /taskId\\*"\s*:\s*\\*"([0-9a-f]+)/) else { return nil }
        return String(match.1)
    }
}
