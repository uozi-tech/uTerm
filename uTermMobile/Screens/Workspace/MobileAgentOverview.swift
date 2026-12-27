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
    /// 它属于哪个会话（`AgentOverviewEntry.Target.run`）。
    @State private var runSession: UUID?
    @State private var output = AgentRunOutputModel()
    @State private var process = AgentProcessState()

    var body: some View {
        AgentOverviewList(source: tab, scope: scope, entries: tab.overviewEntries(in: scope), model: model, selection: tab.overviewSelection, onBack: back) { target in
            switch target {
            case .chat(let id): tab.selectChat(id)
            case .record(let path): tab.connection.history?.file(at: path).map(tab.select)
            case .run(let session, let id):
                runSession = session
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
                    if run.hasOutput {
                        AgentRunOutputView(run: run, model: output, state: process)
                    } else {
                        AgentRunDetail(run: run, state: process)
                    }
                }
                .padding(20)
            }
            .task { await follow(run) }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private func follow(_ run: AgentRun) async {
        guard run.hasOutput else { return }
        let chat = tab.chats.first { $0.id == runSession }, bot = tab.consoles.first { $0.id == runSession }
        let ids = chat?.nativeSessionID.map { [$0] } ?? bot?.sessionIDs ?? []
        let tool = chat?.tool ?? AgentHistoryTool.allCases.first { $0.displayName == bot?.agent } ?? .claude
        await tab.connection.history?.follow(output, run: run, sessionIDs: Set(ids), tool: tool)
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
