import PhotosUI
import SwiftData
import SwiftUI
import UDesignKit
import UIKit
import UniformTypeIdentifiers

/// Code 详情里的一个控制台（配对的 Mac 上常驻的 Claude Code）：顶栏（返回、名字与状态、起停）、聊天、输入区。
/// 聊天里的计划卡片能批准 / 跳过 / 写自己的想法（「其他」），权限确认能允许 / 拒绝，同 Mac 的控制台；都经远控链路交给 Mac 办，
/// 状态以 Mac 推回来的为准（`ConsoleRemoteChat`）。顶栏的「终端」接入 Mac 上那个 shell（同接管普通终端），换掉聊天显示；
/// Mac 没报 shell（没在跑、旧版本）时没有这个开关。
struct MobileConsoleView: View {
    let tab: ClaudeHistoryTab
    let consoleID: UUID
    let chat: ConsoleRemoteChat
    let showsBack: Bool
    /// 露着、标签在前台：才跟 Mac 同步、才算「在看」（不发这个控制台的通知）。
    let isActive: Bool
    /// 聚焦格的前台（分屏时只有这一格的终端弹键盘）。
    var isFocused = true
    /// 用户点了终端（分屏时据此把焦点切到它所在的格）。
    var onInteract: (() -> Void)? = nil

    @Environment(\.codeExpandList) private var expandList
    @Environment(\.modelContext) private var context
    /// 可选：画廊、版式用例里单独挂这一页时没有（同 `ClaudeHistorySessionBody`），那时开不了终端。
    @Environment(HostKeyChallengeRelay.self) private var relay: HostKeyChallengeRelay?
    @Environment(\.scenePhase) private var scenePhase
    @State private var composerFocused = false
    @State private var background = AgentProcessState()
    /// 要跳到的那张权限卡（请求的编号）。
    @State private var jumpsTo: String?
    /// 这一屏底边的安全区（Home 指示条那一截；弹键盘时是键盘的高度）。输入框按它摆（`MobileConsoleComposerDock`）。
    @State private var bottomSafeArea: CGFloat = 0

    private var info: RemoteConsoleInfo? { tab.selectedConsole }
    private var state: RemoteConsoleState { info.flatMap { RemoteConsoleState(rawValue: $0.state) } ?? .stopped }
    private var isRunning: Bool { state == .running || state == .starting }

