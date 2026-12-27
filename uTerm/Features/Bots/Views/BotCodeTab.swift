import AppKit
import SwiftUI
import UDesignKit

/// 本机 Code 标签页里的 bot：侧栏顶上一组（`BotSidebarSection`），选中后右边是它的聊天（`BotDetailView`）。
/// 只有本机的 Code 标签页带它。
struct CodeTabBots {
    let store: BotStore
    let runtime: BotRuntime

    static var live: CodeTabBots { catalog ?? CodeTabBots(store: .shared, runtime: .shared) }

    /// 界面画廊换成假的：测试宿主和正式版共用一份偏好，不能读到用户真的 bot。App 里永远是 nil。
    static var catalog: CodeTabBots?

    /// bot 用过的会话：历史列表里藏掉，不和侧栏顶上重复（`AgentHistoryModel.hiddenSessionIDs`）。
    var sessionIDs: Set<String> {
        Set(store.profiles.flatMap { runtime.hub(for: $0.id)?.sessionIDs ?? [] })
    }
}

/// 侧栏顶上 bot 那一组（有 bot 才出）：一个一行，派出的任务缩进在下面。点一行右边换成它的聊天，右键编辑 / 删除。
/// 新建在「＋」起始页与「≡」菜单里（`CodeTabModel.newBot`）。
struct BotSidebarSection: View {
    let bots: CodeTabBots
    let code: CodeTabModel
    @State private var deleting: BotProfile?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Bot", comment: "Code 列表：bot 那一组的标题；bot 是长期驻留的 Claude / Codex 会话")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(UD.text3)
                .padding(.leading, 10)
                .frame(height: 24, alignment: .center)
            ForEach(bots.store.profiles) { profile in
                let isSelected = code.detail == .bot(profile.id)
                let driver = bots.runtime.driver(for: profile.id)
                // 按钮而不是点按手势：读屏、全键盘操作才按得到。
                Button { code.selectBot(profile.id) } label: {
                    BotSidebarRow(profile: profile, state: bots.runtime.state(for: profile.id), hub: driver?.hub, runsAlone: driver?.runsAlone == true, isSelected: isSelected)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.udPlain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .contextMenu {
                    Button("编辑 bot…") { code.botEditor = profile }
                    Divider()
                    Button("删除 bot…", role: .destructive) { deleting = profile }
                }
                ForEach(driver?.tasks ?? []) { chat in
                    if let task = chat.task {
                        Button {
                            code.selectChat(chat.id)
                            code.sidebarOverlayShown = false
                        } label: {
                            BotTaskRow(task: task, isWaiting: !chat.approvals.isEmpty, isSelected: code.selectedChatID == chat.id)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.udPlain)
                        .accessibilityAddTraits(code.selectedChatID == chat.id ? .isSelected : [])
                        .contextMenu {
                            Button(task.status.isFinished ? AgentSessionText.removeTask : AgentSessionText.cancelTask) {
                                TerminalCloseGuard.requestEndChat(chat.id, in: code)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1).padding(.horizontal, 10) }
        .botDeleteConfirmation(profile: $deleting) { profile in
            bots.runtime.remove(profile.id)
            code.botRemoved(profile.id)
        }
    }
}

extension View {
    /// 删除前问一句（侧栏右键与右边「⋯」共用）。
    func botDeleteConfirmation(profile: Binding<BotProfile?>, onDelete: @escaping (BotProfile) -> Void) -> some View {
        confirmationDialog(String(localized: "删除 bot「\(profile.wrappedValue?.name ?? "")」？"), item: profile) { target in
            Button("删除", role: .destructive) { onDelete(target) }
        } message: { _ in
            Text("会停下它正在做的事，并删掉这里的聊天记录。项目目录里的文件和会话自己的记录不受影响。")
        }
    }
}

private struct BotSidebarRow: View {
    let profile: BotProfile
    let state: BotRuntime.State
    let hub: ConsoleChatHub?
    let runsAlone: Bool
    let isSelected: Bool
    @State private var isHovered = false

    private var status: String {
        let isWorking = hub?.isWorking == true, waiting = hub?.waitingCount ?? 0
        if state == .running, !isWorking, waiting == 0, runsAlone { return AgentSessionText.runsAlone(next: nil).last ?? "" }
        return BotCopy.title(state, isWorking: isWorking, waiting: waiting)
    }

    var body: some View {
        HStack(spacing: 8) {
            AgentHistoryToolBadge(tool: profile.tool, size: 15)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: profile.name).font(UD.body).foregroundStyle(UD.text).lineLimit(1)
                Text(status)
                    .font(UD.caption).foregroundStyle(BotCopy.tone(state) == .danger ? UD.danger : UD.text3).lineLimit(1)
            }
            Spacer(minLength: 0)
            // 等着你处理的：没批的计划、没答的权限和问题。
            if let waiting = hub?.waitingCount, waiting > 0 {
                AttentionBadge(count: waiting)
                    .help(BotCopy.waiting(waiting))
                    .accessibilityLabel(Text(BotCopy.waiting(waiting)))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(isSelected ? AgentHistoryRowBackground.selected : isHovered ? UD.rowHover : Color.clear,
                    in: RoundedRectangle(cornerRadius: AgentHistoryListStyle.platform.rowRadius, style: .continuous))
        .onHover { isHovered = $0 }
    }
}

private struct BotTaskRow: View {
    let task: AgentdTask
    let isWaiting: Bool
    let isSelected: Bool
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            AgentHistoryToolBadge(tool: task.tool, size: 13)
            Text(verbatim: task.title).font(UD.caption).foregroundStyle(UD.text2).lineLimit(1)
            Spacer(minLength: 4)
            Text(isWaiting ? String(localized: "等待审批", comment: "Code 任务：有操作等用户批准") : AgentSessionText.status(task.status))
                .font(.system(size: 10.5)).foregroundStyle(isWaiting ? UD.warning : UD.text4).fixedSize()
        }
        .padding(.leading, 33)
        .padding(.trailing, 10)
        .padding(.vertical, 5)
        .background(isSelected ? AgentHistoryRowBackground.selected : isHovered ? UD.rowHover : Color.clear,
                    in: RoundedRectangle(cornerRadius: AgentHistoryListStyle.platform.rowRadius, style: .continuous))
        .onHover { isHovered = $0 }
    }
}

extension ConsoleCopy.Tone {
    var color: Color {
        switch self {
        case .accent: UD.accentInk
        case .success: UD.success
        case .warning: UD.warning
        case .danger: UD.danger
        case .neutral: UD.text2
        case .secondary: UD.text3
        case .muted: UD.text4
        }
    }
}

/// 一个 bot：顶栏、聊天，右侧可以打开它干活的过程（工具调用、派出的任务）。
struct BotDetailView: View {
    let profile: BotProfile
    let bots: CodeTabBots
    let code: CodeTabModel
    /// 画廊、测试里一出来就开着过程。
    var catalogShowsProcess = false

