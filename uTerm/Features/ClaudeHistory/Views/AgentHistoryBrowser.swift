import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit
import UniformTypeIdentifiers

/// 在 Code 标签页里跑着的会话（`CodeTabModel.runs`）：不另起一块「正在运行」，列表里有它那份记录的就在那份记录平常的
/// 位置（置顶了在「置顶」，否则在它那一组），行上是它此刻的状态（`CodeRunStatus`）；列表里没有记录的（还没对上记录的
/// 新会话等）放在它那一组的最上面，对不上任何一组的在列表最顶上。规则见 `AgentHistoryRunPlacement`。独立的历史窗口没有。
struct AgentHistoryRunning {
    /// 在 Code 标签页里跑着（或已结束、留着画面）的会话，按起来的先后。
    let rows: () -> [AgentHistoryRunRow]
    let onSelect: (UUID) -> Void
    /// 行上的操作（右键菜单、悬停的 ×）。nil = 没有（只能点一下回到它）。
    var actions: AgentHistoryRunActions? = nil
    /// 一行下面缩进着的：主会话派出的任务。按跑着的会话认，没在跑的按记录的路径认。
    var children: () -> AgentHistoryRunChildren = { .init() }
}

/// 主会话派出的任务放在哪一行下面。
struct AgentHistoryRunChildren {
    var byRun: [UUID: [AgentHistoryRunRow]] = [:]
    var byPath: [String: [AgentHistoryRunRow]] = [:]

    func rows(run: UUID?, path: String?) -> [AgentHistoryRunRow] {
        run.flatMap { byRun[$0] } ?? path.flatMap { byPath[$0] } ?? []
    }
}

/// 跑着的会话那一行的操作（右键菜单与悬停的 ×）。
struct AgentHistoryRunActions {
    /// 「结束会话」（右键菜单与悬停的 ×）。前台还有程序在跑时先问，由宿主管。
    let end: (UUID) -> Void
    /// 「查看记录」：有记录的会话右边看它的记录。
    let showRecord: (UUID) -> Void
    /// 「返回终端」：右边正看着它的记录时回到它的终端。
    let showTerminal: (UUID) -> Void
    /// 「移到新标签页」；nil = 不出这一项。
    let moveToTab: ((UUID) -> Void)?
}

/// 一个跑着的会话。列表里有它那份记录的，那一行（在置顶或它那一组里）画成跑着的样子；没有的（还没写出记录的新会话）
/// 在列表最顶上，写标题与目录。行上的状态见 `AgentHistoryRunStatus`。
struct AgentHistoryRunRow: Identifiable {
    let id: UUID
    let title: String
    let tool: AgentHistoryTool
    let directory: String
    let isSelected: Bool
    /// 对上的记录；新会话还没对上为 nil。
    let path: String?
    let status: AgentHistoryRunStatus
    /// 右边正看着它的记录（右键菜单里是「返回终端」，否则「查看记录」）。
    var showsRecord = false
    /// 能切到看它的记录（`CodeTabModel.canShowRecord`）：右键菜单里出不出「查看记录」。
    var canShowRecord = false
    /// 在终端里跑（能移到新标签页）。经 `agentd` 跑的没有终端。
    var hasTerminal = true
    /// 派出的任务：缩进显示，行尾写工具与状态。
    var task: AgentdTask? = nil
}

/// 一个跑着的会话此刻的状态（规则见 `CodeRunStatus`）。`read` 在显示它的那一小块视图里调：状态变了只重画那一行，
/// 不让整个列表重算。
struct AgentHistoryRunStatus {
    let read: @MainActor () -> CodeRunStatus
}

/// 历史会话的内容：左边会话列表（可拖宽），右边选中会话的对话。独立的历史窗口用它；Code 标签页另摆（`CodeTabView`），
/// 用的是同样的列表与对话。
struct AgentHistoryBrowser: View {
    let history: AgentHistoryModel
    let onResume: (AgentHistorySessionFile) -> Void
    var newSession: AgentHistoryNewSession? = nil
    var reveal: AgentHistoryReveal? = nil

    @Environment(\.scenePhase) private var scenePhase
    /// 列表的宽度：外面给了就记在外面（Code 模式换主机时不变），没给记在这里。
    @State private var ownWidth: Double
    private let externalWidth: Binding<Double>?
    private var sidebarWidth: Binding<Double> { externalWidth ?? $ownWidth }

    /// 列表的宽度范围；窗口窄时上限再收，给对话留出 `minimumDetailWidth`。
    static let sidebarRange = 220.0...420.0
    static let minimumDetailWidth = 420.0

    init(history: AgentHistoryModel, onResume: @escaping (AgentHistorySessionFile) -> Void,
         newSession: AgentHistoryNewSession? = nil, reveal: AgentHistoryReveal? = nil,
         sidebarWidth: Binding<Double>? = nil) {
        self.history = history
        self.onResume = onResume
        self.newSession = newSession
        self.reveal = reveal
        externalWidth = sidebarWidth
        _ownWidth = State(initialValue: 300)
    }

