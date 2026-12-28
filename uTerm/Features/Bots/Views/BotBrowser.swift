import SwiftUI
import UDesignKit

/// bot 窗口里几处共用的尺寸。
enum CodeTabLayout {
    /// 右边至少留这么宽：对话不至于一行几个字。
    nonisolated static let minimumDetailWidth = 380.0
    static let sidebarRange = 220.0...420.0
    /// 侧栏收起时左边那条窄轨的宽度。
    static let railWidth: CGFloat = 36
    /// 顶上那一行的高度：侧栏、聊天、右侧面板等高。
    static let headerHeight: CGFloat = 44
}

/// bot 窗口的内容：左边 bot 和它们派出的任务，右边是选中那个的聊天，再右边是面板（会话总览、过程、文件）。
struct BotBrowser: View {
    let code: CodeTabModel
    let bots: CodeTabBots
    /// 第一次显示时建文件通道：面板里看任务、子代理的记录用。
    let makeConnection: () -> AgentHistoryConnection

    var body: some View {
        GeometryReader { proxy in
            let upper = max(CodeTabLayout.sidebarRange.lowerBound,
                            min(CodeTabLayout.sidebarRange.upperBound, Double(proxy.size.width) - CodeTabLayout.minimumDetailWidth))
            HStack(spacing: 0) {
                if code.sidebarHidden {
                    rail
                    Rectangle().fill(UD.border).frame(width: 1)
                } else {
                    sidebar.frame(width: min(max(code.sidebarWidth, CodeTabLayout.sidebarRange.lowerBound), upper))
                    ColumnResizer(width: Bindable(code).sidebarWidth, range: CodeTabLayout.sidebarRange.lowerBound...upper, sign: 1)
                }
                CodePanelContainer(code: code, bots: bots) { detail }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(UD.card)
        .task { await code.open(makeConnection) }
        .task { await code.connectChats() }
        .onAppear { selectFirstIfNeeded() }
        .onChange(of: bots.store.profiles.map(\.id)) { _, _ in selectFirstIfNeeded() }
        .onChange(of: bots.sessionIDs, initial: true) { _, ids in code.botSessionIDs = ids }
        .onChange(of: code.chatRecordRevision) { _, _ in Task { await code.chatRecordsChanged() } }
        .alert(Text("无法继续这个会话"), isPresented: Binding(get: { code.notice != nil }, set: { if !$0 { code.notice = nil } })) {
        } message: {
            Text(code.notice ?? "")
        }
        .confirmsSessionUse(code.usePrompt)
        .sheet(item: Bindable(code).botEditor) { profile in
            BotEditor(profile: profile, isNew: bots.store.profile(profile.id) == nil, code: code) { saved in
                bots.runtime.save(saved)
                code.selectBot(saved.id)
            }
        }
    }

    private func selectFirstIfNeeded() {
        if code.detail == .empty, let first = bots.store.profiles.first { code.selectBot(first.id) }
    }

    // MARK: 左边

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                Text(verbatim: BotWindowView.title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(UD.text)
                Spacer(minLength: 8)
                WSIconButton(systemName: "plus", help: String(localized: "新建 bot…")) { code.newBot() }
                WSIconButton(systemName: "sidebar.left", help: String(localized: "收起侧栏", comment: "bot 窗口：收起左边的列表")) { code.sidebarHidden = true }
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .frame(height: CodeTabLayout.headerHeight)
            ScrollView { BotSidebarSection(bots: bots, code: code) }
        }
    }

    private var rail: some View {
        VStack(spacing: 0) {
            WSIconButton(systemName: "sidebar.left", help: String(localized: "展开侧栏", comment: "bot 窗口：展开左边的列表")) { code.sidebarHidden = false }
                .frame(height: CodeTabLayout.headerHeight)
            Spacer(minLength: 0)
        }
        .frame(width: CodeTabLayout.railWidth)
        .frame(maxHeight: .infinity)
    }

    // MARK: 中间

    @ViewBuilder private var detail: some View {
        switch code.detail {
        case .bot(let id):
            if let profile = bots.store.profile(id) { BotDetailView(profile: profile, bots: bots, code: code).id(id) } else { empty }
        case .chat(let id):
            if let chat = code.chat(id) {
                AgentdSessionView(session: chat, code: code, onEnd: { TerminalCloseGuard.requestEndChat(id, in: code) }).id(id)
                    .task { await code.prepareRecord(of: chat) }
            } else {
                empty
            }
        case .empty:
            empty
        }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Text("在一个目录里长期留着同一个会话：聊天、批准计划，也能派任务给别的模型。")
                .font(UD.body).foregroundStyle(UD.text3).multilineTextAlignment(.center).frame(maxWidth: 320)
            UDButton(title: String(localized: "新建 bot…"), systemImage: "plus") { code.newBot() }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
