import PhotosUI
import SwiftData
import SwiftUI
import UDesignKit
import UIKit
import UniformTypeIdentifiers

/// Code 标签页详情里的一个控制台（配对的 Mac 上常驻的 Claude Code）：顶栏（返回、名字与状态、起停）、聊天、输入区。
/// 聊天里的计划卡片能批准 / 跳过 / 改措辞，权限确认能允许 / 拒绝，同 Mac 的控制台；都经远控链路交给 Mac 办，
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
    @FocusState private var composerFocused: Bool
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
                MobileConsoleTranscript(chat: chat)
                    .simultaneousGesture(TapGesture().onEnded { composerFocused = false }, isEnabled: composerFocused)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        MobileConsoleComposer(chat: chat, focused: $composerFocused)
                            .padding(.horizontal, 10)
                            .modifier(MobileConsoleComposerDock(bottomSafeArea: bottomSafeArea))
                    }
            } else {
                AgentHistoryStateView(icon: .warning,
                                      title: String(localized: "这个控制台不在了", comment: "iOS 控制台：Mac 上删掉了或连接断了"),
                                      detail: String(localized: "Mac 上删掉了它，或者和 Mac 的连接断了。", comment: "iOS 控制台"))
            }
        }
        .background(M.bg)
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
                    Text(ConsoleCopy.state(state, connected: info?.connected == true))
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
            if info != nil { controls }
        }
        .frame(minHeight: 52)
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
        .accessibilityLabel(Text("控制台操作", comment: "iOS 控制台顶栏的菜单：启动、停止、重新启动"))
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
        default: String(localized: "控制台没在运行。消息会排着，启动后交给 Claude。", comment: "iOS 控制台")
        }
    }
}

private struct MobileConsoleBanner: View {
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

// MARK: - 聊天

/// 聊天记录：打开就在底部，之后一直跟着底部（同 Mac 的控制台）——来了新的、自己发了一条、弹出 / 收起键盘、转屏、
/// 图片取到把内容撑高，都停在最后一条；自己往上翻了就不跟，翻回底部再跟。
///
/// 只在新消息来时跟一下不够（用户报的）：弹键盘、转屏不来新消息，却把视口挤矮或把行重新折过，底边就被挤出视口，
/// 停在中间。所以盯的是「内容高、视口大小、底部垫的高度」，跟着的时候其中任何一个变了就补滚。
///
/// 键盘起落时不补滚（2026-12-05 用户报，Duo 录屏）：真机上系统让滚动位置跟着键盘一起动画，这时每 50ms 硬滚到底一次，
/// 和系统的动画来回抢，记录上下抖好几下；动画停在被拽上去的位置时又被当成「用户翻上去了」，下次弹键盘就不跟了。
/// 现在跟着的时候让滚动视图自己把底边钉住（尺寸变了按底部对齐，`.sizeChanges`），键盘动完再看一眼补滚；
/// 「还跟不跟」只在用户自己拖过之后判，动画、程序滚动停下来不算。
///
/// 键盘在动的那一段不拿「离底多远」判跟不跟（2026-12-07 用户报，Duo 录屏）：可见区正被键盘挤矮，这时量出来的带着键盘
/// 那一截。把记录甩回底部、回弹还没停稳就点输入框，滚动是在键盘起来之后才停的，停下那一刻被判成「离底 286pt、没在底部」，
/// 之后怎么弹键盘都不跟。改成：可见区变的那一刻，变之前眼前是底部就跟；键盘动完再按停稳的位置看一次。
/// 同一份录屏的第一段（记录原地不动，键盘到位才跳到底）是另一回事：`.sizeChanges` 的贴底只在正好停在最底下时管用，
/// 见 `onScrollGeometryChange` 里的说明。
struct MobileConsoleTranscript: View {
    let chat: ConsoleRemoteChat
    @State private var position = ScrollPosition(edge: .bottom)
    /// 跟着底部。用户拖动时放下，停下来时在底部附近就再跟上。
    @State private var followsTail = true
    /// 内容底边离可见区底边还有多远（0 = 在底部，扣掉了输入区与键盘垫的那一截）。
    @State private var bottomGap: CGFloat = 0
    @State private var pinning: Task<Void, Never>?
    /// 键盘在动（起落、换高度）：这段时间不补滚，动完补一次。
    @State private var keyboardMoving = false
    @State private var keyboardSettle: Task<Void, Never>?
    /// 这一段滚动是用户的手（拖动、甩出去的减速）带起来的：停下时才据此判还跟不跟底部。
    @State private var userScrolling = false
    /// 手指正按在记录上（拖着）。松手之后的减速、回弹不算。
    @State private var fingerDown = false
    /// 上一次带着动画追到底是什么时候发起的（可见区变了、贴底没管用时）。
    @State private var catchUp: ContinuousClock.Instant?
    /// 跟着底部时看到的最后一条：往上翻着时之后来的条数显示在「新消息 ↓」上（`ConsoleUnseenMessages`）。
    @State private var lastSeenID: String?
    /// 视口里看得见的几条：上面还有没处理的卡片时顶部出「待你处理 ↑」（`ConsolePendingCards`）。
    @State private var visibleRows = ConsoleVisibleRows()
    @State private var blankGuard = ConsoleBlankGuard()

