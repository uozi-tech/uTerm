import Foundation
import os

/// 回到主线程做一件事（两端共用）：已经在主线程上就当场做——主线程上喂的字节（测试直接喂、`clearOutput`）要当场看到
/// 结果；否则排进主队列。主队列是 FIFO：同一条线程先后排进去的事（击键、终端应答、影子的事件）到主线程上也是这个先后，
/// 所以别换成 `Task { @MainActor in }`（不保证先后）。
nonisolated enum TerminalMainHop {
    static func run(_ body: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(body) }
        }
    }
}

/// 影子终端的事件怎么处理，两端共用这一份：程序状态（OSC 7501 / OSC 133 A）进 `ProgramStatusTracker` 与记账副本、
/// 查询的应答、历史字节、远控镜像。平台那边只接出口：要不要提醒人（Mac 发系统通知、iOS 不发）、标题、通知、响铃、
/// 未知 OSC。
///
/// 规则：
/// - **记账副本**（`journal`，存进 holder 检查点）在喂字节的那条线程上、解析到那个序列时当场更新，历史字节也记：
///   它要和字节位置严格对应。界面那份 `tracker` 在主线程上，晚一点。
/// - **历史字节**（`ShadowTerminal.feed(_:asHistory:)`，重启后接回时 holder 留着的那段）：只把状态记进 `tracker`
///   （检查点之后、重启之前的变化就在这段里，一直 working 的程序接回后不会再报一次），不应答、不提醒、不交给平台。
/// - **远控镜像**（主控端，`isMirror`）：被控的那台 Mac 自己解析状态、回答查询、发通知，经远控协议推过来。这里再处理
///   一遍，应答就成了那边程序收到的多余输入、通知会在两台机器上各弹一次。所以状态、查询、提示符、通知一律不处理；
///   标题、响铃、未知 OSC 照常交给平台。
/// - 查询的应答用 uTerm 自己那条最短的（`ProgramStatusTracker.queryReply`，缺省即全部支持），不用引擎拟的那条。
/// - **查询当场答**（平台接了 `answerQueries(through:)` 时）：在喂字节的那条线程上、解析到查询时就排进输入通道，不回主线程。
///   程序常在查询后面跟一个 DA1 当兜底（Claude Code 启动时的探测），DA1 归 surface 答，在 IO 线程上直接进输入通道；
///   7501 的回答要是先回主线程，主线程一忙就排到 DA1 后面，Claude Code 认定终端不支持程序状态、整个会话不再报
///   （uTerm 认不出 Agent，本机终端里 ⌘V 贴图没反应）。影子先于 surface 吃到这段字节，当场答就一定在前面。
@MainActor
final class TerminalEventRouter {
    private(set) var tracker = ProgramStatusTracker()
    /// 程序状态的记账副本，见类型注释。
    let journal = ProgramStatusJournal()

    /// 此刻是不是远控镜像的主控端（后端 `mirrorsRemoteGrid`）。
    var isMirror: () -> Bool = { false }
    /// 用户此刻正看着这条会话：结果不用再提醒。
    var isLooking: () -> Bool = { false }
    /// 发给程序的字节（7501 查询的应答），和键盘输入走同一条通道。
    var sendToProgram: (Data) -> Void = { _ in }
    /// 值得打断用户：程序卡住等人，或做完 / 出错了而用户没在看。
    var onAttention: (ProgramStatusRecord) -> Void = { _ in }
    /// 收到一条状态上报（处理之前）。
    var onReport: () -> Void = {}
    /// `tracker` 变了：平台把它发布到界面上。
    var onStatusChanged: () -> Void = {}
    /// 不归这里管的实时事件：标题、通知（镜像时不给）、响铃、未知 OSC。
    var onEvent: (ShadowTerminal.Event) -> Void = { _ in }
    /// 查询当场答走的输入通道（见类型注释）。没接时照旧回主线程经 `sendToProgram` 答。
    private nonisolated let querySink = OSAllocatedUnfairLock<TerminalInputSink?>(initialState: nil)

