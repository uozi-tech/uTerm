import SwiftUI
import UDesignKit

/// 配对的 Mac 上的 bot（旧版 Mac 是控制台，见 `docs/bots.md`；代码里沿用旧名）：Code 列表最顶上一组，
/// 点一个在详情里看聊天、发消息、批计划卡片、答权限、起停（`MobileConsoleView`）。数据是 Mac 推来的列表
/// （`RemoteMacClient.consoles`）和按版本号增量同步的聊天（共享的 `ConsoleRemoteChat`）。直连主机的标签页没有控制台。
extension ClaudeHistoryTab {
    /// 列表里的控制台：配对的 Mac 认得 `consoles` 才有（Mac 上没打开「允许打开本机终端」时 Mac 给的是空的）。
    var consoles: [RemoteConsoleInfo] {
        guard let remoteMac, remoteMac.supportsConsoles else { return [] }
        return remoteMac.consoles ?? []
    }

    /// 控制台自己用过的 Claude Code 会话：历史列表里藏掉，不和顶上的控制台重复（同 Mac 的 Code 窗口）。
    var consoleSessionIDs: Set<String> { consoles.sessionIDs }

    /// 详情看着的那个控制台此刻的信息；Mac 上删掉了、或者连接断了之后列表还没回来时为 nil。
    var selectedConsole: RemoteConsoleInfo? {
        guard let id = selectedConsoleID else { return nil }
        return consoles.first { $0.id == id }
    }

    /// 列表里点了一个控制台：详情换成它（不再看记录、跑着的会话）。
    func selectConsole(_ id: UUID) {
        restoredSelection = nil
        selectedChatID = nil
        connection.history?.select(nil)
        selectedConsoleID = id
    }

    /// 窄屏左上角返回列表。
    func closeConsole() {
        selectedConsoleID = nil
    }

    // MARK: 终端

    /// 看着的控制台的终端，此刻打开着、还对得上 Mac 报的那个 shell 才算。
    var shownConsoleTerminal: TermTab? {
        guard let current = consoleTerminal, current.console == selectedConsoleID,
              selectedConsole?.terminal == current.session else { return nil }
        return current.term
    }

    /// 打开看着的控制台的终端：像接管普通终端一样接入 Mac 上那个 shell（它不在会话列表里，接管全部终端时不带走）。
    /// 返回新建的终端（由界面去连，要模型容器与主机密钥的确认）；已经开着同一个就 nil。Mac 没报 shell 也是 nil。
    func openConsoleTerminal() -> TermTab? {
        guard let remoteMac, let console = selectedConsoleID, let session = selectedConsole?.terminal else { return nil }
        if let current = consoleTerminal, current.console == console, current.session == session {
            switch current.term.controller.state {
            case .disconnected, .failed: break
            case .idle, .connecting, .connected: return nil
            }
        }
        closeConsoleTerminal()
        let term = TermTab(host: remoteMac.tabHost(for: session), remote: MRemoteSource(client: remoteMac, sessionID: session))
        consoleTerminal = (console, session, term)
        return term
    }

    /// 跟着看着的控制台起来：刚启动 / 重新启动、Claude 还在终端里等确认加载开发中的 channel 时自动打开终端（不然聊天这边
    /// 一直等、看着像点了没反应）；这样打开的，Claude 连上聊天后收掉、回到聊天。返回要去连的新终端，同 `openConsoleTerminal`。
    func followConsoleStartup() -> TermTab? {
        guard let info = selectedConsole else { return nil }
        if let waiting = info.terminalAwaitingClaude {
            let userOpened = consoleTerminal?.console == selectedConsoleID && consoleTerminalOpenedForStartup == nil
            guard let term = openConsoleTerminal() else { return nil }
            if !userOpened { consoleTerminalOpenedForStartup = waiting }
            return term
        }
        if info.connected, let opened = consoleTerminalOpenedForStartup, consoleTerminal?.session == opened {
            closeConsoleTerminal()
        }
        return nil
    }

    /// 收掉控制台的终端：断开接入，Mac 上那个 shell 回到自己的尺寸，接着跑。
    func closeConsoleTerminal() {
        consoleTerminalOpenedForStartup = nil
        guard let current = consoleTerminal else { return }
        consoleTerminal = nil
        current.term.controller.resignKeyboard()
        current.term.controller.close()
        current.term.agent.dispose()
        current.term.agentTasks.cancelAll()
    }