    /// 停下来时离底部这么近算「在底部」，接着跟。
    nonisolated static let followTolerance: CGFloat = 40

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if chat.hasEarlier {
                    Text("更早的记录在 Mac 上看", comment: "iOS 控制台：只同步了最近一页")
                        .font(M.sans(12.5)).foregroundStyle(M.text4)
                        .frame(maxWidth: .infinity)
                }
                if chat.isLoading, chat.items.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                } else if chat.items.isEmpty {
                    VStack(spacing: 6) {
                        Text("在这里和控制台里的 Claude 对话").font(M.sans(15, weight: .medium)).foregroundStyle(M.text2)
                        Text("计划、提醒和需要你确认的操作也会出现在这里。", comment: "iOS 控制台空聊天的说明")
                            .font(M.sans(13)).foregroundStyle(M.text3)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                }
                ForEach(chat.items) { item in
                    MobileConsoleItemView(item: item, chat: chat)
                        .onScrollVisibilityChange(threshold: 0.2) { [visibleRows] visible in
                            visibleRows.set(item.id, visible: visible)
                        }
                        // 排出来 / 撤掉：白屏的兜底只认这个（白屏时行被撤掉不报「看不见了」，上面那个会停在旧值）。
                        .onAppear { [blankGuard] in blankGuard.rowAppeared(item.id) }
                        .onDisappear { if blankGuard.rowDisappeared(item.id) { checkBlank() } }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        // 跟着底部时，视口或内容的尺寸一变（键盘、转屏、图片取回来、懒栈量出真的行高）滚动视图自己按底边对齐，
        // 同一帧里完成，不靠事后补滚。翻上去看旧的时候不钉（照默认按顶边），新消息来了不推着内容走。
        .defaultScrollAnchor(followsTail ? .bottom : nil, for: .sizeChanges)
        .scrollPosition($position)
        .onScrollGeometryChange(for: Layout.self) { geometry in
            Layout(contentHeight: geometry.contentSize.height, container: geometry.containerSize,
                   bottomInset: geometry.contentInsets.bottom, gap: Self.gap(geometry))
        } action: { old, new in
            bottomGap = new.gap
            let viewportChanged = old.container != new.container || old.bottomInset != new.bottomInset
            // 只是滚动了（偏移变了）：不用管。
            guard viewportChanged || old.contentHeight != new.contentHeight else { return }
            // 可见区变了（键盘、输入框长高、转屏）：变之前眼前就是底部的，接着跟——包括甩回底部、回弹还没停稳的。
            // 要用变之前的读数：变之后量的带着键盘那一截，键盘的通知到的时候也已经是变之后了。
            // 手指还按在记录上不算：那是拖动记录收键盘，人正在往上翻。
            if viewportChanged, !fingerDown, old.gap <= Self.followTolerance {
                followsTail = true
                // 剩下的那点减速、回弹不再算用户的滚动：停下来时不重判。
                userScrolling = false
                lastSeenID = chat.items.last?.id
            }
            // 跟着，可见区变高变矮了（键盘起落、输入框长高；转屏连宽也变，走下面的补滚），这次排版却没落在最后一条上：
            // `.sizeChanges` 的贴底只在变之前正好停在最底下、且排版那一刻已经跟着时才管用。差几点（Duo 上试的 20pt）、
            // 或者这一趟才判定要跟的，记录都留在原地，被输入框和键盘盖住，等键盘动完才一下跳过去（2026-12-07 录屏第一段，
            // Duo 上量到压进去 285pt、停 0.9 秒）。当场带着和键盘一样的动画滚到底，和输入框一起上去。
            if viewportChanged, followsTail, new.gap > 1, old.container.width == new.container.width {
                // 一趟只发起一次：输入框的边距跟着键盘做动画，可见区每帧都在变，每帧重新发起的话动画永远在起步。
                // 键盘带的有「键盘动完」那一次补滚；输入框长高的、没赶上键盘通知的（键盘还在收就打开这一页）没有，
                // 动画走完自己核一次。动画途中又变了也重新约一次：中间可能被新内容的补滚顶掉过。
                pinToBottom(after: .milliseconds(450))
                let now = ContinuousClock.now
                if let catchUp, now - catchUp < .milliseconds(400) { return }
                catchUp = now
                withAnimation(MobileConsoleComposerDock.keyboardAnimation) { position.scrollTo(edge: .bottom) }
                return
            }
            // 内容高、视口大小、底部垫的高度变了（新内容、图片、转屏、键盘）：跟着的时候补滚。
            if followsTail, !keyboardMoving { pinToBottom() }
        }
        // 懒栈重估高度后一行都没排出来（白屏，重取一页、顶上掉了旧的时）：挪一下滚动位置让它排（`ConsoleBlankGuard`）。
        .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { [blankGuard] _, geometry in
            blankGuard.track(geometry)
        }
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, _ in checkBlank() }
        .onScrollPhaseChange { _, phase, context in
            switch phase {
            case .tracking, .interacting:
                followsTail = false
                userScrolling = true
                fingerDown = true
                pinning?.cancel()
            case .idle:
                fingerDown = false
                // 只认用户拖完、甩完停下来的；键盘带着滚动位置动画、程序滚到底停下来时不改主意。
                guard userScrolling else { return }
                userScrolling = false
                // 键盘还在动：可见区正在变，这时量的「离底多远」带着键盘那一截。键盘动完再看（`keyboardWillMove`）。
                guard !keyboardMoving else { return }
                followIfAtBottom(gap: Self.gap(context.geometry))
            default:
                fingerDown = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            keyboardWillMove(duration: note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double)
        }
        // 输入框挂在 safeAreaInset 里（不是键盘的 inputAccessoryView），用 `.interactively` 必须拖过整块输入区再滑进键盘
        // 才收得掉，正常翻看记录收不掉；改为一拖动聊天记录就立即收起键盘。
        .scrollDismissesKeyboard(.immediately)
        .mKeepsScrollContentInSafeArea()
        .onAppear {
            lastSeenID = chat.items.last?.id
            checkBlank()
        }
        .onChange(of: chat.items.last?.id) { _, last in
            // 自己刚发的一条：不管翻到哪里都回到底部。
            if chat.items.last?.role == .user { followsTail = true }
            if followsTail {
                lastSeenID = last
                pinToBottom()
            }
        }
        // 上面还有等你处理的卡片（计划没批完、权限没答）：顶部给个「待你处理 ↑」，点一下到最近的那张（同 Mac）。
        .overlay(alignment: .top) {
            MobileConsolePendingCardsJump(items: chat.items, rows: visibleRows) { jump(to: $0) }
        }
        // 往上翻着时来了新的：底部给个「新消息 ↓」，点了回到底部、接着跟（同 Mac）。
        .overlay(alignment: .bottom) {
            let unseen = followsTail ? 0 : ConsoleUnseenMessages.count(in: chat.items, after: lastSeenID)
            ZStack {
                if unseen > 0 {
                    MobileConsoleJumpPill(systemImage: "arrow.down", action: {
                        followsTail = true
                        lastSeenID = chat.items.last?.id
                        pinToBottom()
                    }) {
                        Text("新消息", comment: "控制台聊天：往上翻着时来了新消息，点了回到底部")
                    }
                    .padding(.bottom, 10)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            // 只给按钮的出现 / 消失加动画，别挂在整个滚动区上（会让贴底滚动也跟着动画，落不到底）。
            .animation(.easeOut(duration: 0.15), value: unseen > 0)
        }
        .onDisappear {
            pinning?.cancel()
            keyboardSettle?.cancel()
            blankGuard.cancel()
        }
    }

    /// 键盘要动了：先别补滚（底边由 `.sizeChanges` 钉着），等它动完再看一眼。键盘连着动几次（候选栏出来、换输入法）
    /// 从最后一次算起。
    ///
    /// 这一趟跟不跟，在可见区变的那一刻按变之前的位置定（见上面的 `onScrollGeometryChange`）。
    private func keyboardWillMove(duration: Double?) {
        keyboardMoving = true
        pinning?.cancel()
        keyboardSettle?.cancel()
        let wait = max(duration ?? 0.25, 0.25) + 0.1
        keyboardSettle = Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            keyboardMoving = false
            if followsTail {
                pinToBottom()
            } else if !userScrolling {
                // 没跟着，可键盘动完之后眼前是底部（拖动记录收了键盘，可见区变高，剩下的那截全露出来了）：接着跟。
                // 手还在滚的留给停下来那一刻判。
                followIfAtBottom(gap: bottomGap)
            }
        }
    }

    /// 有消息却一行都没排出来（懒栈重估高度后）：挪一下滚动位置让它排，跟着底部的再回到底边。
    /// 手指按着的不管：一拖它自己就排了。
    private func checkBlank() {
        blankGuard.contentChanged(
            isBlank: { [blankGuard] in !fingerDown && !chat.items.isEmpty && !blankGuard.hasRows },
            nudge: { position.scrollTo(y: $0) },
            settle: { y in
                if followsTail { position.scrollTo(edge: .bottom) } else { position.scrollTo(y: y) }
            })
    }

    /// 停稳之后按「离底多远」定跟不跟。
    private func followIfAtBottom(gap: CGFloat) {
        followsTail = gap <= Self.followTolerance
        if followsTail {
            lastSeenID = chat.items.last?.id
            pinToBottom()
        }
    }

    private struct Layout: Equatable {
        var contentHeight: CGFloat
        var container: CGSize
        var bottomInset: CGFloat
        /// 内容底边离可见区底边多远（`gap(_:)`）。
        var gap: CGFloat
    }

    /// 内容底边离可见区底边多远。`containerSize` 是已经扣掉底部垫的那一截（输入区、键盘）之后的可见区，不能再把
    /// `contentInsets.bottom` 加回来：加了的话在底部也算成垫的高度（真机 105pt），超过 `followTolerance`，用户滚过一次
    /// 之后停下来永远判成「没在底部」，之后弹键盘、来新消息都不跟（2026-12-04 用户报，Duo 上量的）。
    private static func gap(_ geometry: ScrollGeometry) -> CGFloat {
        geometry.contentSize.height - geometry.contentOffset.y - geometry.containerSize.height
    }

    /// 跳到一张卡片，顶边对齐视口顶边。落下后那张还不在视口里（懒栈估的行高不准）就再跳一次。
    private func jump(to id: String) {
        followsTail = false
        pinning?.cancel()
        withAnimation(.easeOut(duration: 0.25)) { position.scrollTo(id: id, anchor: .top) }
        pinning = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, !visibleRows.ids.contains(id) else { return }
            position.scrollTo(id: id, anchor: .top)
        }
    }

    /// 滚到底。懒栈按估计的行高排，从远处一步跳过去常常差一截，排好之后再量：不在底部就再滚，直到落准或者用户接手。
    private func pinToBottom(after delay: Duration = .zero) {
        pinning?.cancel()
        pinning = Task { @MainActor in
            if delay > .zero { try? await Task.sleep(for: delay) }
            for _ in 0 ..< 8 {
                guard followsTail, !keyboardMoving, !Task.isCancelled else { return }
                // 已经在底部就不滚（滚动视图自己钉着底边，多滚一次只会和它抢）。
                if abs(bottomGap) <= 1 { return }
                position.scrollTo(edge: .bottom)
                try? await Task.sleep(for: .milliseconds(50))
                if abs(bottomGap) <= 1 { return }
            }
        }
    }
}

/// 顶部的「↑ 待你处理：N」（同 Mac 的 `ConsolePendingCardsJump`）。只有它读看得见的行。
private struct MobileConsolePendingCardsJump: View {
    let items: [ConsoleChatItem]
    let rows: ConsoleVisibleRows
    let jump: (String) -> Void

