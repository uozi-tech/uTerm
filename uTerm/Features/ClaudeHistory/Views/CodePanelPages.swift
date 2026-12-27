import AppKit
import SwiftUI
import UDesignKit

/// 右边打开的一个会话、任务或记录。跑着的能聊、能批准，和在中间看的是同一个会话（草稿、审批都是一份）；没跑着的看记录，说一句就接上。
struct CodePanelChatPage: View {
    let code: CodeTabModel
    let item: CodePanelItem
    let scope: AgentOverviewScope
    let onBack: () -> Void

    var body: some View {
        let state = code.panel.state(of: item.id, in: scope)
        if let chat = code.chat(forPanel: item.ref) {
            AgentdSessionView(session: chat, code: code, panel: .init(state: state, onBack: onBack, onCenter: { code.openInCenter(item) }),
                              onEnd: { TerminalCloseGuard.requestEndChat(chat.id, in: code) })
                .id(chat.id)
                .task { await code.prepareRecord(of: chat) }
        } else if let file = code.record(forPanel: item.ref), let history = code.history {
            CodePanelRecordPage(code: code, history: history, file: file, state: state, onBack: onBack, onCenter: { code.openInCenter(item) }).id(file.path)
        } else {
            CodePanelEmpty(symbol: "bubble.left", text: String(localized: "正在读取…"))
        }
    }
}

private struct CodePanelRecordPage: View {
    let code: CodeTabModel
    let history: AgentHistoryModel
    let file: AgentHistorySessionFile
    let state: CodePanelItemState
    let onBack: () -> Void
    let onCenter: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            CodePanelPageHeader(onBack: onBack, onCenter: onCenter) {
                AgentHistoryToolBadge(tool: file.tool, size: 15)
                Text(verbatim: AgentHistoryText.sessionTitle(file, metadata: history.metadata[file.path])).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
            }
            if let transcript = state.transcript {
                AgentTranscriptMetalMessages(transcript: transcript, control: state.control).frame(maxHeight: .infinity)
            } else {
                Color.clear.frame(maxHeight: .infinity)
            }
            if code.continuesInline(file) { AgentRecordComposer(code: code, file: file) }
        }
        .task {
            if state.transcript == nil { state.transcript = await history.panelTranscript(of: file) }
            state.transcript?.setFollowing(true)
        }
        .onDisappear { state.stop() }
    }
}

/// 一个子代理、后台命令：有完整记录的看记录，没有的只写已有的状态和输出。没有输入框：它不收话；等它批准的卡在下面。
struct CodePanelAgentPage: View {
    let code: CodeTabModel
    let item: CodePanelItem
    let scope: AgentOverviewScope
    let onBack: () -> Void

    var body: some View {
        let state = code.panel.state(of: item.id, in: scope), session = code.chat(forPanel: item.session), run = session?.anyRun(item.ref)
        VStack(spacing: 0) {
            CodePanelPageHeader(onBack: onBack, onCenter: nil) {
                AgentStatusIcon(status: run?.status ?? .completed)
                Text(verbatim: run?.name ?? item.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                if let run { Text(verbatim: AgentProcessText.state(run)).font(UD.caption).foregroundStyle(UD.text3).lineLimit(1).truncationMode(.tail) }
            }
            if let transcript = state.transcript {
                AgentTranscriptMetalMessages(transcript: transcript, control: state.control).frame(maxHeight: .infinity)
            } else if let run {
                ScrollView {
                    Group {
                        if run.hasOutput { AgentRunOutputView(run: run, model: state.output, state: state.process) } else { AgentRunDetail(run: run, state: state.process) }
                    }
                    .padding(16)
                }
                .defaultScrollAnchor(run.hasOutput ? .bottom : .top, for: .sizeChanges)
                .frame(maxHeight: .infinity)
            } else {
                CodePanelEmpty(symbol: "person.2", text: String(localized: "正在读取…"))
            }
            if let session, let run {
                let feed = state.feeds.feed(for: session)
                ForEach(session.approvals.filter { $0.subagentID == run.id }) { approval in
                    AgentdSessionSlot(slot: .approval(session: session.id, id: approval.id), session: session, feed: feed)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                }
            }
        }
        .task(id: run?.status.isActive) {
            if let run, run.hasOutput, let session { await code.history?.follow(state.output, run: run, sessionIDs: session.nativeSessionID.map { [$0] } ?? [], tool: session.tool) } else { await load(state, session: session, run: run) }
        }
        .onDisappear { state.stop() }
    }

    /// Claude Code 边跑边写它的记录，刚派出时可能还没有。
    private func load(_ state: CodePanelItemState, session: AgentdSession?, run: AgentRun?) async {
        guard let history = code.history, let native = session?.nativeSessionID, session?.tool == .claude, run?.kind == .subagent else { return }
        while state.transcript == nil, !Task.isCancelled {
            state.transcript = await history.subagentRecord(of: native, agentID: item.ref)
            guard state.transcript == nil, run?.status.isActive == true else { break }
            try? await Task.sleep(for: .seconds(2))
        }
        if !Task.isCancelled { state.transcript?.setFollowing(true) }
    }
}

/// 一个文件。重开 App 之后第一次看到它时才读。
struct CodePanelFilePage: View {
    let code: CodeTabModel
    let item: CodePanelItem
    let scope: AgentOverviewScope
    let host: CodePanelFileHost?

    var body: some View {
        if let host, let buffer = code.panel.files.buffer(at: item.ref, in: scope) {
            host.content(buffer)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.previewPaneClose, PreviewPaneClose { host.close(buffer) })
                .id(buffer.id)
        } else {
            CodePanelEmpty(symbol: "doc.text", text: String(localized: "正在读取…"))
                // 没有了的文件：安静地去掉。
                .task { if await host?.restore(item.ref, scope) != true { code.panel.close(item.id, in: scope) } }
        }
    }
}

/// 页顶上一行：左边回到「会话」，右边「在中间打开」。
struct CodePanelPageHeader<Title: View>: View {
    let onBack: () -> Void
    let onCenter: (() -> Void)?
    @ViewBuilder let title: Title

    var body: some View {
        HStack(spacing: 8) {
            CodePanelBackButton(action: onBack)
            title
            Spacer(minLength: 8)
            if let onCenter { CodePanelCenterButton(action: onCenter) }
        }
        .padding(.leading, 6).padding(.trailing, 8)
        .frame(height: 36)
    }
}

struct CodePanelBackButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.backward").font(.system(size: 12, weight: .semibold)).frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.udPlain).iconButtonHover(cornerRadius: 6)
        .help(String(localized: "回到会话列表", comment: "Code 右侧面板：左上的返回箭头"))
        .accessibilityLabel(Text("回到会话列表", comment: "Code 右侧面板：左上的返回箭头"))
    }
}

struct CodePanelCenterButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.up.backward.square").font(.system(size: 13)).frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.udPlain).iconButtonHover(cornerRadius: 6)
        .help(String(localized: "在中间打开", comment: "Code 右侧面板：把这个会话换到中间看"))
        .accessibilityLabel(Text("在中间打开", comment: "Code 右侧面板：把这个会话换到中间看"))
    }
}

struct CodePanelEmpty: View {
    let symbol: String
    let text: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 26)).foregroundStyle(UD.text4)
            Text(verbatim: text).font(UD.body).foregroundStyle(UD.text3).multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
