import SwiftUI
import UDesignKit

/// 配对的 Mac 上的控制台（Mac 上常驻的 Claude Code，见 `docs/console-runtime.md`）：Code 标签页列表最顶上一组，
/// 点一个在详情里看聊天、发消息、批计划卡片、答权限、起停（`MobileConsoleView`）。数据是 Mac 推来的列表
/// （`RemoteMacClient.consoles`）和按版本号增量同步的聊天（共享的 `ConsoleRemoteChat`）。直连主机的标签页没有控制台。
extension ClaudeHistoryTab {
    /// 列表里的控制台：配对的 Mac 认得 `consoles` 才有（Mac 上没打开「允许打开本机终端」时 Mac 给的是空的）。
    var consoles: [RemoteConsoleInfo] {
        guard let remoteMac, remoteMac.supportsConsoles else { return [] }
        return remoteMac.consoles ?? []
    }

    /// 控制台自己用过的 Claude Code 会话：历史列表里藏掉，不和顶上的控制台重复（同 Mac 的 Code 标签页）。
    var consoleSessionIDs: Set<String> { consoles.sessionIDs }

    /// 详情看着的那个控制台此刻的信息；Mac 上删掉了、或者连接断了之后列表还没回来时为 nil。
    var selectedConsole: RemoteConsoleInfo? {
        guard let id = selectedConsoleID else { return nil }
        return consoles.first { $0.id == id }
    }

    /// 列表里点了一个控制台：详情换成它（不再看记录、跑着的会话）。
    func selectConsole(_ id: UUID) {
        restoredSelection = nil
        runs.focus(nil)
        connection.history?.select(nil)
        selectedConsoleID = id
    }

    /// 窄屏左上角返回列表。
    func closeConsole() {
        selectedConsoleID = nil
    }

    /// 那个控制台的聊天（第一次看时建，之后留着：切回来不重取）。
    func consoleChat(_ id: UUID) -> ConsoleRemoteChat? {
        if let chat = consoleChats[id] { return chat }
        guard let remoteMac else { return nil }
        let chat = ConsoleRemoteChat(consoleID: id, client: remoteMac)
        consoleChats[id] = chat
        return chat
    }
}

/// 列表最顶上「控制台」那一组：一个控制台一行，行上是状态与等着你处理的个数。没有控制台时不出。
struct CodeConsoleListSection: View {
    let tab: ClaudeHistoryTab

    var body: some View {
        let consoles = tab.consoles
        if !consoles.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("控制台", comment: "Code 标签页列表：控制台那一组的标题")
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

private struct CodeConsoleRow: View {
    let info: RemoteConsoleInfo
    let selected: Bool

    var body: some View {
        let style = AgentHistoryListStyle.platform
        let state = RemoteConsoleState(rawValue: info.state) ?? .stopped
        let stateText = ConsoleCopy.state(state, connected: info.connected)
        HStack(spacing: 10) {
            Circle().fill(ConsoleCopy.stateTone(state, connected: info.connected).mColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: info.name)
                    .font(M.sans(15, weight: .medium)).foregroundStyle(M.text)
                    .lineLimit(1)
                Text(stateText)
                    .font(M.sans(12.5)).foregroundStyle(M.text3)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if info.waiting > 0 {
                Text(verbatim: "\(info.waiting)")
                    .font(M.sans(11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .frame(minWidth: 20, minHeight: 20)
                    .background { Capsule().fill(M.warning) }
            }
        }
        .padding(style.rowPadding)
        .frame(minHeight: style.rowMinHeight)
        .modifier(AgentHistoryRowBackground(isSelected: selected))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: info.name))
        .accessibilityValue(Text(info.waiting > 0
            ? String(localized: "\(stateText)，\(info.waiting) 项等你处理", comment: "控制台列表一行的读屏：状态与待处理个数")
            : stateText))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

extension ConsoleCopy.Tone {
    var mColor: Color {
        switch self {
        case .accent: M.accent
        case .success: M.success
        case .warning: M.warning
        case .danger: M.danger
        case .neutral: M.text2
        case .secondary: M.text3
        case .muted: M.text4
        }
    }
}
