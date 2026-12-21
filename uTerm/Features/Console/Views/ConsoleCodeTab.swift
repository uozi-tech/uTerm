import AppKit
import SwiftUI
import UDesignKit

/// 本机 Code 标签页里的控制台：侧栏顶上「控制台」一组（`ConsoleCodeSidebarSection`），选中后右边是它的聊天
///（`ConsoleDetailView`）。只有本机的 Code 标签页带它（SSH 主机、镜像别的 Mac 的没有：控制台跑在这台 Mac 的 holder 里）。
struct CodeTabConsoles {
    let store: ConsoleProfileStore
    let runtime: ConsoleRuntime

    static var live: CodeTabConsoles { catalog ?? CodeTabConsoles(store: .shared, runtime: .shared) }

    /// 界面画廊换成假的（`UICatalog+Console`）：测试宿主和正式版共用一份偏好，不能读到用户真的控制台。App 里永远是 nil。
    static var catalog: CodeTabConsoles?

    /// 控制台自己用过的 Claude Code 会话：历史列表里藏掉，不和侧栏顶上的控制台重复（`AgentHistoryModel.hiddenSessionIDs`）。
    var sessionIDs: Set<String> {
        Set(store.profiles.flatMap { runtime.hub(for: $0.id)?.sessionIDs ?? [] })
    }
}

/// 侧栏顶上「控制台」那一组（有控制台才出）：组名，下面一个控制台一行（状态点、名字、状态）。点一行右边换成它的聊天，
/// 右键编辑 / 删除。新建在「＋」起始页与「≡」菜单里（`CodeTabModel.newConsole`）。
struct ConsoleCodeSidebarSection: View {
    let consoles: CodeTabConsoles
    let code: CodeTabModel
    @State private var deleting: ConsoleProfile?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("控制台")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(UD.text3)
                .padding(.leading, 10)
                .frame(height: 24, alignment: .center)
            ForEach(consoles.store.profiles) { profile in
                let isSelected = code.detail == .console(profile.id)
                // 按钮而不是点按手势：读屏、全键盘操作才按得到。
                Button { code.selectConsole(profile.id) } label: {
                    ConsoleSidebarRow(profile: profile, state: consoles.runtime.state(for: profile.id),
                                      hub: consoles.runtime.hub(for: profile.id), isSelected: isSelected)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.udPlain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .contextMenu {
                    Button("编辑控制台…") { code.consoleEditor = profile }
                    Divider()
                    Button("删除控制台…", role: .destructive) { deleting = profile }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1).padding(.horizontal, 10) }
        .consoleDeleteConfirmation(profile: $deleting) { profile in
            consoles.runtime.remove(profile.id)
            code.consoleRemoved(profile.id)
        }
    }
}

extension View {
    /// 删除控制台前问一句（侧栏右键与右边「⋯」共用）。
    func consoleDeleteConfirmation(profile: Binding<ConsoleProfile?>,
                                   onDelete: @escaping (ConsoleProfile) -> Void) -> some View {
        confirmationDialog(String(localized: "删除控制台「\(profile.wrappedValue?.name ?? "")」？"),
                           item: profile) { target in
            Button("删除", role: .destructive) { onDelete(target) }
        } message: { _ in
            Text("会结束里面的 Claude，并删掉这个控制台的聊天记录。项目目录里的文件不受影响。")
        }
    }
}

private struct ConsoleSidebarRow: View {
    let profile: ConsoleProfile
    let state: ConsoleRuntime.State
    let hub: ConsoleChatHub?
    let isSelected: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(ConsoleStatePresentation.color(state, connected: hub?.isBridgeConnected == true))
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(profile.name).font(UD.body).foregroundStyle(UD.text).lineLimit(1)
                Text(ConsoleStatePresentation.title(state, connected: hub?.isBridgeConnected == true))
                    .font(UD.caption).foregroundStyle(UD.text3).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        // 同历史列表的行：选中是中性的灰（`AgentHistoryRowBackground.selected`），不用跟着强调色的 `rowSelected`。
        .background(isSelected ? AgentHistoryRowBackground.selected : hovering ? UD.rowHover : Color.clear,
                    in: RoundedRectangle(cornerRadius: AgentHistoryListStyle.platform.rowRadius, style: .continuous))
        .onHover { hovering = $0 }
    }
}

