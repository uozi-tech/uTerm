import SwiftUI
import UDesignKit
import UPaneGroups

/// 终端窗口的标题栏：红绿灯右边一条标签条（SSH 与本机标签混排），后面是「＋」，右端是 `trailing`
///（端口转发、Agent 跟着当前 SSH 标签走，分屏）。
///
/// 「＋」点一下和当前标签同一种（同一台主机 / 本机 shell），按住出菜单：本机终端（主目录、最近的工作区）、
/// Code 标签页、全部主机。
struct TerminalWindowTitleBar<Trailing: View>: View {
    let model: TerminalWindowModel
    let windowID: UUID
    let profiles: [ServerProfile]
    let newTab: () -> Void
    let openServer: (UUID) -> Void
    let openCodeTab: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        let byID = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        TerminalWindowTabBar(
            windowID: windowID,
            strip: model.strip,
            descriptor: { Self.descriptor($0, model: model, profiles: byID) },
            onRequestCloseTab: { model.requestCloseTab($0) },
            newTab: { newTabMenu },
            trailing: trailing,
            tabMenu: { tabID in
                switch model.kind(of: tabID) {
                case .ssh: SSHTerminalTabMenu(workspace: model.ssh, windowTabID: tabID, profiles: byID)
                case .local: LocalShellTabMenu(model: model.local, windowTabID: tabID)
                case nil: EmptyView()
                }
            })
    }

    /// 一个标签的样子：SSH 的取 `TerminalArea.descriptor`（Code 标签页带主机名，窗口里可能有几台），本机的取
    /// `LocalShellTerminalArea.descriptor`。窗口里两种都有时，本机终端标签带一个电脑图标，一眼分得清。
    static func descriptor(_ id: UUID, model: TerminalWindowModel,
                           profiles: [UUID: ServerProfile]) -> UPaneTabDescriptor {
        if let ssh = model.ssh.terminalTabs.stripDescriptor(id, pane: {
            TerminalArea.descriptor(for: $0, profiles: profiles, showsHost: true)
        }) {
            return ssh
        }
        guard let local = model.local.tabs.stripDescriptor(id, pane: { LocalShellTerminalArea.descriptor(for: $0.payload) })
        else { return UPaneTabDescriptor(title: "") }
        guard case .none = local.icon, !model.ssh.terminalTabs.isEmpty,
              model.local.tabs.tab(id)?.groups.activeTab?.payload.isTerminal == true else { return local }
        return UPaneTabDescriptor(title: local.title, icon: .system("laptopcomputer"), accentColor: local.accentColor,
                                  leadingDot: local.leadingDot, isDirty: local.isDirty, help: local.help)
    }

    private var newTabMenu: some View {
        let directories = LocalShellWorkspaces.shared.list(open: LocalShellWindowRouter.shared.openDirectories)
        return Menu {
            Section("本机") {
                Button("主目录") { model.local.addTab() }
                ForEach(directories, id: \.self) { directory in
                    Button(RemoteLocalWorkspaces.displayPath(directory, home: LocalShellWorkspaces.home)) {
                        model.local.addTab(directory: directory)
                    }
                }
            }
            Button(action: openCodeTab) {
                Label(CodeTabButton.title, systemImage: CodeTabButton.icon)
            }
            Section("在新标签页中打开") {
                ForEach(hostChoices) { profile in
                    Button(profile.name) { openServer(profile.id) }
                }
            }
        } label: {
            Image(systemName: "plus")
        } primaryAction: {
            newTab()
        }
        .terminalNewTabMenuStyle(help: "新建标签页（⌘T）· 按住选择主机或本机终端")
    }

    /// 「＋」菜单里能开终端的主机：去掉「仅 SFTP」，置顶在前，其余按名称。
    private var hostChoices: [ServerProfile] {
        profiles
            .filter { !$0.sftpOnly }
            .sorted { lhs, rhs in
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }
}

/// 本机终端标签的右键菜单：拷贝标题、拷贝当前目录、历史会话…（shell 标签）、关闭标签页。
struct LocalShellTabMenu: View {
    let model: LocalShellWindowModel
    let windowTabID: UUID

    var body: some View {
        if let pane = model.tabs.tab(windowTabID)?.groups.activeTab?.payload {
            TerminalTabContextMenu(
                title: pane.isTerminal ? pane.session.shellTitle ?? pane.defaultTitle : pane.defaultTitle,
                directory: pane.isTerminal ? pane.workingDirectory : nil,
                onOpenClaudeHistory: pane.isTerminal ? { model.showCodeTab(for: pane) } : nil,
                onClose: { model.requestCloseTab(windowTabID) })
        }
    }
}