    var body: some View {
        let above = ConsolePendingCards.above(in: items, visible: rows.ids)
        ZStack {
            if let nearest = above.first {
                MobileConsoleJumpPill(systemImage: "arrow.up", trailingIcon: false, action: { jump(nearest) }) {
                    Text("待你处理：\(above.count)", comment: "控制台聊天：视口上面还有几张没处理的卡片，点了跳过去")
                }
                .padding(.top, 10)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeOut(duration: 0.15), value: above.isEmpty)
    }
}

/// 浮在聊天上的跳转胶囊（底部「新消息 ↓」、顶部「待你处理 ↑」）：白底、细描边、投影，同聊天软件的惯例；
/// 深色下是抬升一层的面（`M.overlay`）。
private struct MobileConsoleJumpPill<Label: View>: View {
    let systemImage: String
    var trailingIcon = true
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if !trailingIcon { icon }
                label()
                if trailingIcon { icon }
            }
            .font(M.sans(14, weight: .medium))
            .foregroundStyle(M.text)
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            .background(M.overlay, in: Capsule())
            .overlay { Capsule().strokeBorder(M.border) }
            .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
            .contentShape(Capsule())
        }
        .buttonStyle(MPressStyle())
    }

    private var icon: some View {
        Image(systemName: systemImage).font(.system(size: 12, weight: .semibold)).foregroundStyle(M.accent)
    }
}

/// 一条记录。
private struct MobileConsoleItemView: View {
    let item: ConsoleChatItem
    let chat: ConsoleRemoteChat

    var body: some View {
        switch item.kind {
        case .plan: MobileConsolePlanCard(item: item, chat: chat)
        case .permission: MobileConsolePermission(item: item, chat: chat)
        case .status:
            Text(verbatim: item.text)
                .font(M.sans(12.5)).foregroundStyle(M.text4)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        case .message, .notify:
            if item.role == .user { userBubble } else { claudeMessage }
        }
    }

    private var userBubble: some View {
        MobileConsoleUserMessage(item: item, chat: chat)
    }

    private var claudeMessage: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: item.kind == .notify ? "bell" : "sparkles").font(.system(size: 11))
                Text(item.kind == .notify ? String(localized: "Claude 提醒", comment: "控制台聊天：主动提醒的标签")
                                          : String(localized: "Claude", comment: "控制台聊天：回复者"))
                Text(item.date, style: .time).foregroundStyle(M.text4)
            }
            .font(M.sans(12.5)).foregroundStyle(item.kind == .notify ? M.warning : M.text3)
            if !item.text.isEmpty {
                AgentTranscriptMarkdown(text: item.text)
                    .agentTranscriptCopyMenu { item.text }
            }
            MobileConsoleAttachments(attachments: item.attachments, chat: chat, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 用户自己的一条消息：长按菜单里有拷贝、编辑、撤回。撤回了的只剩一行说明。
private struct MobileConsoleUserMessage: View {
    let item: ConsoleChatItem
    let chat: ConsoleRemoteChat
    @State private var editing = false

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 48)
            if item.recalled == true {
                HStack(spacing: 4) {
                    Text(ConsoleCopy.recalled(afterRead: item.revisedAfterRead == true))
                    Text(verbatim: "·")
                    Text(item.date, style: .time)
                }
                .font(M.sans(12.5)).foregroundStyle(M.text4)
                .multilineTextAlignment(.trailing)
            } else {
                bubble
            }
        }
    }

    private var bubble: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !item.text.isEmpty {
                Text(verbatim: item.text)
                    .font(M.sans(16)).lineSpacing(3).foregroundStyle(M.text)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 14)
                    .background(M.fillSoft)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .mContextMenu(preview: RoundedRectangle(cornerRadius: 16, style: .continuous)) { menu }
            }
            MobileConsoleAttachments(attachments: item.attachments, chat: chat, alignment: .trailing)
            if item.isQueued {
                // 排着的时候一直显示：要不要插进这一轮、打断，正是这时候决定。
                HStack(spacing: 14) {
                    if item.attachments.isEmpty {
                        Button(ConsoleCopy.steerMessage) { Task { await chat.steer(item: item) } }
                            .accessibilityHint(ConsoleCopy.steerHelp)
                    }
                    Button(ConsoleCopy.interruptMessage) { Task { await chat.interrupt(item: item) } }
                        .accessibilityHint(ConsoleCopy.interruptHelp)
                }
                .font(M.sans(13, weight: .medium)).foregroundStyle(M.accent)
                .buttonStyle(.plain)
            }
            HStack(spacing: 4) {
                if let delivery = ConsoleCopy.delivery(delivered: item.delivered, receipt: item.receipt,
                                                       steered: item.steered) {
                    HStack(spacing: 3) {
                        Image(systemName: delivery.symbol).font(.system(size: 10, weight: .semibold))
                        if delivery.showsText { Text(delivery.text) }
                    }
                    .foregroundStyle(delivery.tone == .warning ? M.warning : M.text4)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(delivery.text)
                    Text(verbatim: "·")
                }
                if item.edited == true {
                    Text(ConsoleCopy.edited)
                        .accessibilityHint(ConsoleCopy.editedDetail(afterRead: item.revisedAfterRead == true))
                    Text(verbatim: "·")
                }
                Text(item.date, style: .time)
            }
            .font(M.sans(11.5)).foregroundStyle(M.text4)
            .modifier(MobileConsoleAttachmentOnlyMenu(enabled: item.text.isEmpty) { menu })
        }
        .sheet(isPresented: $editing) {
            MobileConsoleMessageEditor(current: item.text, receipt: item.receipt) { text in
                Task { await chat.edit(item: item, text: text) }
            }
        }
    }

    @ViewBuilder private var menu: some View {
        if !item.text.isEmpty {
            Button { AgentHistoryPasteboard.copy(item.text) } label: {
                Label("拷贝文字", systemImage: "doc.on.doc")
            }
        }
        if ConsoleRemoteChat.isRevisable(item) {
            Button { editing = true } label: {
                Label(ConsoleCopy.editMessage, systemImage: "pencil")
            }
            Button(role: .destructive) { Task { await chat.recall(item: item) } } label: {
                Label(ConsoleCopy.recallMessage, systemImage: "arrow.uturn.backward")
            }
        }
    }
}

