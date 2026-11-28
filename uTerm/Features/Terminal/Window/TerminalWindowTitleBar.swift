import SwiftUI
import UDesignKit
import UPaneGroups

/// 终端窗口的标题栏：红绿灯右边一条标签条（SSH、本机、配对的 Mac 的标签混排），后面是「＋」，右端是 `trailing`
///（端口转发、Agent 跟着当前 SSH 标签走，文件、屏幕跟着当前 Mac 的标签走，分屏）。
///
/// 「＋」点一下和当前标签同一种（同一台主机 / 本机 shell / 同一台 Mac），按住出菜单：本机终端（主目录、最近的工作区）、
/// Code 标签页、全部主机、配对的 Mac。
struct TerminalWindowTitleBar<Trailing: View>: View {
    let model: TerminalWindowModel
    let windowID: UUID
    let profiles: [ServerProfile]
    let newTab: () -> Void
    let openServer: (UUID) -> Void
    let openCodeTab: () -> Void
    /// 「移到新窗口」、拖出窗口外松手：把标签拖出成新窗口（`TerminalTabHub`）。
    let tearOff: (_ tabID: UUID, _ screenPoint: NSPoint?) -> Void
    /// 「＋」菜单里列的配对的 Mac。
    var pairedMacs: [RemoteMacDirectory.Mac] = []
    var openMac: (String) -> Void = { _ in }
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        let byID = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        TerminalWindowTabBar(
            windowID: windowID,
            strip: model.strip,
            descriptor: { Self.descriptor($0, model: model, profiles: byID) },
            onRequestCloseTab: { model.requestCloseTab($0) },
            onReceiveTab: { tabID, slot in TerminalTabHub.shared.moveTab(tabID, into: model, at: slot) },
            onDragEnded: { tabID, point, accepted in
                // 没有落点接住（松在窗口外、桌面上）：拖出成新窗口，同浏览器。
                if !accepted { tearOff(tabID, point) }
            },
            newTab: { newTabMenu },
            trailing: trailing,
            tabMenu: { tabID in
                let moveOut: (() -> Void)? = model.strip.order.count > 1 ? { tearOff(tabID, nil) } : nil
                switch model.kind(of: tabID) {
                case .ssh:
                    SSHTerminalTabMenu(workspace: model.ssh, windowTabID: tabID, profiles: byID, onMoveToNewWindow: moveOut)
                case .local:
                    LocalShellTabMenu(model: model.local, windowTabID: tabID, onMoveToNewWindow: moveOut)
                case .remote(let macID):
                    if let remote = model.remote(macID) {
                        RemoteMacTabMenu(model: remote, macID: macID, windowTabID: tabID, onMoveToNewWindow: moveOut)
                    }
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
        if case .remote(let macID)? = model.kind(of: id), let remote = model.remote(macID),
           let descriptor = remote.tabs.stripDescriptor(id, pane: { RemoteMacTabs.descriptor(for: $0.payload, model: remote) }) {
            return descriptor
        }
        guard let local = model.local.tabs.stripDescriptor(id, pane: { LocalShellTerminalArea.descriptor(for: $0.payload) })
        else { return UPaneTabDescriptor(title: "") }
        guard case .none = local.icon, !model.ssh.terminalTabs.isEmpty,
              model.local.tabs.tab(id)?.groups.activeTab?.payload.isTerminal == true else { return local }
        return UPaneTabDescriptor(title: local.title, icon: .system("laptopcomputer"), accentColor: local.accentColor,
                                  leadingDot: local.leadingDot, isDirty: local.isDirty, help: local.help)
    }

    private var newTabMenu: some View {
        TerminalNewTabMenu(model: model, profiles: profiles, pairedMacs: pairedMacs, newTab: newTab,
                           openServer: openServer, openCodeTab: openCodeTab, openMac: openMac)
    }
}

/// 标题栏的「＋」：点一下 = 和当前标签同一台机器开新标签，按住出菜单（本机目录、Code 标签页、主机、配对的 Mac）。
private struct TerminalNewTabMenu: View {
    let model: TerminalWindowModel
    let profiles: [ServerProfile]
    let pairedMacs: [RemoteMacDirectory.Mac]
    let newTab: () -> Void
    let openServer: (UUID) -> Void
    let openCodeTab: () -> Void
    let openMac: (String) -> Void
    /// 菜单里列的本机目录。查目录在不在要碰文件系统，放在主线程外、只在候选变了时重查，不在 body 里查。
    @State private var directories: [String] = []

    var body: some View {
        let open = LocalShellWindowRouter.shared.openDirectories
        let recent = LocalShellWorkspaces.shared.recent
        Menu {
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
            if !pairedMacs.isEmpty {
                Section("配对的 Mac") {
                    ForEach(pairedMacs) { mac in
                        Button(mac.name) { openMac(mac.id) }
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
        } primaryAction: {
            newTab()
        }
        .terminalNewTabMenuStyle(help: "新建标签页（⌘T）· 按住选择主机或本机终端")
        .task(id: open + recent) {
            let listed = await LocalShellWorkspaces.shared.listOffMain(open: open)
            guard !Task.isCancelled else { return }
            directories = listed
        }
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
    var onMoveToNewWindow: (() -> Void)? = nil

    var body: some View {
        if let pane = model.tabs.tab(windowTabID)?.groups.activeTab?.payload {
            TerminalTabContextMenu(
                title: pane.isTerminal ? pane.session.shellTitle ?? pane.defaultTitle : pane.defaultTitle,
                directory: pane.isTerminal ? pane.workingDirectory : nil,
                onOpenClaudeHistory: pane.isTerminal ? { model.showCodeTab(for: pane) } : nil,
                onMoveToNewWindow: onMoveToNewWindow,
                onClose: { model.requestCloseTab(windowTabID) })
        }
    }
}
