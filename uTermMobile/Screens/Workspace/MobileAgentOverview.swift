import SwiftUI
import UDesignKit

/// 会话、bot、记录顶栏上的按钮：从下面拉出同一个项目的会话，或者这个 bot 派出的任务，连同子代理、后台命令（同 Mac 的右侧面板）。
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
    /// 正在看的那个子代理、后台命令。
    @State private var run: AgentRun?
    @State private var process = AgentProcessState()

    var body: some View {
        AgentOverviewList(source: tab, scope: scope, entries: tab.overviewEntries(in: scope), model: model, selection: tab.overviewSelection, onBack: back) { target in
            switch target {
            case .chat(let id): tab.selectChat(id)
            case .record(let path): tab.connection.history?.file(at: path).map(tab.select)
            case .run(let session, let id):
                run = tab.chats.first { $0.id == session }?.listedRuns.first { $0.id == id } ?? tab.overviewRuns(ofBot: session).first { $0.id == id }
                return
            }
            onClose()
        }
        .padding(.top, 14)
        .background(M.surface)
        .sheet(item: $run) { run in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        AgentStatusIcon(status: run.status)
                        Text(verbatim: run.name).font(M.sans(16)).fontWeight(.semibold)
                    }
                    Text(verbatim: AgentProcessText.state(run)).font(M.sans(13)).foregroundStyle(M.text3)
                    AgentRunDetail(run: run, state: process)
                }
                .padding(20)
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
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

    func overviewRuns(ofBot id: UUID) -> [AgentRun] { consoles.first { $0.id == id }?.runs?.map(\.agentRun) ?? [] }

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