/// 只有附件、没有文字的消息：长按菜单挂在时间那一行。
private struct MobileConsoleAttachmentOnlyMenu<Items: View>: ViewModifier {
    let enabled: Bool
    @ViewBuilder let items: () -> Items

    func body(content: Content) -> some View {
        if enabled {
            content.mContextMenu(preview: Capsule(), items: items)
        } else {
            content
        }
    }
}

/// 改自己发过的一条消息。
private struct MobileConsoleMessageEditor: View {
    let onSubmit: (String) -> Void
    private let current: String
    private let receipt: String?
    @State private var text: String
    @Environment(\.dismiss) private var dismiss

    init(current: String, receipt: String?, onSubmit: @escaping (String) -> Void) {
        self.current = current
        self.receipt = receipt
        self.onSubmit = onSubmit
        _text = State(initialValue: current)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                TextEditor(text: $text)
                    .font(M.sans(16))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(M.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text(ConsoleCopy.editHint(receipt: receipt))
                    .font(M.sans(12.5)).foregroundStyle(M.text3)
            }
            .padding(16)
            .navigationTitle(Text(ConsoleCopy.editTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(ConsoleCopy.saveEdit) {
                        onSubmit(text)
                        dismiss()
                    }
                    .disabled(!ConsoleDraftEdit.isSubmittable(text, current: current))
                }
            }
        }
    }
}

// MARK: - 附件

/// 图片按需从 Mac 取来画缩略图（点开看大图），别的文件一枚卡片；Markdown 的卡片点开在 uTerm 里整屏看（`ConsoleFileOpening`）。
private struct MobileConsoleAttachments: View {
    let attachments: [ConsoleStoredAttachment]
    let chat: ConsoleRemoteChat
    let alignment: HorizontalAlignment

    var body: some View {
        if !attachments.isEmpty {
            VStack(alignment: alignment, spacing: 6) {
                ForEach(attachments) { attachment in
                    if attachment.info.isImage {
                        MobileConsoleImage(info: attachment.info, chat: chat)
                    } else if ConsoleFileOpening.isMarkdown(attachment.info.name) {
                        MobileConsoleDocumentChip(info: attachment.info, chat: chat)
                    } else {
                        MobileConsoleFileChip(name: attachment.info.name, size: attachment.info.size)
                    }
                }
            }
        }
    }
}

private struct MobileConsoleImage: View {
    let info: ConsoleAttachmentInfo
    let chat: ConsoleRemoteChat
    @State private var image: UIImage?
    @State private var failed = false
    @State private var viewing = false

    var body: some View {
        Group {
            if let image {
                Button { viewing = true } label: {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: min(260, image.size.width), maxHeight: min(220, image.size.height))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(M.border) }
                }
                .buttonStyle(MPressStyle())
                .accessibilityLabel(Text(verbatim: info.name))
                .fullScreenCover(isPresented: $viewing) {
                    MobileConsoleImageViewer(image: image, name: info.name)
                }
            } else if failed {
                MobileConsoleFileChip(name: info.name, size: info.size)
            } else {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(M.fillFaint)
                    .frame(width: 160, height: 110)
                    .overlay { ProgressView() }
            }
        }
        .task(id: info.id) {
            guard image == nil else { return }
            if let data = await chat.attachment(info), let decoded = UIImage(data: data) {
                image = decoded
            } else {
                failed = true
            }
        }
    }
}

private struct MobileConsoleImageViewer: View {
    let image: UIImage
    let name: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .navigationTitle(Text(verbatim: name))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "完成")) { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: Image(uiImage: image), preview: SharePreview(name, image: Image(uiImage: image)))
                    }
                }
        }
    }
}

/// Markdown 附件的卡片：点开整屏看（`MobileConsoleDocumentViewer`）。
private struct MobileConsoleDocumentChip: View {
    let info: ConsoleAttachmentInfo
    let chat: ConsoleRemoteChat
    @State private var viewing = false

    var body: some View {
        Button { viewing = true } label: {
            MobileConsoleFileChip(name: info.name, size: info.size).contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
        .accessibilityLabel(Text(verbatim: info.name))
        .fullScreenCover(isPresented: $viewing) {
            MobileConsoleDocumentViewer(info: info, chat: chat)
        }
    }
}

/// Markdown 附件整屏看：打开时从 Mac 取（`ConsoleRemoteChat.attachment`，取过的有缓存），排成 Markdown；
/// 右上角能分享给别的 App（存成同名的临时文件）。
struct MobileConsoleDocumentViewer: View {
    let info: ConsoleAttachmentInfo
    let chat: ConsoleRemoteChat
    @State private var phase: Phase = .loading
    @Environment(\.dismiss) private var dismiss