/// 控制台状态在界面上的说法。
enum ConsoleStatePresentation {
    static func title(_ state: ConsoleRuntime.State, connected: Bool) -> String {
        ConsoleCopy.state(ConsoleRemote.stateName(state), connected: connected)
    }

    static func color(_ state: ConsoleRuntime.State, connected: Bool) -> Color {
        ConsoleCopy.stateTone(ConsoleRemote.stateName(state), connected: connected).color
    }

    /// 顶栏右边的操作。
    enum HeaderActions: Equatable {
        /// 一个带字的「启动」/「重新启动」按钮（没在跑、Claude 退出了、启动失败）。
        case start(restart: Bool)
        /// 只放图标的「重新启动」「停止」。`busy` = 正在启动：重新启动的位置转圈、停止灰掉。启动中也用这一排，
        /// 重新启动时（运行中 → 启动中 → 运行中）顶栏不会换掉按钮再换回来、一闪而过。
        case running(busy: Bool)
    }

    static func headerActions(_ state: ConsoleRuntime.State) -> HeaderActions {
        switch state {
        case .stopped: .start(restart: false)
        case .ended, .failed: .start(restart: true)
        case .starting: .running(busy: true)
        case .running: .running(busy: false)
        }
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

/// 一个控制台：顶栏（状态与操作）、聊天、可选的终端。在 Code 标签页右边。
struct ConsoleDetailView: View {
    let profile: ConsoleProfile
    let hub: ConsoleChatHub
    let store: ConsoleProfileStore
    let runtime: ConsoleRuntime
    /// 删掉之后（Code 标签页回到起始页）。
    let onRemoved: () -> Void
    @State private var showsTerminal = false
    @State private var editing: ConsoleProfile?
    @State private var deleting: ConsoleProfile?

    static let chatMinWidth: CGFloat = 300
    static let terminalMinWidth: CGFloat = 300

    private var state: ConsoleRuntime.State { runtime.state(for: profile.id) }
    private var isRunning: Bool { state == .running || state == .starting }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(UD.border).frame(height: 1)
            GeometryReader { proxy in
                // 摆不下聊天 + 终端（Code 标签页右边可能很窄）：只显示一个，终端打开时是终端，顶栏的按钮切回聊天。
                // 不硬塞进 HSplitView：两边的最小宽度加起来比可用宽度大时整块会比右边宽，两头被裁掉。
                let fits = proxy.size.width >= Self.chatMinWidth + 1 + Self.terminalMinWidth
                if showsTerminal && fits {
                    HSplitView {
                        chat.frame(minWidth: Self.chatMinWidth)
                        terminal.frame(minWidth: Self.terminalMinWidth)
                    }
                } else if showsTerminal {
                    terminal
                } else {
                    chat
                }
            }
        }
        // 正看着它：它的新消息不发系统通知（`ConsoleNotifier`）。
        .onAppear { ConsoleNotifier.shared.setVisible(profile.id, true) }
        .onDisappear { ConsoleNotifier.shared.setVisible(profile.id, false) }
        .onChange(of: state, initial: true) { _, now in
            // 刚启动、Claude 还没连上聊天时把终端打开：第一次加载开发中的 channel 要在终端里确认。
            if now == .starting || (now == .running && !hub.isBridgeConnected) { showsTerminal = true }
        }
        .sheet(item: $editing) { profile in
            ConsoleProfileEditor(profile: profile, isNew: false) { saved in store.upsert(saved) }
        }
        .consoleDeleteConfirmation(profile: $deleting) { profile in
            runtime.remove(profile.id)
            onRemoved()
        }
    }