    @State private var feeds = ChatFeedCache { (session: AgentdSession) in AgentdSessionFeed(session: session) }
    @State private var record = AgentRunRecord()
    @State private var showsProcess = false
    @State private var editing: BotProfile?
    @State private var deleting: BotProfile?
    @State private var isAskingNewSession = false
    @State private var hasLegacyShell = false

    static let chatMinWidth: CGFloat = 300
    static let processMinWidth: CGFloat = 300

    private var runtime: BotRuntime { bots.runtime }
    private var state: BotRuntime.State { runtime.state(for: profile.id) }

    var body: some View {
        if let driver = runtime.driver(for: profile.id) {
            VStack(spacing: 0) {
                header(driver)
                Rectangle().fill(UD.border).frame(height: 1)
                banner(driver)
                GeometryReader { proxy in
                    // 摆不下两边就只显示一个：不硬塞，两头会被裁掉。
                    if !showsProcess {
                        chat(driver)
                    } else if proxy.size.width >= Self.chatMinWidth + 1 + Self.processMinWidth {
                        HSplitView {
                            chat(driver).frame(minWidth: Self.chatMinWidth)
                            process(driver).frame(minWidth: Self.processMinWidth)
                        }
                    } else {
                        process(driver)
                    }
                }
            }
            // 正看着它：它的新消息不发系统通知（`ConsoleNotifier`）。
            .onAppear {
                ConsoleNotifier.shared.setVisible(profile.id, true)
                if catalogShowsProcess { showsProcess = true }
            }
            .onDisappear { ConsoleNotifier.shared.setVisible(profile.id, false) }
            .task(id: state) {
                guard state == .occupied, !TestHostEnvironment.isActive else { return }
                hasLegacyShell = await LegacyConsole.shell(of: profile.id) != nil
            }
            .sheet(item: $editing) { profile in
                BotEditor(profile: profile, isNew: false, code: code, canChangeTool: runtime.canChangeTool(of: profile.id)) { runtime.save($0) }
            }
            .modifier(AgentRunRecordSheet(record: record))
            .botDeleteConfirmation(profile: $deleting) { profile in
                runtime.remove(profile.id)
                code.botRemoved(profile.id)
            }
            .confirmationDialog(String(localized: "开始新的会话？", comment: "Bot：放下现在的上下文重新开始"), isPresented: $isAskingNewSession) {
                Button("开始新会话", role: .destructive) { runtime.newSession(profile.id) }
            } message: {
                Text("它不再记得之前聊过的内容。聊天记录留着，原来的会话仍在 Claude Code 或 Codex 的历史里。")
            }
        }
    }