    enum Phase {
        case loading
        case loaded(text: String, file: URL?)
        case failed
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(M.surface)
                .navigationTitle(Text(verbatim: info.name))
                .navigationBarTitleDisplayMode(.inline)
                // 横屏时 iOS 27 跟着手指把标题栏滑走，「完成」也跟着没了（2026-11-29 用户报）：钉住。
                .modifier(MPinnedHeader(isPinned: true))
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "完成")) { dismiss() }
                    }
                    if case .loaded(_, let file?) = phase {
                        ToolbarItem(placement: .primaryAction) { ShareLink(item: file) }
                    }
                }
        }
        .task(id: info.id) { await load() }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .loading:
            ProgressView()
        case .failed:
            MEmptyState(icon: "warn", title: String(localized: "无法预览"),
                        message: String(localized: "没能从 Mac 取到这个文件。", comment: "控制台：手机上打开 Markdown 附件失败"),
                        actionTitle: String(localized: "关闭"), action: { dismiss() })
        case .loaded(let text, _):
            ScrollView {
                MStreamingMarkdown(text: text, isStreaming: false)
                    .textSelection(.enabled)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func load() async {
        guard case .loading = phase else { return }
        guard let data = await chat.attachment(info) else {
            phase = .failed
            return
        }
        let text = String(decoding: data, as: UTF8.self)
        phase = .loaded(text: text, file: Self.shareFile(data, name: info.name))
    }

    /// 分享用的临时文件（同名，别的 App 看到的就是这个名字）。写不了就不给分享。
    private static func shareFile(_ data: Data, name: String) -> URL? {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "console-share/\(UUID().uuidString)", directoryHint: .isDirectory)
        let url = directory.appending(path: ConsoleWire.safeName(name))
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        } catch {
            return nil
        }
    }
}

private struct MobileConsoleFileChip: View {
    let name: String
    let size: Int64

    var body: some View {
        HStack(spacing: 8) {
            MIcon(name: "file", size: 15, color: M.text3)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: name).font(M.sans(13.5)).foregroundStyle(M.text).lineLimit(1).truncationMode(.middle)
                Text(verbatim: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .font(M.sans(11.5)).foregroundStyle(M.text4)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 12)
        .padding(.vertical, 8)
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(M.border))
    }
}

// MARK: - 计划卡片

/// 计划卡片：每一项一行，带「批准 / 跳过 / 改措辞」。按钮只是告诉 Claude 做哪几项（同 Mac 的 `ConsolePlanCardView`）。
private struct MobileConsolePlanCard: View {
    let item: ConsoleChatItem
    let chat: ConsoleRemoteChat
    @State private var editing: ConsolePlanItem?
    /// 正在给哪一项写自己的答复（「其他」）。
    @State private var answering: ConsolePlanItem?

    var body: some View {
        if let plan = item.plan {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "checklist").font(.system(size: 14, weight: .medium)).foregroundStyle(M.accent)
                    Text(verbatim: plan.title).font(M.sans(15.5, weight: .semibold)).foregroundStyle(M.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    let done = ConsoleCopy.handledCount(plan, states: item.itemStates)
                    Text(verbatim: "\(done)/\(plan.items.count)")
                        .font(M.sans(11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(done == plan.items.count ? M.success : M.text3)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .overlay(Capsule().strokeBorder(M.border))
                }
                .padding(14)
                if !item.text.isEmpty, item.text != plan.title {
                    AgentTranscriptMarkdown(text: item.text)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                }
                ForEach(plan.items) { planItem in
                    Rectangle().fill(M.divider).frame(height: 1)
                    MobileConsolePlanItemRow(planItem: planItem, state: item.itemStates?[planItem.key],
                                             onAction: { action, option in
                                                 if action == .edit {
                                                     editing = planItem
                                                 } else {
                                                     Task {
                                                         await chat.planAction(item: item, key: planItem.key,
                                                                               action: action, option: option)
                                                     }
                                                 }
                                             },
                                             onOther: { answering = planItem })
                    .padding(14)
                }
            }
            .background(M.card, in: RoundedRectangle(cornerRadius: MRadius.card, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: MRadius.card, style: .continuous).strokeBorder(M.border) }
            .sheet(item: $editing) { planItem in
                MobileConsoleDraftEditor(planItem: planItem,
                                         current: item.itemStates?[planItem.key]?.draft ?? planItem.draft ?? "") { text in
                    Task { await chat.planAction(item: item, key: planItem.key, action: .edit, draft: text) }
                }
            }
            .sheet(item: $answering) { planItem in
                MobileConsoleDraftEditor(planItem: planItem, current: "", purpose: .answer) { text in
                    Task { await chat.planAnswer(item: item, key: planItem.key, text: text) }
                }
            }
        }
    }
}

private struct MobileConsolePlanItemRow: View {
    let planItem: ConsolePlanItem
    let state: ConsoleItemState?
    /// 按了什么；`choose` 带选项 id。
    let onAction: (ConsoleWire.PlanAction, String?) -> Void
    /// 按了选项最后那一行「其他」：打开输入框自己写。
    let onOther: () -> Void
    @State private var expanded = false

    private var status: String { state?.status ?? ConsoleWire.ItemStatus.pending }
    private var draft: String? { state?.draft ?? planItem.draft }
    private var isPending: Bool { ConsoleCopy.isPending(status) }
    private var hasDetail: Bool { planItem.detail != nil || draft != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: planItem.key)
                    .font(M.mono(11.5)).foregroundStyle(M.text3)
                Spacer(minLength: 4)
                let badge = ConsoleCopy.itemStatus(status, contested: planItem.contested == true, choice: planItem.isChoice,
                                                   answered: state?.answer != nil)
                Text(badge.title)
                    .font(M.sans(11.5, weight: .medium)).foregroundStyle(badge.tone.mColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(badge.tone.mColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            Text(verbatim: planItem.summary)
                .font(M.sans(15)).lineSpacing(3).foregroundStyle(M.text)
                .fixedSize(horizontal: false, vertical: true)
            if let chosen = planItem.option(state?.option) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(M.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ConsoleCopy.chosen(chosen.label)).font(M.sans(14, weight: .medium)).foregroundStyle(M.text)
                        if let detail = chosen.detail {
                            Text(verbatim: detail).font(M.sans(13)).foregroundStyle(M.text3)
                        }
                    }
                }
            }
            if let answer = state?.answer {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "text.bubble.fill").font(.system(size: 13)).foregroundStyle(M.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ConsoleCopy.ownAnswer).font(M.sans(13, weight: .medium)).foregroundStyle(M.text3)
                        Text(verbatim: answer).font(M.sans(14)).foregroundStyle(M.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let note = state?.note, !note.isEmpty {
                AgentTranscriptMarkdown(text: note).foregroundStyle(M.text2)
            }
            if hasDetail {
                Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.forward")
                            .font(.system(size: 10, weight: .semibold))
                            .disclosureChevronRotation(expanded)
                        Text("详情")
                    }
                    .font(M.sans(13)).foregroundStyle(M.text3)
                    // 点的范围上下各多 12pt（凑够 `M.minTarget`），但不占排版的高度：它常是一项的最后一行，
                    // 撑到 44pt 就在卡片里留下一大截空白（2026-11-29 用户报）。
                    .padding(.vertical, 12)
                    .padding(.trailing, 24)
                    .contentShape(Rectangle())
                    .padding(.vertical, -12)
                }
                .buttonStyle(.plain)
            }
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if let detail = planItem.detail { AgentTranscriptMarkdown(text: detail) }
                    if let draft {
                        Text("要发出的内容").font(M.sans(12.5)).foregroundStyle(M.text3)
                        AgentTranscriptMarkdown(text: draft)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(M.border))
                    }
                }
            }
            if isPending, let options = planItem.options, !options.isEmpty {
                MobileConsolePlanOptions(options: options, enabled: planItem.contested != true,
                                         onChoose: { onAction(.choose, $0) }, onOther: onOther)
            } else if isPending, planItem.contested == true {
                Text(ConsoleCopy.contestedItem).font(M.sans(13)).foregroundStyle(M.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if isPending {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if draft != nil {
                        MBtn(title: String(localized: "改措辞", comment: "计划卡片：修改要发出的草稿"), kind: .secondary,
                             height: M.minTarget) { onAction(.edit, nil) }
                            .fixedSize()
                    }
                    MBtn(title: String(localized: "跳过", comment: "计划卡片：跳过这一项"), kind: .secondary, height: M.minTarget) {
                        onAction(.skip, nil)
                    }
                    .fixedSize()
                    if planItem.contested != true, !planItem.isChoice {
                        MBtn(title: String(localized: "批准", comment: "计划卡片：批准这一项"), height: M.minTarget) {
                            onAction(.approve, nil)
                        }
                        .fixedSize()
                    }
                }
            }
        }
    }
}

