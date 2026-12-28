import SwiftUI
@testable import uTerm

extension CodeTabModel {
    /// 开一个还没说话的会话并选中它。界面上会话只由 bot 和它派出的任务来，测试里直接造。
    @discardableResult
    func startChat(tool: AgentHistoryTool, in directory: String) -> AgentdSession? {
        guard canChat(with: tool), let chatHost else { return nil }
        let chat = chatHost.host.makeSession(tool: tool, directory: directory)
        chatHost.applyStartingApproval(to: chat)
        selectChat(chat.id)
        return chat
    }
}

/// 选中的那份记录，换一份就是新的视图。
struct SelectedTranscript: View {
    let history: AgentHistoryModel

    var body: some View {
        if let transcript = history.transcript { AgentTranscriptMetalMessages(transcript: transcript).id(ObjectIdentifier(transcript)) }
    }
}
