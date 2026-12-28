import SwiftUI
import UDesignKit
import UPaneGroups

/// 终端窗口的标题栏：红绿灯右边一条标签条（SSH、本机、配对的 Mac 的标签混排），后面是「＋」，右端是 `trailing`
///（端口转发、Agent 跟着当前 SSH 标签走，文件、屏幕跟着当前 Mac 的标签走，分屏）。
///
/// 「＋」点一下出菜单（`TerminalNewTabMenu`）；⌘T 是和当前标签同一种（同一台主机 / 本机 shell / 同一台 Mac）。
struct TerminalWindowTitleBar<Trailing: View>: View {
    let model: TerminalWindowModel
    let windowID: UUID
    let profiles: [ServerProfile]
    let openServer: (UUID) -> Void
    let openTolo: () -> Void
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

    /// 一个标签的样子：SSH 的取 `TerminalArea.descriptor`，本机的取
    /// `LocalShellTerminalArea.descriptor`。窗口里两种都有时，本机终端标签带一个电脑图标，一眼分得清。
    static func descriptor(_ id: UUID, model: TerminalWindowModel,
                           profiles: [UUID: ServerProfile]) -> UPaneTabDescriptor {
        if let ssh = model.ssh.terminalTabs.stripDescriptor(id, pane: {
            TerminalArea.descriptor(for: $0, profiles: profiles)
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
        TerminalNewTabMenu(model: model, profiles: profiles, pairedMacs: pairedMacs,
                           openServer: openServer, openTolo: openTolo, openMac: openMac)
    }
}

/// 标题栏的「＋」：点一下出菜单（⌘T 仍是和当前标签同一台机器开新标签）。
///
/// 菜单从上到下：本机终端、最近的工作区（子菜单）、Code（开当前标签那台主机的 Code 窗口）；主机（多了按分组收进子菜单，见
/// `TerminalNewTabMenuLayout`）；配对的 Mac。
private struct TerminalNewTabMenu: View {
    let model: TerminalWindowModel
    let profiles: [ServerProfile]
    let pairedMacs: [RemoteMacDirectory.Mac]
    let openServer: (UUID) -> Void
    let openTolo: () -> Void
    let openMac: (String) -> Void
    /// 菜单里列的本机目录。查目录在不在要碰文件系统，放在主线程外、只在候选变了时重查，不在 body 里查。
    @State private var directories: [String] = []

    var body: some View {
        let open = LocalShellWindowRouter.shared.openDirectories
        let recent = LocalShellWorkspaces.shared.recent
        let layout = TerminalNewTabMenuLayout(hosts: profiles.map(TerminalNewTabMenuLayout.Host.init))
        let byID = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        Menu {
            Button { model.local.addTab() } label: {
                Label("本机终端", systemImage: "laptopcomputer")
            }
            if !directories.isEmpty {
                Menu {
                    ForEach(directories, id: \.self) { directory in
                        Button(RemoteLocalWorkspaces.displayPath(directory, home: LocalShellWorkspaces.home)) {
                            model.local.addTab(directory: directory)
                        }
                    }
                } label: {
                    Label("最近的工作区", systemImage: "clock")
                }
            }
            if ToloEntry.isOffered {
                Button(action: openTolo) {
                    Label(ToloEntry.title, systemImage: ToloEntry.icon)
                }
            }
            if !layout.topLevel.isEmpty || !layout.groups.isEmpty {
                Section("主机") {
                    ForEach(layout.topLevel, id: \.self) { id in
                        if let profile = byID[id] { hostButton(profile) }
                    }
                    ForEach(layout.groups, id: \.name) { group in
                        Menu {
                            ForEach(group.hostIDs, id: \.self) { id in
                                if let profile = byID[id] { hostButton(profile) }
                            }
                        } label: {
                            Label(group.name ?? String(localized: "未分组"), systemImage: "folder")
                        }
                    }
                }
            }
            if !pairedMacs.isEmpty {
                Section("配对的 Mac") {
                    ForEach(pairedMacs) { mac in
                        Button { openMac(mac.id) } label: {
                            Label(mac.name, systemImage: "desktopcomputer")
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
        }
        .terminalNewTabMenuStyle(help: "新建标签页")
        .task(id: open + recent) {
            let listed = await LocalShellWorkspaces.shared.listOffMain(open: open)
            guard !Task.isCancelled else { return }
            directories = listed
        }
    }

    private func hostButton(_ profile: ServerProfile) -> some View {
        Button { openServer(profile.id) } label: {
            Label(profile.name, systemImage: profile.isPinned ? "pin" : "server.rack")
        }
    }
}

/// 本机终端标签的右键菜单：拷贝标题、拷贝当前目录、在 Tolo 中打开（shell 标签）、关闭标签页。
struct LocalShellTabMenu: View {
    let model: LocalShellWindowModel
    let windowTabID: UUID
    var onMoveToNewWindow: (() -> Void)? = nil

    var body: some View {
        if let pane = model.tabs.tab(windowTabID)?.groups.activeTab?.payload {
            TerminalTabContextMenu(
                title: pane.isTerminal ? pane.session.shellTitle ?? pane.defaultTitle : pane.defaultTitle,
                directory: pane.isTerminal ? pane.workingDirectory : nil,
                onOpenTolo: pane.isTerminal && ToloEntry.isOffered ? {
                    ToloEntry.open(directory: LocalShellWindowModel.projectDirectory(pane))
                } : nil,
                onMoveToNewWindow: onMoveToNewWindow,
                onClose: { model.requestCloseTab(windowTabID) })
        }
    }
}