/// 一项的选项（同 Mac 的 `ConsolePlanOptions`）：一个选项一行整宽的按钮，标题下面一行说这样做会怎样。几个按钮画成
/// 一样的，Claude 建议的那个只多一枚「建议」（画成强调色像是已经选中了）。按下就是带着这个选项批准（同「批准」，
/// 不再二次确认）。有争议时按不了。最后一行「其他」不是 Claude 给的：按了打开输入框，自己写怎么处理。
private struct MobileConsolePlanOptions: View {
    let options: [ConsolePlanOption]
    let enabled: Bool
    let onChoose: (String) -> Void
    let onOther: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(options) { option in
                Button { onChoose(option.id) } label: { label(option) }
                    .buttonStyle(MPressStyle())
            }
            Button(action: onOther) {
                label(ConsolePlanOption(id: "other", label: ConsoleCopy.otherOption, detail: ConsoleCopy.otherOptionDetail),
                      symbol: "square.and.pencil")
            }
            .buttonStyle(MPressStyle())
            if !enabled {
                Text(ConsoleCopy.contestedChoice).font(M.sans(13)).foregroundStyle(M.text3)
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
    }

    /// `symbol`：右边那枚图标，选项是「按下即定」的箭头，「其他」是「打开输入框」的笔。
    private func label(_ option: ConsolePlanOption, symbol: String = "chevron.forward") -> some View {
        let recommended = option.recommended == true
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: option.label).font(M.sans(15, weight: .semibold)).foregroundStyle(M.text)
                    if recommended {
                        Text(ConsoleCopy.recommended)
                            .font(M.sans(11, weight: .medium)).foregroundStyle(M.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(M.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
                if let detail = option.detail, !detail.isEmpty {
                    Text(verbatim: detail).font(M.sans(13)).foregroundStyle(M.text3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(M.text4)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: M.minTarget, alignment: .leading)
        .overlay(shape.strokeBorder(M.border))
        .contentShape(shape)
    }
}

/// 改措辞：改完交给 Claude 替换这一项的草稿（不算批准）。自己写答复（「其他」）用的也是它：从空的写起，
/// 交出去就算这一项处理过了。
private struct MobileConsoleDraftEditor: View {
    enum Purpose {
        case wording, answer
    }

    let planItem: ConsolePlanItem
    let purpose: Purpose
    let onSubmit: (String) -> Void
    /// 打开时的草稿（没改就不让交）。
    private let current: String
    /// 打开时是当前的草稿；只在这里初始化一次。
    @State private var text: String
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(planItem: ConsolePlanItem, current: String, purpose: Purpose = .wording, onSubmit: @escaping (String) -> Void) {
        self.planItem = planItem
        self.purpose = purpose
        self.onSubmit = onSubmit
        self.current = current
        _text = State(initialValue: current)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: planItem.key).font(M.mono(12.5)).foregroundStyle(M.text3)
                if purpose == .answer {
                    Text(verbatim: planItem.summary).font(M.sans(14)).foregroundStyle(M.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                TextEditor(text: $text)
                    // 草稿是要原样发出去的英文（等宽，看得清空白）；答复是写给 Claude 的话。
                    .font(purpose == .wording ? M.mono(14) : M.sans(15))
                    .focused($focused)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(M.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                switch purpose {
                case .wording:
                    Text("改措辞不等于批准：Claude 换上新草稿后，这一项仍然等你批准。")
                        .font(M.sans(12.5)).foregroundStyle(M.text3)
                case .answer:
                    Text(ConsoleCopy.otherOptionHint).font(M.sans(12.5)).foregroundStyle(M.text3)
                }
            }
            .padding(16)
            // 答复从空的写起：一打开就能打字。改措辞先看原文，不抢键盘。
            .onAppear { focused = purpose == .answer }
            .navigationTitle(purpose == .wording ? Text("改措辞") : Text(ConsoleCopy.otherOptionDetail))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "交给 Claude", comment: "改措辞：提交新草稿")) {
                        onSubmit(text)
                        dismiss()
                    }
                    .disabled(!ConsoleDraftEdit.isSubmittable(text, current: current))
                }
            }
        }
    }
}

// MARK: - 权限确认

/// Claude Code 的工具权限确认（Mac 终端里那个对话框的转发）。哪边先答算哪边。
private struct MobileConsolePermission: View {
    let item: ConsoleChatItem
    let chat: ConsoleRemoteChat

    var body: some View {
        if let request = item.permission {
            if let verdict = item.verdict {
                HStack(spacing: 6) {
                    Image(systemName: verdict == "allow" ? "checkmark.shield" : verdict == "deny" ? "xmark.shield" : "shield")
                    Text(ConsoleCopy.permissionVerdict(verdict, tool: request.toolName))
                }
                .font(M.sans(13)).foregroundStyle(M.text3)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.shield").foregroundStyle(M.warning)
                        Text("Claude 请求权限", comment: "控制台：工具权限确认的标题")
                            .font(M.sans(15, weight: .semibold)).foregroundStyle(M.text)
                        Spacer(minLength: 4)
                        Text(verbatim: request.toolName).font(M.mono(12.5)).foregroundStyle(M.text2)
                    }
                    if !request.description.isEmpty {
                        Text(verbatim: request.description).font(M.sans(14.5)).foregroundStyle(M.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let preview = request.inputPreview, !preview.isEmpty, preview != request.description {
                        Text(verbatim: preview)
                            .font(M.mono(12.5)).foregroundStyle(M.text2)
                            .lineLimit(12)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(M.border))
                    }
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        MBtn(title: String(localized: "拒绝"), kind: .secondary, height: M.minTarget) {
                            Task { await chat.answerPermission(item: item, allow: false) }
                        }
                        .fixedSize()
                        MBtn(title: String(localized: "允许"), height: M.minTarget) {
                            Task { await chat.answerPermission(item: item, allow: true) }
                        }
                        .fixedSize()
                    }
                }
                .padding(14)
                .background(M.card, in: RoundedRectangle(cornerRadius: MRadius.card, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: MRadius.card, style: .continuous).strokeBorder(M.warning.opacity(0.5)) }
            }
        }
    }
}

