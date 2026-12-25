import SwiftUI
import UDesignKit

/// Code 右边的一个聊天：顶上一行（工具、标题、「⋯」），中间整段一个 Metal 文档，下面输入框。
struct AgentdSessionView: View {
    let session: AgentdSession
    let onEnd: () -> Void

    @State private var feeds = ChatFeedCache { (session: AgentdSession) in AgentdSessionFeed(session: session) }
    @State private var draft = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            if case .ended(let reason) = session.phase { endedBanner(reason) }
            conversation
            composer
        }
    }

    private var feed: AgentdSessionFeed {
        let feed = feeds.feed(for: session)
        feed.slotView = { slot, session in AnyView(AgentdSessionSlot(slot: slot, session: session).padding(.vertical, 2)) }
        return feed
    }

    @ViewBuilder private var conversation: some View {
        if session.turns.isEmpty, session.earlier.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 28)).foregroundStyle(UD.text4)
                Text(verbatim: RemoteLocalWorkspaces.displayPath(session.directory, home: LocalShellWorkspaces.home))
                    .font(UD.caption).foregroundStyle(UD.text3).lineLimit(1).truncationMode(.middle)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            AgentTranscriptMetalMessages(transcript: feed, style: .console, behavior: .chat())
                .frame(maxHeight: .infinity)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            AgentHistoryToolBadge(tool: session.tool, size: 15)
            Text(session.title ?? AgentHistoryText.newSession)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(UD.text)
                .lineLimit(1)
            Spacer(minLength: 8)
            UDDropdown(anchor: .trailing) { _ in
                Image(systemName: "ellipsis")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                    .iconButtonHover(cornerRadius: 6)
            } content: {
                UDMenu(width: 168, maxHeight: nil, items: [
                    UDMenuItem(label: AgentHistoryText.endSession, danger: true, action: onEnd),
                ])
            }
            .fixedSize()
            .help(String(localized: "更多"))
            .accessibilityLabel(Text("更多"))
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: AgentHistorySessionListMetrics.headerHeight)
    }

    private func endedBanner(_ reason: String?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 13)).foregroundStyle(UD.warning)
            Text(reason ?? AgentHistoryText.sessionEndedBanner)
                .font(.system(size: 12.5)).foregroundStyle(UD.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            UDButton(title: String(localized: "重新连接"), systemImage: "arrow.clockwise") { Task { await session.reconnect() } }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1) }
    }

    private var composer: some View {
        UDAgentComposer(
            text: $draft,
            placeholder: String(localized: "给 \(session.tool.displayName) 发消息…", comment: "Code 聊天输入框的占位；参数是 Claude Code / Codex"),
            fontSize: ConsoleChatView.textSize,
            canSend: session.canSend && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            canStop: session.phase == .running,
            onSend: { if session.send(draft) { draft = "" } },
            onStop: { session.cancel() },
            accessory: { EmptyView() },
            toolbar: { EmptyView() })
            .frame(maxWidth: ConsoleChatView.columnWidth + 8)
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity)
    }
}

/// 嵌在聊天末尾的：审批卡（和控制台同一张）、「思考中」。
struct AgentdSessionSlot: View {
    let slot: AgentdSessionFeed.Slot
    let session: AgentdSession

    var body: some View {
        switch slot {
        case .thinking:
            AgentThinkingIndicator().frame(maxWidth: .infinity, alignment: .leading)
        case .approval(let id):
            if let approval = session.approvals.first(where: { $0.id == id }) {
                if approval.kind == .question { question(approval) } else { card(approval) }
            }
        }
    }

    private func card(_ approval: AgentdApproval) -> some View {
        UDAgentApprovalCard(
            title: approval.kind == .plan
                ? String(localized: "\(session.tool.displayName) 写好了计划", comment: "Code 聊天：等用户批准计划；参数是 Claude Code / Codex")
                : String(localized: "\(session.tool.displayName) 请求权限", comment: "Code 聊天：等用户批准一次操作；参数是 Claude Code / Codex"),
            toolName: approval.toolName.isEmpty ? "" : AgentToolPresentation.label(AgentToolPresentation.kind(of: approval.toolName)),
            reason: approval.reason,
            detail: session.detail(of: approval),
            allowForSessionTitle: nil,
            onDeny: { session.answer(approval.id, allow: false) },
            onAllow: { session.answer(approval.id, allow: true) })
    }

    private func question(_ approval: AgentdApproval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: approval.detail).font(.system(size: 13)).foregroundStyle(UD.text)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("这里还不能直接选答案。跳过之后，把回答当作下一条消息发出去。")
                    .font(UD.caption).foregroundStyle(UD.text3).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                UDButton(title: String(localized: "跳过", comment: "Code 聊天：不回答 Agent 的问题"), style: .secondary, height: 24) {
                    session.answer(approval.id, allow: false)
                }
            }
        }
        .padding(12)
        .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(UD.border) }
    }
}

/// 侧栏顶上「聊天」那一组：开着的聊天一个一行。
struct AgentdSidebarSection: View {
    let code: CodeTabModel

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("聊天", comment: "Code 侧栏：开着的聊天那一组的组名")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(UD.text3)
                .padding(.leading, 10)
                .frame(height: 24, alignment: .center)
            ForEach(code.chats) { chat in
                let isSelected = code.selectedChatID == chat.id
                Button { code.selectChat(chat.id) } label: { AgentdSidebarRow(session: chat, isSelected: isSelected) }
                    .buttonStyle(.udPlain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .contextMenu {
                        Button(AgentHistoryText.endSession, role: .destructive) { TerminalCloseGuard.requestEndChat(chat.id, in: code) }
                    }
            }
        }
        .padding(6)
        .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1).padding(.horizontal, 10) }
    }
}

private struct AgentdSidebarRow: View {
    let session: AgentdSession
    let isSelected: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(dot).frame(width: 7, height: 7)
            Text(session.title ?? AgentHistoryText.newSession).font(UD.body).foregroundStyle(UD.text).lineLimit(1)
            Spacer(minLength: 0)
            Text(verbatim: session.tool.displayName).font(UD.caption).foregroundStyle(UD.text3)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .background(isSelected ? AgentHistoryRowBackground.selected : hovering ? UD.rowHover : Color.clear,
                    in: RoundedRectangle(cornerRadius: AgentHistoryListStyle.platform.rowRadius, style: .continuous))
        .onHover { hovering = $0 }
    }

    /// 等你点头是黄的，忙着是强调色，断开是灰的。
    private var dot: Color {
        if session.isEnded { return UD.text4 }
        if !session.approvals.isEmpty { return UD.warning }
        return session.phase == .idle ? UD.success : UD.accentInk
    }
}