    var body: some View {
        GeometryReader { proxy in
            let upper = max(Self.sidebarRange.lowerBound,
                            min(Self.sidebarRange.upperBound, Double(proxy.size.width) - Self.minimumDetailWidth))
            HStack(spacing: 0) {
                AgentHistorySessionList(history: history, newSession: newSession, reveal: reveal, onResume: onResume)
                    .frame(width: min(max(sidebarWidth.wrappedValue, Self.sidebarRange.lowerBound), upper))
                ColumnResizer(width: sidebarWidth, range: Self.sidebarRange.lowerBound...upper, sign: 1)
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // 实时跟随只在看得见时查：窗口关了、缩进程序坞 / App 隐藏（场景进了后台）、切走了模式就停，回来马上查一次。
        .onAppear { history.setTranscriptVisible(scenePhase != .background) }
        .onDisappear { history.setTranscriptVisible(false) }
        .onChange(of: scenePhase) { _, phase in history.setTranscriptVisible(phase != .background) }
    }

    @ViewBuilder private var detail: some View {
        if history.transcript != nil {
            AgentHistoryTranscriptStack(history: history, onResume: onResume)
        } else {
            AgentHistorySelectPrompt(history: history)
        }
    }
}

/// 还没选会话时右边的空态。
struct AgentHistorySelectPrompt: View {
    let history: AgentHistoryModel

    var body: some View {
        AgentHistoryStateView(icon: .conversation, title: String(localized: "选择一个会话"),
                              detail: AgentHistoryText.selectSessionDetail(tools: listedTools))
    }

    private var listedTools: [AgentHistoryTool] {
        history.availableTools.isEmpty ? history.configuredTools : history.availableTools
    }
}

/// 选中会话的只读对话：主对话与点进去的一层层子代理记录都挂着，只露出最里面那层（返回上一层时滚动位置、展开的块都还在）。
struct AgentHistoryTranscriptStack: View {
    let history: AgentHistoryModel
    let onResume: (AgentHistorySessionFile) -> Void
    /// 这个会话正在 Code 标签页里跑着：「继续这个会话」的位置换成「返回终端」（`onResume` 回到它的终端）。
    var isRunning: (AgentHistorySessionFile) -> Bool = { _ in false }

    /// 上一次画出来的那几层。换了一份对话、新的第一页还没读回来时接着画它，不先换成「读取中」那一行再换成内容
    ///（本机读第一页只要二三十毫秒，中间那一下看着就是闪）。
    @State private var presented: [AgentTranscriptModel] = []
    /// 等过头了的那一份：读得慢（SSH 主机、断线）就照常露出「读取中」，不一直停在旧的上面。
    @State private var waitedOut: ObjectIdentifier?

    /// 新的一份最多等这么久。
    static var holdLimit: Duration { .milliseconds(150) }

    var body: some View {
        if let current = history.transcript {
            let isHolding = Self.holds(presented: presented.first, current: current, waitedOut: waitedOut)
            let levels = isHolding ? presented : [current] + history.subagentStack
            stack(levels)
                // 旧的那份只是垫着：不接点按（「继续这个会话」会开错会话）。
                .allowsHitTesting(!isHolding)
                .task(id: ObjectIdentifier(current)) {
                    guard (try? await Task.sleep(for: Self.holdLimit)) != nil else { return }
                    if isHolding, !current.hasFirstPage { waitedOut = ObjectIdentifier(current) }
                }
                .onChange(of: isHolding ? [] : levels.map(ObjectIdentifier.init), initial: true) { _, shown in
                    if !shown.isEmpty { presented = levels }
                }
        } else {
            // 没有选中的了：垫着的那份不留，之后再选一份时不拿它出来垫。
            Color.clear.frame(width: 0, height: 0).onAppear { presented = [] }
        }
    }

    /// 要不要接着画上一份：换了主对话、新的第一页还没回来也没出错、还没等过头。
    static func holds(presented: AgentTranscriptModel?, current: AgentTranscriptModel, waitedOut: ObjectIdentifier?) -> Bool {
        guard let presented, presented !== current else { return false }
        return awaitsFirstPage(current, waitedOut: waitedOut)
    }

    /// 这一份还值得等：第一页没回来、没出错、还没等过头。Code 标签页从终端 / 控制台切到记录时也按它等（`CodeTabDetailHold`）。
    static func awaitsFirstPage(_ transcript: AgentTranscriptModel, waitedOut: ObjectIdentifier?) -> Bool {
        !transcript.hasFirstPage && transcript.errorMessage == nil && waitedOut != ObjectIdentifier(transcript)
    }

    @ViewBuilder private func stack(_ levels: [AgentTranscriptModel]) -> some View {
        if let transcript = levels.first {
            let top = levels.last?.path
            ZStack {
                ForEach(levels, id: \.path) { level in
                    let isTop = level.path == top
                    AgentTranscriptPane(transcript: level,
                                        metadata: history.metadata[level.file.path],
                                        canResume: history.resumeCommand(for: level.file) != nil,
                                        isRunning: level.subagent == nil && isRunning(level.file),
                                        onResume: { onResume(level.file) },
                                        onBack: level.subagent == nil ? nil : { history.closeSubagent() },
                                        onOpenSubagent: { history.openSubagent($0) },
                                        onJumpToLatest: { history.jumpToLatest() },
                                        continuation: level.subagent == nil ? history.continuationLink(of: level.file) : nil,
                                        onOpenPart: { history.select($0) })
                        .opacity(isTop ? 1 : 0)
                        .allowsHitTesting(isTop)
                        .accessibilityHidden(!isTop)
                }
            }
            // 换了一份对话（含「跳到最新」把从命中处打开的换成从末尾打开的）就是新的视图：滚动位置、展开的块重来。
            .id(ObjectIdentifier(transcript))
        }
    }
}

// MARK: - 对话

struct AgentTranscriptPane: View {
    let transcript: AgentTranscriptModel
    let metadata: AgentHistorySessionMetadata?
    let canResume: Bool
    /// 这个会话正在 Code 标签页里跑着：按钮是「返回终端」。
    var isRunning = false
    let onResume: () -> Void
    /// 子代理的记录：回到上一层。主对话为 nil。
    var onBack: (() -> Void)? = nil
    var onOpenSubagent: (AgentSubagentLink) -> Void = { _ in }
    /// 从搜索命中处打开的：换回从末尾打开。
    var onJumpToLatest: () -> Void = {}
    /// 这份记录是「接着往下聊」串起来的几份之一：顶上给一条，能翻到之前 / 后来那段（见 `AgentHistoryContinuation`）。
    var continuation: AgentHistoryContinuation.Link? = nil
    var onOpenPart: (AgentHistorySessionFile) -> Void = { _ in }

    @Environment(\.agentHistoryHeaderDivider) private var showsHeaderDivider
    @Environment(\.agentHistoryContinuesInline) private var continuesInline

    var body: some View {
        VStack(spacing: 0) {
            header
            if showsHeaderDivider { Rectangle().fill(UD.border).frame(height: 1) }
            AgentTranscriptBanners(transcript: transcript, continuation: continuation,
                                   onJumpToLatest: onJumpToLatest, onOpenPart: onOpenPart)
            // 整份记录画成一个 Metal 文档（读取中、出错、没有可显示的消息是文档最上最下那一行）。
            AgentTranscriptMetalMessages(transcript: transcript, onOpenSubagent: onOpenSubagent)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            if let onBack {
                Button(action: onBack) {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.udPlain)
                .iconButtonHover(cornerRadius: 6)
                .help(AgentHistoryText.backToParent)
                .accessibilityLabel(Text(AgentHistoryText.backToParent))
            }
            AgentTranscriptTitleBlock(transcript: transcript, metadata: metadata)
            Spacer(minLength: 8)
            Menu {
                AgentTranscriptCopyItems(transcript: transcript)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 28, height: 26)
            .help(String(localized: "拷贝"))
            // 子代理的记录只读：不能单独继续。
            if transcript.subagent == nil, isRunning {
                UDButton(title: AgentHistoryText.backToTerminal, systemImage: "terminal", action: onResume)
                    .help(String(localized: "这个会话正在这个标签页里运行，回到它的终端",
                                 comment: "Code 标签页：看记录时回到正在跑的那个终端"))
            } else if transcript.subagent == nil {
                // 下面有输入框的直接说就行，不要这个按钮。
                if !continuesInline(transcript.file) {
                    UDButton(title: String(localized: "继续这个会话"), systemImage: "play.fill", action: onResume)
                        .disabled(!canResume)
                        .help(AgentHistoryText.resumeHelp(transcript.file.tool, canResume: canResume))
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 52)
    }
}


extension EnvironmentValues {
    /// 会话列表、对话记录顶上那一行下面画不画横线。Code 标签页里不画（侧栏与右边的标题行连成一片）；
    /// 独立的历史会话窗口照旧画。
    @Entry var agentHistoryHeaderDivider = true
    /// 这份记录下面有输入框、直接输入就能续接（本机的 Code）：标题行上不出「继续这个会话」。
    @Entry var agentHistoryContinuesInline: (AgentHistorySessionFile) -> Bool = { _ in false }
}

/// 会话列表顶部的尺寸。单独放：列表是泛型（`TopSection`），泛型类型里不能有静态存储属性，外面也不用写泛型参数。
enum AgentHistorySessionListMetrics {
    /// 顶上那一行控件的高度（搜索框的高度）。
    static let controlRowHeight: CGFloat = 32
    static let headerVerticalPadding: CGFloat = 6
    /// 列表顶部那一行的高度（不算分隔线）。Code 标签页右边跑着的会话顶上那一条与它等高，中间的竖线上下贯通。
    static let headerHeight: CGFloat = controlRowHeight + headerVerticalPadding * 2
}