    private var chat: some View {
        ConsoleChatView(hub: hub, isRunning: isRunning, onShowTerminal: { showsTerminal = true },
                        onRestart: { Task { await runtime.restart(profile.id) } }, directory: profile.directory)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Circle().fill(ConsoleStatePresentation.color(state, connected: hub.isBridgeConnected)).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(profile.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(UD.text)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(ConsoleStatePresentation.title(state, connected: hub.isBridgeConnected))
                    Text(verbatim: "·")
                    Text(verbatim: RemoteLocalWorkspaces.displayPath(profile.directory, home: LocalShellWorkspaces.home))
                        .lineLimit(1).truncationMode(.middle)
                }
                .font(.system(size: 11)).foregroundStyle(UD.text3)
                if case .failed(let message) = state {
                    Text(message).font(UD.caption).foregroundStyle(UD.danger).textSelection(.enabled).lineLimit(3)
                }
            }
            Spacer(minLength: 8)
            switch ConsoleStatePresentation.headerActions(state) {
            case .start(let restart):
                UDButton(title: restart ? String(localized: "重新启动") : String(localized: "启动"),
                         systemImage: "play.fill", height: 26) {
                    Task { await runtime.start(profile.id) }
                }
            case .running(let busy):
                // 跑着时这两个是次要操作，和右边的终端开关、「⋯」一样只放图标，名字在悬停提示里。启动中同一排：
                // 重新启动的位置转圈，停止先灰掉（起到一半停不干净）。
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 26, height: 26)
                        .help(String(localized: "正在启动…"))
                        .accessibilityLabel(Text("正在启动…"))
                } else {
                    iconButton("arrow.clockwise", help: String(localized: "重新启动")) {
                        Task { await runtime.restart(profile.id) }
                    }
                }
                iconButton("stop.fill", help: String(localized: "停止")) { runtime.stop(profile.id) }
                    .disabled(busy)
            }
            iconButton(showsTerminal ? "terminal.fill" : "terminal",
                       help: showsTerminal ? String(localized: "隐藏终端") : String(localized: "显示终端")) {
                showsTerminal.toggle()
            }
            // uAppKit 的浮层菜单（`UDDropdown` + `UDMenu`），不用系统菜单。
            UDDropdown(anchor: .trailing) { _ in
                Image(systemName: "ellipsis")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                    .iconButtonHover(cornerRadius: 6)
            } content: {
                UDMenu(width: 168, maxHeight: nil, items: [
                    UDMenuItem(label: String(localized: "编辑控制台…")) { editing = profile },
                    UDMenuItem(label: String(localized: "清空聊天记录")) { hub.clearHistory() },
                    .divider(),
                    UDMenuItem(label: String(localized: "删除控制台…"), danger: true) { deleting = profile },
                ])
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

    @ViewBuilder private var terminal: some View {
        if let instance = runtime.instance(for: profile.id) {
            RemoteControlledTerminal(session: instance.pane.session)
                .background(UD.termBg)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "terminal").font(.system(size: 26)).foregroundStyle(UD.text4)
                Text("控制台未运行").font(UD.body).foregroundStyle(UD.text3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(UD.termBg)
        }
    }
}

/// 新建 / 编辑控制台。同 App 里别的编辑面板（端口转发、主机）：标题一行，下面字段一个一个往下排（名字在上、输入框在下），
/// 底部一行操作。只有工作目录是必填的；错误只在填了不合规矩的东西时出现，空着就是「创建」按钮灰着。
struct ConsoleProfileEditor: View {
    @State private var profile: ConsoleProfile
    let isNew: Bool
    let onSave: (ConsoleProfile) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var model: String

    init(profile: ConsoleProfile, isNew: Bool, onSave: @escaping (ConsoleProfile) -> Void) {
        _profile = State(initialValue: profile)
        _model = State(initialValue: profile.model ?? "")
        self.isNew = isNew
        self.onSave = onSave
    }