    /// 查询在喂字节的那条线程上当场排进 `sink`（和 `sendToProgram` 是同一条输入通道）。远控镜像由 `sink` 拒掉。
    nonisolated func answerQueries(through sink: TerminalInputSink) {
        querySink.withLock { $0 = sink }
    }

    /// 接到影子终端上（替换它原来的事件出口）。
    nonisolated func install(on shadow: ShadowTerminal) {
        shadow.setEventHandler { [weak self, journal, querySink] event, isHistory in
            journal.receive(event)
            var answered = false
            if !isHistory, case .programStatusQuery = event, let sink = querySink.withLock({ $0 }) {
                answered = sink.answerProgramStatusQuery(Data(ProgramStatusTracker.queryReply))
            }
            TerminalMainHop.run { self?.route(event, isHistory: isHistory, queryAnswered: answered) }
        }
    }

    /// `queryAnswered`：这条查询已经在喂字节的线程上答过了。
    func route(_ event: ShadowTerminal.Event, isHistory: Bool, queryAnswered: Bool = false) {
        if isHistory {
            switch event {
            case .programStatus(let message): _ = tracker.receive(message, isLooking: false)
            case .promptStarted: tracker.promptStarted()
            default: break
            }
            return
        }
        switch event {
        case .programStatus(let message):
            guard !isMirror() else { return }
            apply(message)
        case .programStatusQuery:
            guard !isMirror(), !queryAnswered else { return }
            apply(.query)
        case .promptStarted:
            guard !isMirror() else { return }
            tracker.promptStarted()
            onStatusChanged()
        case .notification:
            guard !isMirror() else { return }
            onEvent(event)
        case .titleChanged, .bell, .unknownOSC:
            onEvent(event)
        }
    }

    /// 一条状态消息（`isLooking` 不给就问 `isLooking()`）。
    func apply(_ message: ProgramStatusMessage, isLooking looking: Bool? = nil) {
        if case .report = message { onReport() }
        let looking = looking ?? isLooking()
        switch tracker.receive(message, isLooking: looking) {
        case .none: break
        case .reply: sendToProgram(Data(ProgramStatusTracker.queryReply))
        case .attention(let record): onAttention(record)
        }
        // 用户正看着：结果当场算看过了，记账副本同步。
        if looking, case .report = message { journal.acknowledgeResults() }
        onStatusChanged()
    }

    /// 用户看到结果了：`done` / `error` 不再上标签。
    func acknowledgeResults() {
        tracker.acknowledgeResults()
        journal.acknowledgeResults()
        onStatusChanged()
    }

    /// 连接没了，上面跑的程序也不再有状态可言。
    func reset() {
        tracker.reset()
        journal.current = ProgramStatusTracker()
        onStatusChanged()
    }

    /// 接回时从检查点还原（不发布：接回完由调用方统一发布）。
    func restore(_ status: ProgramStatusTracker) {
        tracker = status
        journal.current = status
    }

    /// 接回时检查点里存着的程序状态（`ProgramStatusJournal.encoded`）。在喂字节的那条线程上调，排在检查点之后的历史字节
    /// 之前：记账副本当场换，界面那份排进主队列（和随后历史字节里的状态事件同一个先后）。
    nonisolated func restoreFromCheckpoint(_ data: Data) {
        guard let status = ProgramStatusJournal.decode(data) else { return }
        journal.current = status
        TerminalMainHop.run { [weak self] in
            self?.tracker = status
            self?.onStatusChanged()
        }
    }

    /// 接回时问到前台在跑 `name`，而检查点里没有状态（见 `ProgramStatusTracker.presumedProgram`）。
    func presumeRunningProgram(_ name: String) {
        tracker.presumeRunningProgram(name)
        journal.presumeRunningProgram(name)
    }
}