// MARK: - 输入区

/// 输入框、附件（照片、文件）、发送。附件每个最多 `RemoteConsoleLimits.attachmentBytes`；照片转成 JPEG 再发
///（HEIC 之类 Claude 不一定读得了），长边超过 2048 先缩。
/// 输入框的底边距：键盘没弹时压进 Home 指示条那一截（`composerBottomPadding`），键盘占着底边时离键盘 8。
/// 看的是键盘，不是焦点：焦点是当场变的，键盘晚一拍才动，按焦点切的话输入框会先自己跳 21pt、停一下再跟键盘上去
/// （2026-12-04 用户报）。所以在键盘要动的那一刻换，带一段和键盘差不多的动画，两样一起走。
struct MobileConsoleComposerDock: ViewModifier {
    let bottomSafeArea: CGFloat
    @State private var keyboardUp = false

    /// 键盘的起落接近临界阻尼的弹簧（Duo 录屏逐帧量的：第 3–4 帧最快，之后每帧约 ×0.74）。
    static let keyboardAnimation = Animation.spring(response: 0.3, dampingFraction: 1)

    /// 键盘（或者外接键盘时底下那条快捷栏）占着屏幕底边：这时安全区是它，不是 Home 指示条。
    nonisolated static func keyboardTakesBottom(frame: CGRect, screenHeight: CGFloat) -> Bool {
        screenHeight - frame.minY > 1
    }

    func body(content: Content) -> some View {
        content
            .padding(.bottom, keyboardUp ? 8 : MobileConsoleView.composerBottomPadding(safeArea: bottomSafeArea))
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
                guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                      let screen = note.object as? UIScreen else { return }
                let up = Self.keyboardTakesBottom(frame: frame, screenHeight: screen.bounds.height)
                guard up != keyboardUp else { return }
                withAnimation(Self.keyboardAnimation) { keyboardUp = up }
            }
    }
}

struct MobileConsoleComposer: View {
    let chat: ConsoleRemoteChat
    var focused: FocusState<Bool>.Binding
    /// 测试用：每变一次就走一遍和按发送键一样的 `send()`（合成触摸点不动 SwiftUI 的按钮）。App 里不传。
    var sendSignal = 0
    @State private var text = ""
    @State private var files: [MobileConsolePendingFile] = []
    @State private var photos: [PhotosPickerItem] = []
    @State private var pickingPhotos = false
    @State private var importing = false
    @State private var problem: String?
    @State private var sending = false
    @Environment(\.mAccent) private var accent