    /// 输入框底边（键盘没弹出时）离安全区下沿的距离：和 iOS 26 浮在底部的标签栏、信息的输入栏同一个位置，底边离屏幕底
    /// `max(安全区 − 13, 8)`，压进 Home 指示条那一截、但离指示条还有一段（竖屏 34 → 21，横屏 Duo 实测 38 → 25）。
    /// 原来是安全区再往上 8，横屏时离底边 46pt，显得太靠上（2026-11-29 用户报）。没有安全区（老机型、iPad 带键盘）照旧 8。
    /// 弹键盘时安全区是键盘，不压进去（`MobileConsoleComposerDock` 看键盘给 8）。
    nonisolated static func composerBottomPadding(safeArea: CGFloat) -> CGFloat {
        guard safeArea > 0 else { return 8 }
        return max(safeArea - 13, 8) - safeArea
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { composerFocused = false }, isEnabled: composerFocused)
            if let info, let terminal = tab.shownConsoleTerminal {
                TerminalSessionBody(tab: terminal, isActive: isActive, isFocused: isFocused && isActive,
                                    onInteract: onInteract,
                                    onClose: { tab.closeConsoleTerminal() },
                                    offersReconnect: info.terminal != nil,
                                    onRetry: { openTerminal() })
                    .id(terminal.id)
            } else if let info {
                banner(info)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { composerFocused = false }, isEnabled: composerFocused)
                MobileConsoleTranscript(chat: chat, jumpsTo: $jumpsTo)
                    .simultaneousGesture(TapGesture().onEnded { composerFocused = false }, isEnabled: composerFocused)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        VStack(spacing: 4) {
                            AgentBackgroundBar(runs: (info.runs ?? []).map(\.agentRun), state: background)
                                .environment(\.agentRunActions, AgentRunActions(reveal: { jumpsTo = $0 }))
                                .background(M.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .padding(.horizontal, 10)
                            MobileConsoleComposer(chat: chat, focused: $composerFocused, menus: AnyView(MobileBotTurnMenus(tab: tab, chat: chat, info: info)))
                                .padding(.horizontal, 10)
                                .modifier(MobileConsoleComposerDock(bottomSafeArea: bottomSafeArea))
                        }
                    }
            } else {
                AgentHistoryStateView(icon: .warning,
                                      title: String(localized: "这个 bot 不在了", comment: "iOS：看着的 bot 在 Mac 上删掉了，或者连接断了"),
                                      detail: String(localized: "Mac 上删掉了它，或者和 Mac 的连接断了。", comment: "iOS 控制台"))
            }
        }
        // 同旁边的列表、右边状态栏那一列一个底色。
        .background(M.surface)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomSafeArea = $0 }
        .onChange(of: isActive) { _, active in
            if !active { composerFocused = false }
        }
        // Mac 推来的版本号变了就去取变了的（只在露着时取；回来时补一次）。
        .onChange(of: isActive && scenePhase == .active ? info?.revision : nil, initial: true) { _, revision in
            guard let revision else { return }
            chat.listed(revision: revision)
        }
        .onChange(of: isActive && scenePhase == .active, initial: true) { _, visible in
            MobileConsoleNotifier.shared.setVisible(consoleID, visible)
        }
        .onDisappear { MobileConsoleNotifier.shared.setVisible(consoleID, false) }
        .onChange(of: startupKey, initial: true) { _, key in
            guard key != nil else { return }
            connect(tab.followConsoleStartup())
        }
        // Mac 那边换了 shell（重新启动）：开着终端就接新的；shell 没了（停止）就收掉，回到聊天。
        .onChange(of: info?.terminal) { _, session in
            guard let current = tab.consoleTerminal, current.console == consoleID, current.session != session else { return }
            if session == nil { tab.closeConsoleTerminal() } else { openTerminal() }
        }
    }

    /// 打开（或重新接入）控制台的终端，先收起聊天的键盘。
    private func openTerminal() {
        connect(tab.openConsoleTerminal())
    }

    private func connect(_ term: TermTab?) {
        guard let relay, let term else { return }
        composerFocused = false
        term.controller.start(profile: term.host, container: context.container, relay: relay)
    }

    /// 露着时跟着控制台起来：Claude 在终端里等确认就打开终端，连上聊天再回来（`ClaudeHistoryTab.followConsoleStartup`）。
    private var startupKey: StartupKey? {
        guard isActive, scenePhase == .active, relay != nil, let info else { return nil }
        return StartupKey(waiting: info.terminalAwaitingClaude, connected: info.connected)
    }

    private struct StartupKey: Equatable {
        var waiting: UUID?
        var connected: Bool
    }

    private var terminalOpen: Bool { tab.shownConsoleTerminal != nil }

    // MARK: 顶栏

    private var header: some View {
        HStack(spacing: 6) {
            if let expandList {
                CodeExpandListButton(action: expandList)
            } else if showsBack {
                Button { tab.closeConsole() } label: {
                    MIcon(name: "back", size: 17, color: M.text2, weight: .semibold)
                        .frame(width: M.minTarget, height: M.minTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(MPressStyle())
                .accessibilityLabel(Text("返回会话列表"))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: info?.name ?? "")
                    .font(M.sans(16, weight: .semibold)).foregroundStyle(M.text)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(ConsoleCopy.stateTone(state, connected: info?.connected == true).mColor)
                        .frame(width: 7, height: 7)
                    if let info {
                        ViewThatFits(in: .horizontal) { ForEach(info.statusLines, id: \.self) { Text(verbatim: $0).lineLimit(1) } }
                            .layoutPriority(1)
                    }
                    if let directory = info?.directory {
                        Text(verbatim: "·")
                        Text(verbatim: (directory as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.head)
                    }
                }
                .font(M.sans(12.5)).foregroundStyle(M.text3)
                .lineLimit(1)
            }
            .padding(.leading, showsBack || expandList != nil ? 0 : 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            if chat.pending > 0 { ProgressView().padding(.trailing, 4) }
            if info?.terminal != nil { terminalToggle }
            MobileAgentOverviewButton(tab: tab)
            if info != nil { controls }
        }
        .codeDetailHeader()
    }

    /// 在聊天与 Mac 上那个 shell 之间切换。
    private var terminalToggle: some View {
        Button {
            if terminalOpen { tab.closeConsoleTerminal() } else { openTerminal() }
        } label: {
            MIcon(name: terminalOpen ? "chat" : "term", size: 16, color: M.text2)
                .frame(width: M.minTarget, height: M.minTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
        .accessibilityLabel(terminalOpen ? Text("回到聊天", comment: "iOS 控制台顶栏：从终端切回聊天")
                                         : Text("终端", comment: "iOS 控制台顶栏：看 Mac 上控制台的终端"))
    }

    private var controls: some View {
        MMenu {
            if isRunning {
                Button { Task { await chat.restart() } } label: {
                    Label(String(localized: "重新启动", comment: "控制台：重新启动 Claude"), systemImage: "arrow.clockwise")
                }
                Button(role: .destructive) { Task { await chat.stop() } } label: {
                    Label(String(localized: "停止", comment: "控制台：停止 Claude"), systemImage: "stop.fill")
                }
            } else {
                Button { Task { await chat.start() } } label: {
                    Label(String(localized: "启动", comment: "控制台：启动 Claude"), systemImage: "play.fill")
                }
            }
        } label: {
            MIcon(name: "ellipsis", size: 16, color: M.text2)
                .frame(width: M.minTarget, height: M.minTarget)
                .contentShape(Rectangle())
        }
        .padding(.trailing, 4)
        .accessibilityLabel(Text("Bot 操作", comment: "iOS：bot 顶栏的菜单：启动、停止、重新启动"))
    }

    // MARK: 提示

    @ViewBuilder private func banner(_ info: RemoteConsoleInfo) -> some View {
        switch state {
        case .stopped, .ended, .failed:
            MobileConsoleBanner(icon: state == .failed ? "exclamationmark.triangle" : "pause.circle",
                                tint: state == .failed ? M.danger : M.text3,
                                text: bannerText(info),
                                actionTitle: state == .stopped ? String(localized: "启动", comment: "控制台：启动 Claude")
                                    : String(localized: "重新启动", comment: "控制台：重新启动 Claude")) {
                Task { await chat.start() }
            }
        case .running where !info.connected && info.terminal != nil:
            MobileConsoleBanner(icon: "hourglass", tint: M.warning,
                                text: String(localized: "正在等 Claude 连上聊天。第一次启动时要在终端里确认加载开发中的 channel。",
                                             comment: "iOS 控制台：桥接还没连上，能在手机上打开终端"),
                                actionTitle: String(localized: "打开终端", comment: "iOS 控制台：打开 Mac 上控制台的终端")) {
                openTerminal()
            }
        case .running where !info.connected:
            MobileConsoleBanner(icon: "hourglass", tint: M.warning,
                                text: String(localized: "正在等 Claude 连上聊天。第一次启动时要在 Mac 的终端里确认加载开发中的 channel。",
                                             comment: "iOS 控制台：桥接还没连上"))
        case .running where info.bridgeOutdated == true:
            MobileConsoleBanner(icon: "arrow.triangle.2.circlepath", tint: M.warning,
                                text: String(localized: "Mac 上的 uTerm 已更新，这个控制台还在运行旧版桥接。重新启动后生效，或在 Mac 的终端里用 /mcp 重连以保留对话。",
                                             comment: "iOS 控制台：Mac 升级后正在跑的桥接脚本还是旧的"),
                                actionTitle: String(localized: "重新启动", comment: "控制台：重新启动 Claude")) {
                Task { await chat.restart() }
            }
        default:
            EmptyView()
        }
    }

    private func bannerText(_ info: RemoteConsoleInfo) -> String {
        if state == .failed, let failure = info.failure, !failure.isEmpty { return failure }
        return switch state {
        case .ended: String(localized: "Claude 已退出。消息会排着，重新启动后交给 Claude。", comment: "iOS 控制台")
        default: String(localized: "没在运行。消息会排着，启动后再交。", comment: "iOS：bot 停着时的提示")
        }
    }
}

struct MobileConsoleBanner: View {
    let icon: String
    let tint: Color
    let text: String
    var actionTitle: String? = nil
    var action: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 14, weight: .medium)).foregroundStyle(tint)
            Text(text).font(M.sans(13)).foregroundStyle(M.text2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let actionTitle {
                MBtn(title: actionTitle, kind: .tinted, height: M.minTarget, action: action).fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        // 用分隔线和聊天分开，不铺灰底（2026-11-29 用户定：控制台里少用灰底，用线分区）。
        .overlay(alignment: .bottom) { Rectangle().fill(M.divider).frame(height: 1) }
    }
}