    /// 那个控制台的聊天（第一次看时建，之后留着：切回来不重取）。
    func consoleChat(_ id: UUID) -> ConsoleRemoteChat? {
        let agent = consoles.first { $0.id == id }?.agent ?? ConsoleCopy.defaultAgent
        if let chat = consoleChats[id] {
            if chat.agentName != agent { chat.agentName = agent }
            return chat
        }
        guard let remoteMac else { return nil }
        let chat = ConsoleRemoteChat(consoleID: id, client: remoteMac)
        chat.agentName = agent
        consoleChats[id] = chat
        return chat
    }
}

/// 列表最顶上 bot 那一组：一个一行，行上是状态与等着你处理的个数。没有控制台时不出。
struct CodeConsoleListSection: View {
    let tab: ClaudeHistoryTab

    var body: some View {
        let consoles = tab.consoles
        if !consoles.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Bot", comment: "Code 列表：bot 那一组的标题；bot 是长期驻留的 Claude / Codex 会话")
                    .font(M.sans(13, weight: .semibold)).foregroundStyle(M.text3)
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
                    .padding(.bottom, 2)
                    .accessibilityAddTraits(.isHeader)
                ForEach(consoles, id: \.id) { info in
                    Button { tab.selectConsole(info.id) } label: {
                        CodeConsoleRow(info: info, selected: tab.selectedConsoleID == info.id)
                    }
                    .buttonStyle(MPressStyle())
                }
            }
            .padding(.bottom, 6)
        }
    }
}

extension RemoteConsoleInfo {
    /// 状态怎么说，从最全的到最短的（同 Mac 的 `BotCopy.idle`）。旧版 Mac 没说会不会自己运行的只写状态。
    var statusLines: [String] {
        let state = RemoteConsoleState(rawValue: state) ?? .stopped
        let plain = ConsoleCopy.state(state, connected: connected, working: working == true)
        guard state == .running, working != true else { return [plain] }
        if let background, background > 0 { return [AgentSessionText.waitingForBackground(background), plain] }
        return switch runsAlone {
        case true?: AgentSessionText.runsAlone(next: nextRunAt)
        case false?: [plain + " · " + AgentSessionText.neverRuns, plain]
        case nil: [plain]
        }
    }
}

private struct CodeConsoleRow: View {
    let info: RemoteConsoleInfo
    let selected: Bool

    var body: some View {
        let style = AgentHistoryListStyle.platform
        let state = RemoteConsoleState(rawValue: info.state) ?? .stopped
        let isWaiting = state == .running && info.working != true && info.waiting > 0
        let waiting = String(localized: "\(info.waiting) 项等你处理", comment: "Bot 一行：没批的计划、没答的权限和问题")
        let lines = isWaiting ? [waiting] : info.statusLines
        HStack(spacing: 10) {
            Circle().fill(ConsoleCopy.stateTone(state, connected: info.connected).mColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: info.name)
                    .font(M.sans(15, weight: .medium)).foregroundStyle(M.text)
                    .lineLimit(1)
                ViewThatFits(in: .horizontal) { ForEach(lines, id: \.self) { Text(verbatim: $0).lineLimit(1) } }
                    .font(M.sans(12.5)).foregroundStyle(M.text3)
            }
            Spacer(minLength: 4)
            if info.waiting > 0 {
                AttentionBadge(count: info.waiting, fontSize: 11.5)
            }
        }
        .padding(style.rowPadding)
        .frame(minHeight: style.rowMinHeight)
        .modifier(AgentHistoryRowBackground(isSelected: selected))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: info.name))
        .accessibilityValue(Text(info.waiting > 0 && !isWaiting
            ? String(localized: "\(lines[0])，\(info.waiting) 项等你处理", comment: "控制台列表一行的读屏：状态与待处理个数")
            : lines[0]))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

extension ConsoleCopy.Tone {
    var mColor: Color {
        switch self {
        case .accent: M.accentInk
        case .success: M.success
        case .warning: M.warning
        case .danger: M.danger
        case .neutral: M.text2
        case .secondary: M.text3
        case .muted: M.text4
        }
    }
}
