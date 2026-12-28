import SwiftUI
@testable import uTerm

/// 单独挂一份对话记录：标题行、横条和整份文档，会话列表是空的。
struct TranscriptPaneForTests: View {
    let transcript: AgentTranscriptModel

    var body: some View {
        AppKitHost {
            let history = AgentHistoryModel(source: AgentHistoryFakeSource(tool: .claude, sessions: []), preferredDirectory: nil, followsCurrentProject: false)
            return AgentTranscriptPane(transcript: transcript, history: history, showsDivider: true, onResume: { _ in })
        }
    }
}