    private var canSend: Bool {
        !sending && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MRadius.concentric(34 / 2, inset: 8), style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            if let message = problem ?? chat.error {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(M.sans(12.5)).foregroundStyle(M.warning)
                    .padding(.leading, 10)
            }
            VStack(alignment: .leading, spacing: 2) {
                // 待发的附件：文字上面一排方的缩略图（同 Claude / Codex），不是一枚枚文件条。
                if !files.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(files) { pending in
                                MobileConsolePendingTile(pending: pending) {
                                    files.removeAll { $0.id == pending.id }
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 10)
                    }
                    .scrollIndicators(.never)
                }
                TextField(String(localized: "给 Claude 发消息…", comment: "控制台聊天输入框的占位"), text: $text, axis: .vertical)
                    .font(M.sans(16)).foregroundStyle(M.text)
                    .lineLimit(1...6)
                    .focused(focused)
                    // 粘贴图片、文件（长按菜单、键盘上的「粘贴自截屏」、⌘V）变成附件；文字照常进输入框。
                    .background { MobileConsolePasteHook { addPasted($0) } }
                    .padding(.horizontal, 16).padding(.top, 13).padding(.bottom, 4)
                    .onKeyPress(.return, phases: .down) { press in
                        guard press.modifiers.isDisjoint(with: [.shift, .option]) else { return .ignored }
                        send()
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        dismissKeyboard()
                        return .handled
                    }
                HStack(spacing: 2) {
                    attachMenu
                    Spacer(minLength: 4)
                    Button(action: send) {
                        // 画出来 34pt 的圆，能点的是 44pt（frame 要在 label 里面才算进点击区）。
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background { Circle().fill(canSend ? accent : M.text4.opacity(0.5)) }
                            .frame(width: M.minTarget, height: M.minTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(MPressStyle())
                    .disabled(!canSend)
                    .accessibilityLabel(Text("发送"))
                }
                .padding(.leading, 2).padding(.trailing, 3).padding(.bottom, 3)
            }
            .mComposerSurface(shape)
            .contentShape(shape)
            .onTapGesture {
                if !focused.wrappedValue { focused.wrappedValue = true }
            }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photos, maxSelectionCount: 6, matching: .images)
        .onChange(of: sendSignal) { _, _ in send() }
        .onChange(of: photos) { _, picked in
            guard !picked.isEmpty else { return }
            photos = []
            Task { await addPhotos(picked) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { await addFiles(urls) }
        }
    }

    private var attachMenu: some View {
        MMenu {
            Button { pasteFromClipboard() } label: {
                Label(String(localized: "从剪贴板粘贴"), systemImage: "doc.on.clipboard")
            }
            Button { pickingPhotos = true } label: {
                Label(String(localized: "照片", comment: "控制台聊天：附加照片"), systemImage: "photo")
            }
            Button { importing = true } label: {
                Label(String(localized: "文件", comment: "控制台聊天：附加文件"), systemImage: "doc")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(M.text2)
                .frame(width: M.minTarget, height: M.minTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("添加附件", comment: "控制台聊天：附件按钮"))
    }

    private func dismissKeyboard() {
        focused.wrappedValue = false
    }

    private func send() {
        guard canSend else { return }
        let message = text
        let attached = files.map(\.file)
        sending = true
        problem = nil
        Task {
            if await chat.send(text: message, files: attached) {
                text = ""
                files = []
            }
            sending = false
        }
    }

    private func addPhotos(_ items: [PhotosPickerItem]) async {
        for item in items {
            // 解码、缩放、压 JPEG 不在主线程（一张原图要几百毫秒，一次最多 6 张）。
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let jpeg = await MobileConsoleImageEncoding.jpeg(from: data) else {
                problem = String(localized: "有一张照片读不出来", comment: "控制台聊天：照片读取失败")
                continue
            }
            append(RemoteConsoleRequest.File(name: "IMG-\(String(UUID().uuidString.prefix(6))).jpg", data: jpeg))
        }
    }

    /// 附件菜单「从剪贴板粘贴」：图片、在「文件」里拷贝的文件加成附件；只有文字就接到输入框里（同终端键盘条的粘贴）。
    /// 只看类型决定走哪条，读内容时系统照常问「允许粘贴」。
    private func pasteFromClipboard(_ board: UIPasteboard = .general) {
        let attachments = board.itemProviders.filter { MobileConsolePaste.isAttachment($0.registeredTypeIdentifiers) }
        if !attachments.isEmpty {
            addPasted(attachments)
        } else if board.hasStrings, let pasted = board.string, !pasted.isEmpty {
            text += pasted
            focused.wrappedValue = true
        } else {
            problem = String(localized: "剪贴板里没有可以粘贴的内容")
        }
    }

    /// 粘贴进来的图片、文件（剪贴板或输入框的粘贴）加成待发的附件。
    private func addPasted(_ providers: [NSItemProvider]) {
        Task {
            for provider in providers {
                switch await MobileConsolePaste.read(provider, limit: RemoteConsoleLimits.attachmentBytes) {
                case .success(.image(let jpeg)):
                    append(RemoteConsoleRequest.File(name: "IMG-\(String(UUID().uuidString.prefix(6))).jpg", data: jpeg))
                case .success(.file(let name, let data)):
                    append(RemoteConsoleRequest.File(name: name, data: data))
                case .failure(.unreadableImage):
                    problem = String(localized: "有一张照片读不出来", comment: "控制台聊天：照片读取失败")
                case .failure(.unreadableFile(let name)):
                    problem = name.isEmpty ? String(localized: "无法读取这个文件")
                        : String(localized: "读不出「\(name)」", comment: "控制台聊天：附件读取失败")
                case .failure(.tooLarge(let name)):
                    problem = tooLarge(name)
                }
            }
        }
    }

    private func addFiles(_ urls: [URL]) async {
        for url in urls {
            switch await MobileConsoleFileReading.read(url, limit: RemoteConsoleLimits.attachmentBytes) {
            case .success(let data):
                append(RemoteConsoleRequest.File(name: url.lastPathComponent, data: data))
            case .failure(.tooLarge):
                problem = tooLarge(url.lastPathComponent)
            case .failure(.unreadable):
                problem = String(localized: "读不出「\(url.lastPathComponent)」", comment: "控制台聊天：附件读取失败")
            }
        }
    }

    private func append(_ file: RemoteConsoleRequest.File) {
        guard file.data.count <= RemoteConsoleLimits.attachmentBytes else {
            problem = tooLarge(file.name)
            return
        }
        problem = nil
        let pending = MobileConsolePendingFile(file: file)
        files.append(pending)
        guard pending.isImage else { return }
        Task {
            guard let thumbnail = await MobileConsolePendingFile.thumbnail(file.data),
                  let index = files.firstIndex(where: { $0.id == pending.id }) else { return }
            files[index].thumbnail = thumbnail
        }
    }

    private func tooLarge(_ name: String) -> String {
        String(localized: "「\(name)」太大了，从手机最多发 \(RemoteConsoleLimits.attachmentBytes / 1_000_000) MB",
               comment: "iOS 控制台：附件超过上限")
    }
}

/// 输入区里待发的一个附件。线格式 `RemoteConsoleRequest.File` 没有 id，这里另给一个，删掉一个时别的不换身份。
struct MobileConsolePendingFile: Identifiable {
    let id = UUID()
    let file: RemoteConsoleRequest.File
    /// 图片的缩略图，加进来之后在主线程外解好再填上；解好之前、不是图片时画文件块。
    var thumbnail: UIImage?

    var isImage: Bool {
        ConsoleWire.attachmentKind(forMime: ConsoleWire.mimeType(forName: file.name)) == ConsoleWire.AttachmentKind.image
    }

    /// 缩到长边 240 像素（72pt 的方块，3 倍屏）。声明的像素太多的不解（`RemoteImageGuard`）。
    @concurrent
    nonisolated static func thumbnail(_ data: Data) async -> UIImage? {
        RemoteImageGuard.decode(data, maxPixelSize: 240).map { UIImage(cgImage: $0) }
    }
}

/// 输入区里待发的一个附件：一块方的缩略图。图片铺满裁方，别的文件画图标、文件名与扩展名；右上角一直有移除钮
///（手机上没有悬停）。
struct MobileConsolePendingTile: View {
    let pending: MobileConsolePendingFile
    let onRemove: () -> Void

    /// 边长。
    static let side: CGFloat = 72

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Group {
            if let thumbnail = pending.thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: Self.side, height: Self.side)
                    .clipped()
            } else {
                fileFace
            }
        }
        .frame(width: Self.side, height: Self.side)
        .clipShape(shape)
        .overlay { shape.strokeBorder(M.border) }
        .overlay(alignment: .topTrailing) {
            // 画出来 20pt 的圆，能点的是 36pt 见方的右上角（再大就盖住整块了）。
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background { Circle().fill(.black.opacity(0.6)) }
                    .padding(5)
                    .frame(width: 36, height: 36, alignment: .topTrailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MPressStyle())
            .accessibilityLabel(Text("移除「\(pending.file.name)」", comment: "控制台聊天：移除待发的附件"))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: pending.file.name))
    }

    private var fileFace: some View {
        let name = pending.file.name as NSString
        return VStack(alignment: .leading, spacing: 0) {
            Image(systemName: pending.isImage ? "photo" : "doc")
                .font(.system(size: 15)).foregroundStyle(M.text3)
            Spacer(minLength: 4)
            Text(verbatim: name.deletingPathExtension)
                .font(M.sans(11)).foregroundStyle(M.text)
                .lineLimit(2).truncationMode(.middle)
            if !name.pathExtension.isEmpty {
                Text(verbatim: name.pathExtension.uppercased())
                    .font(M.sans(9.5, weight: .medium)).foregroundStyle(M.text4)
                    .lineLimit(1)
                    .padding(.top, 1)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// 读用户挑的文件：先看大小（超过上限就不读，免得把一整个视频读进内存），读在主线程外。
nonisolated enum MobileConsoleFileReading {
    enum Failure: Error, Equatable {
        case tooLarge
        case unreadable
    }

    @concurrent
    static func read(_ url: URL, limit: Int) async -> Result<Data, Failure> {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
            return .failure(.tooLarge)
        }
        guard let data = try? Data(contentsOf: url) else { return .failure(.unreadable) }
        // 拿不到大小（某些文件提供者）时读完再核一次。
        return data.count > limit ? .failure(.tooLarge) : .success(data)
    }
}

/// 照片转 JPEG（长边超过 2048 先缩）；还超过上限就再压一档。
nonisolated enum MobileConsoleImageEncoding {
    static let maxSide: CGFloat = 2048

    @concurrent
    static func jpeg(from data: Data) async -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let longest = max(image.size.width, image.size.height)
        let scale = longest > maxSide ? maxSide / longest : 1
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        for quality in [0.85, 0.7, 0.5] as [CGFloat] {
            if let jpeg = resized.jpegData(compressionQuality: quality), jpeg.count <= RemoteConsoleLimits.attachmentBytes {
                return jpeg
            }
        }
        return nil
    }
}
