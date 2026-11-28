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

/// 侧栏顶上「控制台」那一组：组名带「＋」，下面一个控制台一行（状态点、名字、状态）。点一行右边换成它的聊天。
struct ConsoleCodeSidebarSection: View {
    let consoles: CodeTabConsoles
    let code: CodeTabModel
    @State private var editing: ConsoleProfile?
    @State private var deleting: ConsoleProfile?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Text("控制台")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(UD.text3)
                Spacer(minLength: 4)
                Button { editing = ConsoleProfile(name: "", directory: "") } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.udPlain)
                .iconButtonHover(cornerRadius: 5)
                .help(String(localized: "新建控制台"))
                .accessibilityLabel(Text("新建控制台"))
            }
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .frame(height: 26)
            ForEach(consoles.store.profiles) { profile in
                ConsoleSidebarRow(profile: profile, state: consoles.runtime.state(for: profile.id),
                                  hub: consoles.runtime.hub(for: profile.id),
                                  isSelected: code.detail == .console(profile.id))
                    .contentShape(Rectangle())
                    .onTapGesture { code.selectConsole(profile.id) }
                    .contextMenu {
                        Button("编辑控制台…") { editing = profile }
                        Divider()
                        Button("删除控制台…", role: .destructive) { deleting = profile }
                    }
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1).padding(.horizontal, 10) }
        .sheet(item: $editing) { profile in
            ConsoleProfileEditor(profile: profile, isNew: consoles.store.profile(profile.id) == nil) { saved in
                consoles.store.upsert(saved)
                code.selectConsole(saved.id)
            }
        }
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
                           isPresented: Binding(get: { profile.wrappedValue != nil },
                                                set: { if !$0 { profile.wrappedValue = nil } }),
                           presenting: profile.wrappedValue) { target in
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
        .background(isSelected ? UD.rowSelected : hovering ? UD.rowHover : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onHover { hovering = $0 }
    }
}

/// 控制台状态在界面上的说法。
enum ConsoleStatePresentation {
    static func title(_ state: ConsoleRuntime.State, connected: Bool) -> String {
        switch state {
        case .stopped: String(localized: "未运行", comment: "控制台状态")
        case .starting: String(localized: "正在启动…", comment: "控制台状态")
        case .running: connected ? String(localized: "运行中", comment: "控制台状态")
            : String(localized: "运行中，聊天未连上", comment: "控制台状态：Claude 在跑但桥接没连上")
        case .ended: String(localized: "Claude 已退出", comment: "控制台状态")
        case .failed: String(localized: "启动失败", comment: "控制台状态")
        }
    }

    static func color(_ state: ConsoleRuntime.State, connected: Bool) -> Color {
        switch state {
        case .running: connected ? UD.success : UD.warning
        case .starting: UD.warning
        case .failed: UD.danger
        case .stopped, .ended: UD.text4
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
                        directory: profile.directory)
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
            switch state {
            case .stopped, .ended, .failed:
                UDButton(title: state == .stopped ? String(localized: "启动") : String(localized: "重新启动"),
                         systemImage: "play.fill", height: 26) {
                    Task { await runtime.start(profile.id) }
                }
            case .starting:
                UDButton(title: String(localized: "正在启动…"), height: 26, isLoading: true) {}
                    .disabled(true)
            case .running:
                UDButton(title: String(localized: "重新启动"), style: .secondary, systemImage: "arrow.clockwise",
                         height: 26) { Task { await runtime.restart(profile.id) } }
                UDButton(title: String(localized: "停止"), style: .secondary, systemImage: "stop.fill", height: 26) {
                    runtime.stop(profile.id)
                }
            }
            Button { showsTerminal.toggle() } label: {
                Image(systemName: showsTerminal ? "terminal.fill" : "terminal")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)
            .iconButtonHover(cornerRadius: 6)
            .help(showsTerminal ? String(localized: "隐藏终端") : String(localized: "显示终端"))
            Menu {
                Button("编辑控制台…") { editing = profile }
                Button("清空聊天记录") { hub.clearHistory() }
                Divider()
                Button("删除控制台…", role: .destructive) { deleting = profile }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 26, height: 26)
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .frame(minHeight: AgentHistorySessionList.headerHeight)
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

/// 新建 / 编辑控制台。
struct ConsoleProfileEditor: View {
    @State var profile: ConsoleProfile
    let isNew: Bool
    let onSave: (ConsoleProfile) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var model = ""

    init(profile: ConsoleProfile, isNew: Bool, onSave: @escaping (ConsoleProfile) -> Void) {
        _profile = State(initialValue: profile)
        self.isNew = isNew
        self.onSave = onSave
    }

    private var validation: String? {
        if profile.directory.isEmpty { return String(localized: "请选择工作目录") }
        var candidate = profile
        candidate.model = model.isEmpty ? nil : model
        if case .failure(let failure) = ConsoleLaunchCommand.make(profile: candidate, mcpConfigPath: "/tmp/mcp.json") {
            return failure.message
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "新建控制台" : "编辑控制台").font(.headline)
            Form {
                TextField(String(localized: "名称"), text: $profile.name,
                          prompt: Text(verbatim: ConsoleProfile.defaultName(for: profile.directory)))
                HStack {
                    TextField(String(localized: "工作目录"), text: $profile.directory, prompt: Text(verbatim: "/Users/…"))
                    Button("选择…", action: chooseDirectory)
                }
                TextField(String(localized: "开场白"), text: $profile.startPrompt,
                          prompt: Text(verbatim: "/triage"))
                TextField(String(localized: "模型（可选）"), text: $model, prompt: Text(verbatim: "opus"))
            }
            .formStyle(.grouped)
            Text("启动后 Claude Code 会在这个目录里运行，并把开场白当作第一句话（通常是一个技能，例如控制台工作流）。第一次启动时终端里会问是否加载开发中的 channel，需要你在终端里确认。")
                .font(UD.caption).foregroundStyle(UD.text3).fixedSize(horizontal: false, vertical: true)
            if let validation {
                Text(validation).font(UD.caption).foregroundStyle(UD.danger)
            }
            HStack {
                Spacer()
                UDButton(title: String(localized: "取消"), style: .secondary) { dismiss() }
                UDButton(title: isNew ? String(localized: "创建") : String(localized: "保存")) {
                    var saved = profile
                    saved.model = model.isEmpty ? nil : model
                    if saved.name.trimmingCharacters(in: .whitespaces).isEmpty {
                        saved.name = ConsoleProfile.defaultName(for: saved.directory)
                    }
                    onSave(saved)
                    dismiss()
                }
                .disabled(validation != nil)
            }
        }
        .padding(18)
        .frame(width: 520)
        .onAppear { model = profile.model ?? "" }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            profile.directory = url.path
            if profile.name.isEmpty { profile.name = ConsoleProfile.defaultName(for: url.path) }
        }
    }
}
