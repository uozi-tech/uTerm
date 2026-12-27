import SwiftUI
import UDesignKit

/// 会话、bot、记录顶栏上的按钮：从下面拉出同一个项目的会话，或者这个 bot 派出的任务（同 Mac 的右侧面板）。
struct MobileAgentOverviewButton: View {
    let tab: ClaudeHistoryTab

    @State private var isPresented = false
    @State private var model = AgentOverviewModel()

    var body: some View {
        if let scope = tab.overviewScope {
            Button { isPresented = true } label: {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 16)).foregroundStyle(M.text2)
                    .frame(width: 40, height: M.minTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MPressStyle())
            .accessibilityLabel(Text(verbatim: AgentOverviewText.title))
            .sheet(isPresented: $isPresented) {
                MobileAgentOverviewSheet(tab: tab, scope: scope, model: model) { isPresented = false }
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
    }
}

struct MobileAgentOverviewSheet: View {
    let tab: ClaudeHistoryTab
    let scope: AgentOverviewScope
    let model: AgentOverviewModel
    let onClose: () -> Void

    var body: some View {
        AgentOverviewList(source: tab, scope: scope, entries: tab.overviewEntries(in: scope), model: model, selection: tab.overviewSelection, onBack: back) { target in
            switch target {
            case .chat(let id): tab.selectChat(id)
            case .record(let path): tab.connection.history?.file(at: path).map(tab.select)
            }
            onClose()
        }
        .padding(.top, 14)
        .background(M.surface)
    }

    private var back: (() -> Void)? {
        guard case .bot(let id, _, _) = scope, tab.selectedConsoleID != id else { return nil }
        return {
            tab.selectConsole(id)
            onClose()
        }
    }
}

extension ClaudeHistoryTab: AgentOverviewSource {
    var overviewHistory: AgentHistoryModel? { connection.history }

    var overviewSelection: AgentOverviewEntry.Target? {
        if let selectedChatID { return .chat(selectedChatID) }
        guard selectedConsoleID == nil else { return nil }
        return connection.history?.selectedFile.map { .record($0.path) }
    }

    /// 此刻看着的归哪个范围；停在列表时没有。
    var overviewScope: AgentOverviewScope? {
        let bots = consoles.map { (id: $0.id, name: $0.name, sessionIDs: Set($0.sessionIDs ?? [])) }
        if let id = selectedConsoleID { return bots.first { $0.id == id }.map { .bot(id: $0.id, name: $0.name, sessionIDs: $0.sessionIDs) } }
        if let selectedChat { return overviewScope(of: selectedChat, bots: bots) }
        return connection.history?.selectedFile.map { overviewScope(of: $0) }
    }
}