    private var candidate: ConsoleProfile {
        var saved = profile
        saved.directory = profile.directory.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.model = model.trimmingCharacters(in: .whitespaces).isEmpty ? nil : model.trimmingCharacters(in: .whitespaces)
        if saved.name.trimmingCharacters(in: .whitespaces).isEmpty {
            saved.name = ConsoleProfile.defaultName(for: saved.directory)
        }
        return saved
    }

    /// 拼不出启动命令的原因（按字段归位）；目录空着不算错，只是不能创建。
    private static func failure(of candidate: ConsoleProfile) -> ConsoleLaunchCommand.Failure? {
        guard !candidate.directory.isEmpty else { return nil }
        if case .failure(let failure) = ConsoleLaunchCommand.make(profile: candidate, mcpConfigPath: "/tmp/mcp.json") {
            return failure
        }
        return nil
    }

    var body: some View {
        // 每次重画只拼一次（字段的错误、底部按钮都看它）。
        let candidate = candidate
        let failure = Self.failure(of: candidate)
        VStack(spacing: 0) {
            header
            Rectangle().fill(UD.border).frame(height: 1)
            fields(failure: failure)
            Rectangle().fill(UD.border).frame(height: 1)
            footer(candidate: candidate, canSave: !candidate.directory.isEmpty && failure == nil)
        }
        .frame(width: 480)
        .background(UD.bg)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(isNew ? "新建控制台" : "编辑控制台")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(UD.text)
            Text("在一个目录里常驻一个 Claude Code，在这里和它聊天、批准它的计划。")
                .font(.system(size: 11.5))
                .foregroundStyle(UD.text3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
    }

    private func fields(failure: ConsoleLaunchCommand.Failure?) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            FormField(label: String(localized: "工作目录")) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        UDTextField(placeholder: "/Users/…", text: $profile.directory,
                                    errorMessage: failure == .directory ? failure?.message : nil, monospaced: true)
                        UDButton(title: String(localized: "选择…"), style: .secondary, action: chooseDirectory)
                    }
                    if failure != .directory {
                        hint(String(localized: "Claude Code 在这里运行，项目的 CLAUDE.md 与技能从这里读。"), isError: false)
                    }
                }
            }
            FormField(label: String(localized: "名称")) {
                UDTextField(placeholder: ConsoleProfile.defaultName(for: profile.directory).isEmpty
                                ? String(localized: "默认用目录名") : ConsoleProfile.defaultName(for: profile.directory),
                            text: $profile.name)
            }
            FormField(label: String(localized: "开场白")) {
                VStack(alignment: .leading, spacing: 6) {
                    UDTextField(placeholder: "/triage", text: $profile.startPrompt,
                                errorMessage: failure == .startPrompt ? failure?.message : nil, monospaced: true)
                    if failure != .startPrompt {
                        hint(String(localized: "启动后作为第一句话交给 Claude，通常是一个技能。可以空着。"), isError: false)
                    }
                }
            }
            FormField(label: String(localized: "模型（可选）")) {
                UDTextField(placeholder: String(localized: "默认", comment: "新建控制台：模型留空时用 Claude Code 自己的缺省"),
                            text: $model, errorMessage: failure == .model ? failure?.message : nil)
            }
            if let failure, ![.directory, .startPrompt, .model].contains(failure) {
                hint(failure.message, isError: true)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
    }

    private func footer(candidate: ConsoleProfile, canSave: Bool) -> some View {
        HStack(spacing: 10) {
            Label("第一次启动时，终端里要确认加载开发中的 channel", systemImage: "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(UD.text3)
                .lineLimit(2)
            Spacer(minLength: 8)
            UDButton(title: String(localized: "取消"), style: .secondary) { dismiss() }
                .keyboardShortcut(.cancelAction)
            UDButton(title: isNew ? String(localized: "创建") : String(localized: "保存")) {
                onSave(candidate)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!canSave)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    @ViewBuilder private func hint(_ text: String?, isError: Bool) -> some View {
        if let text {
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(isError ? UD.danger : UD.text3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            profile.directory = url.path
        }
    }
}