    private func chat(_ driver: BotDriver) -> some View {
        let feed = driver.session.map { feeds.feed(for: $0) }
        return ConsoleChatView(hub: driver.hub, isStopped: state == .stopped, directory: profile.directory, menus: AnyView(
            AgentTurnMenus(tool: profile.tool, code: code, options: Binding { driver.options } set: { driver.choose($0) },
                           offersPlan: false, isBusy: driver.isWorking, originalApproval: driver.originalApproval,
                           onApproval: { _ in driver.settledApproval() })),
                               background: feed?.backgroundRuns ?? [], backgroundState: feed?.process ?? AgentProcessState(),
                               runActions: driver.session.map { session in
                                   record.actions(for: session, history: code.history, control: nil) { [weak code] in code?.selectChat($0.id) }
                               } ?? AgentRunActions())
    }

    @ViewBuilder private func process(_ driver: BotDriver) -> some View {
        if let session = driver.session {
            AgentdSessionView(session: session, code: code, isReadOnly: true, onEnd: {}).id(session.id)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "list.bullet.indent").font(.system(size: 26)).foregroundStyle(UD.text4)
                Text("它干活时，过程显示在这里", comment: "Bot：右侧「过程」空着时").font(UD.body).foregroundStyle(UD.text3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: 提示

    @ViewBuilder private func banner(_ driver: BotDriver) -> some View {
        switch state {
        case .occupied:
            ConsoleBanner(systemImage: "rectangle.on.rectangle", tint: UD.warning, text: BotCopy.occupied,
                          actionTitle: hasLegacyShell ? String(localized: "结束旧控制台", comment: "Bot：结束还在后台跑着的旧版控制台里的 Claude") : nil) {
                Task {
                    await LegacyConsole.end(profile.id)
                    hasLegacyShell = false
                    await driver.recheck()
                }
            }
        case .failed(let message):
            ConsoleBanner(systemImage: "exclamationmark.triangle", tint: UD.danger, text: message,
                          actionTitle: String(localized: "重试")) { runtime.start(profile.id) }
        case .stopped, .starting:
            EmptyView()
        case .running:
            if profile.canRunAlone, profile.runsAlone == nil {
                ConsoleBanner(systemImage: "clock", tint: UD.text3,
                              text: String(localized: "自动运行未开启，要你说话才做。点「开始」会马上接着做没做完的事，之后也会自己运行。", comment: "Bot：从旧控制台迁来的"),
                              actionTitle: String(localized: "开始", comment: "Bot：开启自动运行"),
                              action: { runtime.setRunsAlone(true, for: profile.id) },
                              otherTitle: String(localized: "不用", comment: "Bot：不开启自动运行"),
                              other: { runtime.setRunsAlone(false, for: profile.id) })
            }
            if let auto = driver.session?.auto, auto.isPaused {
                ConsoleBanner(systemImage: "pause.circle", tint: UD.warning, text: AgentSessionText.paused(auto.limit),
                              actionTitle: String(localized: "继续")) { runtime.setRunsAlone(true, for: profile.id) }
            }
        }
    }

    // MARK: 顶栏

    private func header(_ driver: BotDriver) -> some View {
        HStack(spacing: 10) {
            AgentHistoryToolBadge(tool: profile.tool, size: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: profile.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(UD.text)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    let lines = state == .running && !driver.isWorking ? BotCopy.idle(driver) : [BotCopy.title(state, isWorking: driver.isWorking)]
                    ViewThatFits(in: .horizontal) {
                        ForEach(lines, id: \.self) { Text(verbatim: $0).lineLimit(1) }
                        Text(verbatim: lines.last ?? "").lineLimit(1).truncationMode(.tail).frame(minWidth: 0)
                    }
                    .layoutPriority(1)
                    .help(lines.first ?? "")
                    Text(verbatim: "·")
                    Text(verbatim: RemoteLocalWorkspaces.displayPath(profile.directory, home: LocalShellWorkspaces.home))
                        .lineLimit(1).truncationMode(.middle)
                }
                .font(.system(size: 11)).foregroundStyle(UD.text3)
            }
            Spacer(minLength: 8)
            if state == .stopped {
                UDButton(title: String(localized: "启动"), systemImage: "play.fill", height: 26) { runtime.start(profile.id) }
            } else if driver.isWorking {
                iconButton("stop.fill", help: String(localized: "停下这一轮", comment: "Bot 顶栏：停下正在做的事，bot 照常待命")) {
                    driver.session?.cancel()
                }
            }
            iconButton("sidebar.right", help: showsProcess ? String(localized: "隐藏过程", comment: "Bot 顶栏：收起右侧的工具调用与任务")
                        : String(localized: "显示过程", comment: "Bot 顶栏：在右侧看它的工具调用与任务")) { showsProcess.toggle() }
            UDDropdown(anchor: .trailing) { _ in
                Image(systemName: "ellipsis")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                    .iconButtonHover(cornerRadius: 6)
            } content: {
                UDMenu(width: 176, maxHeight: nil, items: menu(driver))
            }
            .fixedSize()
            .help(String(localized: "更多"))
            .accessibilityLabel(Text("更多"))
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .frame(minHeight: AgentHistorySessionListMetrics.headerHeight)
    }

    private func menu(_ driver: BotDriver) -> [UDMenuItem] {
        var items = [UDMenuItem(label: String(localized: "编辑 bot…")) { editing = profile }]
        if profile.canRunAlone {
            let isOn = profile.runsAlone == true
            items.append(UDMenuItem(label: isOn ? String(localized: "关闭自动运行", comment: "Bot 菜单") : String(localized: "开启自动运行", comment: "Bot 菜单")) {
                runtime.setRunsAlone(!isOn, for: profile.id)
            })
        }
        if state != .stopped { items.append(UDMenuItem(label: String(localized: "停止")) { runtime.stop(profile.id) }) }
        items += [
            UDMenuItem(label: String(localized: "开始新会话…", comment: "Bot 菜单：放下现在的上下文重新开始")) { isAskingNewSession = true },
            UDMenuItem(label: String(localized: "清空聊天记录")) { driver.hub.clearHistory() },
            .divider(),
            UDMenuItem(label: String(localized: "删除 bot…"), danger: true) { deleting = profile },
        ]
        return items
    }

    private func iconButton(_ systemImage: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .iconButtonHover(cornerRadius: 6)
        .help(help)
        .accessibilityLabel(Text(help))
    }
}

/// 新建 / 编辑 bot。标题一行，下面字段一个一个往下排，底部一行操作。只有工作目录是必填的；错误只在填了不合规矩的东西时出现。
struct BotEditor: View {
    let isNew: Bool
    let code: CodeTabModel
    var canChangeTool = true
    let onSave: (BotProfile) -> Void
    private let original: BotProfile
    @State private var profile: BotProfile
    @State private var model: String
    @State private var hasChosenApproval = false
    @Environment(\.dismiss) private var dismiss

    init(profile: BotProfile, isNew: Bool, code: CodeTabModel, canChangeTool: Bool = true, onSave: @escaping (BotProfile) -> Void) {
        original = profile
        _profile = State(initialValue: profile)
        _model = State(initialValue: profile.model ?? "")
        self.isNew = isNew
        self.canChangeTool = canChangeTool
        self.code = code
        self.onSave = onSave
    }

    private var candidate: BotProfile {
        var saved = profile
        saved.model = model
        return saved.normalized
    }

    /// 换了工具或目录，存下去会怎样；没换为 nil。
    private var consequence: String? {
        guard !isNew, !candidate.continuesSession(of: original) else { return nil }
        guard candidate.directory == original.directory else {
            return String(localized: "换了目录，会开始新的会话。聊天记录留着。", comment: "Bot 编辑面板")
        }
        return original.parked?[candidate.tool.rawValue] == nil
            ? String(localized: "会开始新的会话，并把最近的聊天带给它，更早的它不知道。原来的会话留着，换回来能接着用。", comment: "Bot 编辑面板：换了工具")
            : String(localized: "接着用它原来的会话，并把离开期间的聊天带给它。", comment: "Bot 编辑面板：换回以前用过的工具")
    }

    var body: some View {
        let candidate = candidate
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(isNew ? "新建 bot" : "编辑 bot")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(UD.text)
                Text("在一个目录里长期留着同一个会话：聊天、批准计划，也能派任务给别的模型。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(UD.text3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            Rectangle().fill(UD.border).frame(height: 1)
            fields(problem: candidate.problem)
            Rectangle().fill(UD.border).frame(height: 1)
            HStack(spacing: 10) {
                if let consequence {
                    Label(consequence, systemImage: "info.circle")
                        .font(.system(size: 11)).foregroundStyle(UD.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                UDButton(title: String(localized: "取消"), style: .secondary) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                UDButton(title: isNew ? String(localized: "创建") : String(localized: "保存")) {
                    onSave(candidate)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(candidate.directory.isEmpty || candidate.problem != nil)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(width: 480)
        .background(UD.bg)
        .task(id: profile.tool) { await code.loadModels(for: profile.tool) }
        // 新建的先照用户自己在终端里的来。
        .task(id: [profile.tool.rawValue, profile.directory]) {
            guard isNew, !hasChosenApproval, profile.directory.hasPrefix("/"), let host = code.chatHost?.host,
                  let mode = await host.approvalDefault(for: profile.tool, in: profile.directory), !Task.isCancelled, !hasChosenApproval else { return }
            profile.approvalMode = mode == .fullAccess ? .ask : mode
        }
    }

    private func fields(problem: BotProfile.Problem?) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            FormField(label: String(localized: "工作目录")) {
                HStack(alignment: .top, spacing: 8) {
                    UDTextField(placeholder: "/Users/…", text: $profile.directory,
                                errorMessage: problem == .directory ? BotCopy.problem(.directory) : nil, monospaced: true)
                    UDButton(title: String(localized: "选择…"), style: .secondary, action: chooseDirectory)
                }
            }
            FormField(label: String(localized: "名称")) {
                UDTextField(placeholder: BotProfile.defaultName(for: profile.directory).isEmpty
                                ? String(localized: "默认用目录名") : BotProfile.defaultName(for: profile.directory),
                            text: $profile.name)
            }
            HStack(alignment: .top, spacing: 14) {
                FormField(label: String(localized: "工具", comment: "Bot 编辑面板：用 Claude Code 还是 Codex 跑")) {
                    picker(selected: profile.tool.displayName, items: BotProfile.tools.map { tool in
                        UDMenuItem(key: tool.rawValue, label: tool.displayName, active: tool == profile.tool) {
                            if tool != profile.tool { (model, profile.effort) = ("", nil) }
                            profile.tool = tool
                            if !tool.approvalModes.contains(profile.approvalMode) { profile.approvalMode = .ask }
                        }
                    })
                    .disabled(!canChangeTool)
                    .opacity(canChangeTool ? 1 : 0.5)
                    .help(canChangeTool ? "" : BotCopy.cannotChangeTool)
                }
                FormField(label: String(localized: "默认模型", comment: "模型选择器：用编码工具自己的设置")) {
                    picker(selected: modelName, items: modelItems)
                }
            }
            HStack(alignment: .top, spacing: 14) {
                FormField(label: String(localized: "审批方式", comment: "Code 会话输入框：哪些操作要先问")) {
                    picker(selected: AgentSessionText.name(profile.approvalMode), items: profile.tool.approvalModes.map { mode in
                        UDMenuItem(key: mode.rawValue, label: AgentSessionText.name(mode), active: mode == profile.approvalMode) {
                            profile.approvalMode = mode
                            hasChosenApproval = true
                        }
                    })
                }
                if !efforts.isEmpty {
                    FormField(label: String(localized: "推理强度", comment: "Code 会话：模型想多久")) {
                        picker(selected: profile.effort ?? AgentSessionText.defaultEffort,
                               items: [UDMenuItem(key: "default", label: AgentSessionText.defaultEffort, active: profile.effort == nil) { profile.effort = nil }]
                                   + efforts.map { effort in
                                       UDMenuItem(key: effort, label: effort, active: profile.effort == effort) { profile.effort = effort }
                                   })
                    }
                }
            }
            FormField(label: String(localized: "自动运行", comment: "Bot 编辑面板：没人说话时，到了定好的时间自己开始")) {
                HStack(alignment: .top, spacing: 10) {
                    Text(profile.canRunAlone ? BotCopy.runsAloneHint : BotCopy.cannotRunAlone)
                        .font(.system(size: 11)).foregroundStyle(UD.text3)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if profile.canRunAlone {
                        UDToggle(Binding { profile.runsAlone == true } set: { profile.runsAlone = $0 })
                            .accessibilityLabel(Text("自动运行", comment: "Bot 编辑面板：没人说话时，到了定好的时间自己开始"))
                    }
                }
            }
            FormField(label: String(localized: "开场白")) {
                VStack(alignment: .leading, spacing: 6) {
                    UDTextField(placeholder: "/triage", text: $profile.startPrompt, monospaced: true)
                    Text("开始新会话时自动说的第一句话，通常是一个技能。可以空着。")
                        .font(.system(size: 11)).foregroundStyle(UD.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
    }

    private var defaultModel: String { String(localized: "默认", comment: "新建控制台：模型留空时用 Claude Code 自己的缺省") }
    /// 能选的强度由模型定；存着的那一档在模型列表读到之前也列着。
    private var efforts: [String] {
        let known = code.takesTurnOptions ? code.models(for: profile.tool).efforts(of: model.isEmpty ? nil : model) : []
        return known.isEmpty ? [profile.effort].compactMap { $0 } : known
    }

    private func choose(_ id: String) {
        model = id
        if let effort = profile.effort, !code.models(for: profile.tool).efforts(of: id.isEmpty ? nil : id).contains(effort) { profile.effort = nil }
    }

    private var modelName: String {
        model.isEmpty ? defaultModel : code.models(for: profile.tool).first { $0.id == model }?.name ?? model
    }

    /// 读得到的模型；从旧版迁来的、列表里没有的那个也留着选。
    private var modelItems: [UDMenuItem] {
        var known = code.models(for: profile.tool).map { ($0.id, $0.name) }
        if !model.isEmpty, !known.contains(where: { $0.0 == model }) { known.insert((model, model), at: 0) }
        return [UDMenuItem(key: "default", label: defaultModel, active: model.isEmpty) { choose("") }]
            + known.map { id, name in UDMenuItem(key: id, label: name, active: model == id) { choose(id) } }
    }

    private func picker(selected: String, items: [UDMenuItem]) -> some View {
        UDDropdown(anchor: .leading) { _ in
            HStack(spacing: 6) {
                Text(verbatim: selected).font(UD.body).foregroundStyle(UD.text).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(UD.text3)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .frame(maxWidth: .infinity)
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(UD.border))
            .contentShape(Rectangle())
        } content: {
            UDMenu(width: 210, items: items)
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { profile.directory = url.path }
    }
}
