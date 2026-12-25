import Foundation
import Observation

/// Code 里的一个聊天：经 `agentd` 跑着的编码工具会话。一个会话一个 `agentd` 进程，关掉连接它就退出。
///
/// 对话内容只在内存里；历史由编码工具自己写记录，之后从历史侧栏打开、续接（`nativeSessionID`）。
@MainActor
@Observable
final class AgentdSession: Identifiable {
    nonisolated enum Phase: Equatable, Sendable {
        case connecting
        /// 等着用户说话。
        case idle
        case running
        /// 点了停止，等它收尾。
        case cancelling
        /// 断开了，不会再有新内容。带一句原因；用户自己结束的为 nil。
        case ended(String?)
    }

    /// 一轮：用户说的一句，和 Agent 为它做的事。
    struct Turn: Identifiable {
        let id: String
        let prompt: String
        var transcript = AgentdTranscript()
        /// 末尾的一句状态（停止、出错）。
        var note: AgentTranscriptStatusLine?
    }

    typealias Connect = @MainActor () async throws -> AgentdSocket

    let id = UUID()
    let tool: AgentHistoryTool
    let directory: String
    /// nil = 编码工具自己的缺省。
    let model: String?
    private(set) var title: String?
    private(set) var phase = Phase.connecting
    /// 续接的会话：之前的记录（只读），往上翻再往前读。
    private(set) var earlier: [AgentTranscriptItem] = []
    private(set) var reachedStart = true
    private(set) var turns: [Turn] = []
    private(set) var approvals: [AgentdApproval] = []
    /// 编码工具自己的会话 ID。新会话说了第一句话之后才有。
    private(set) var nativeSessionID: String?

    @ObservationIgnored private let connect: Connect
    @ObservationIgnored private let writers: AgentSessionWriters
    @ObservationIgnored private let paging: (any AgentTranscriptPaging)?
    @ObservationIgnored private let onNativeSession: @MainActor (String) -> Void
    @ObservationIgnored private var client: AgentdClient?
    @ObservationIgnored private var sessionID = ""
    @ObservationIgnored private var isLoadingEarlier = false
    @ObservationIgnored private var nextTurn = 0

    /// - Parameters:
    ///   - resuming: 续接哪个会话（编码工具的会话 ID）；调用方已经替它占住（`AgentSessionWriters.claim`）。nil = 新会话。
    ///   - paging: 续接的那份记录怎么读。
    ///   - onNativeSession: 知道会话 ID 了（新会话第一次说话之后）。
    init(tool: AgentHistoryTool, directory: String, title: String? = nil, model: String? = nil, resuming: String? = nil,
         paging: (any AgentTranscriptPaging)? = nil, writers: AgentSessionWriters = .shared,
         onNativeSession: @escaping @MainActor (String) -> Void = { _ in }, connect: @escaping Connect) {
        self.tool = tool
        self.directory = directory
        self.title = title
        self.model = model
        nativeSessionID = resuming
        self.paging = paging
        self.writers = writers
        self.onNativeSession = onNativeSession
        self.connect = connect
        reachedStart = paging == nil
    }

    var isEnded: Bool { if case .ended = phase { true } else { false } }
    var isBusy: Bool { phase == .running || phase == .cancelling }
    var canSend: Bool { phase == .idle }

    /// 关掉它之前要不要问（同终端：前台有程序在跑才问）。
    var activity: TerminalActivity { isBusy ? .running(tool.displayName) : .idle }

    // MARK: 起止

    func start() async {
        // 先读之前的记录：发了话记录就变长了，那时候再从末尾读会和这里的重复。
        if earlier.isEmpty { await loadEarlier() }
        await open()
    }

    /// 断开之后再连一次，接着同一个会话。
    func reconnect() async {
        guard isEnded else { return }
        if let nativeSessionID, !writers.claim(.init(tool: tool, sessionID: nativeSessionID.lowercased()), for: id) {
            phase = .ended(AgentSessionText.busyInChat)
            return
        }
        phase = .connecting
        await open()
    }

    private func open() async {
        guard phase == .connecting else { return }
        do {
            let socket = try await connect()
            guard phase == .connecting else { return socket.close() }
            let client = AgentdClient(socket: socket)
            self.client = client
            client.onEvent = { [weak self] in self?.receive($0) }
            client.onEnd = { [weak self, weak client] failure in
                guard let self, let client, self.client === client else { return }
                self.end(AgentSessionText.message(for: failure))
            }
            try await client.waitUntilReady()
            var params: [String: Any] = ["provider": tool.rawValue, "directory": directory, "approvalMode": "ask"]
            if let model { params["model"] = model }
            if let nativeSessionID { params["nativeSessionId"] = nativeSessionID }
            sessionID = try await client.request(nativeSessionID == nil ? "session.new" : "session.resume", params)
            if phase == .connecting { phase = .idle }
        } catch {
            end(AgentSessionText.message(for: error))
        }
    }

    /// 用户结束它（或者标签页关了）。
    func close() { end(nil) }

    private func end(_ reason: String?) {
        guard !isEnded else { return }
        if isBusy, !turns.isEmpty {
            turns[turns.count - 1].note = .init(text: AgentSessionText.interrupted, symbol: "exclamationmark.triangle", isError: true)
        }
        approvals = []
        phase = .ended(reason)
        writers.release(chat: id)
        let client = client
        self.client = nil
        client?.close()
    }

    // MARK: 说话

    /// 发一句。此刻不能发（还没连上、上一轮没完）为 false，调用方留着输入框里的字。
    @discardableResult
    func send(_ text: String) -> Bool {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend, !prompt.isEmpty, let client else { return false }
        nextTurn += 1
        turns.append(Turn(id: "turn-\(nextTurn)", prompt: prompt))
        if title == nil { title = ClaudeSessionScan.singleLine(prompt, limit: 60) }
        phase = .running
        Task {
            do {
                try await client.request("turn.send", ["sessionId": sessionID, "prompt": prompt])
            } catch AgentdWire.Failure.rejected(_, let message) {
                finishTurn(note: .init(text: message, symbol: "exclamationmark.triangle", isError: true))
            } catch {} // 断开由 `onEnd` 收尾。
        }
        return true
    }

    /// 停下这一轮。输出到一半的留着。
    func cancel() {
        guard phase == .running, let client else { return }
        phase = .cancelling
        Task {
            // 这时刚好自己跑完了会被拒绝，`turn.finished` 已经在路上。
            _ = try? await client.request("turn.cancel", ["sessionId": sessionID])
        }
    }

    /// 答一张审批卡。先收起卡片：连点两下只答一次。
    func answer(_ approvalID: String, allow: Bool) {
        guard let client, let index = approvals.firstIndex(where: { $0.id == approvalID }) else { return }
        let approval = approvals.remove(at: index)
        Task {
            // 被拒绝 = 已经失效（这一轮刚取消）。
            _ = try? await client.request("approval.respond", [
                "sessionId": sessionID, "approvalId": approvalID, "response": approval.response(allow: allow),
            ])
        }
    }

    /// 卡片上给用户看的内容：请求里没写的（Codex 改文件）到这一轮的工具调用里找。
    func detail(of approval: AgentdApproval) -> String {
        if !approval.detail.isEmpty { return approval.detail }
        return approval.toolItemID.flatMap { turns.last?.transcript.toolTargets[$0] } ?? ""
    }

    private func receive(_ event: AgentdWire.Event) {
        switch event {
        case .opened(let native):
            nativeSessionID = native
            // 新会话的 ID 是刚生成的，不会有别人占着。
            _ = writers.claim(.init(tool: tool, sessionID: native.lowercased()), for: id)
            onNativeSession(native)
        case .updated(_, let transcript):
            guard isBusy, !turns.isEmpty else { return }
            turns[turns.count - 1].transcript = transcript
        case .approvalRequested(let approval):
            approvals.append(approval)
        case .approvalExpired(let id):
            approvals.removeAll { $0.id == id }
        case .finished(_, let result):
            guard isBusy, !turns.isEmpty else { return }
            // 取消、出错的最后一份可能是空的：留着已经显示出来的。
            if result.status == .completed || !result.transcript.items.isEmpty {
                turns[turns.count - 1].transcript = result.transcript
            }
            switch result.status {
            case .completed: finishTurn(note: nil)
            case .cancelled: finishTurn(note: .init(text: AgentSessionText.stopped, symbol: "stop.circle"))
            case .failed:
                finishTurn(note: .init(text: result.errorMessage ?? AgentSessionText.failed,
                                       symbol: "exclamationmark.triangle", isError: true))
            }
        case .ready, .response, .rejected, .unknown:
            break
        }
    }

    private func finishTurn(note: AgentTranscriptStatusLine?) {
        guard isBusy, !turns.isEmpty else { return }
        turns[turns.count - 1].note = note
        approvals = []
        phase = .idle
    }

    // MARK: 之前的记录

    /// 往前读一页续接之前的记录。读不了就当没有更早的：不挡着继续聊。
    func loadEarlier() async {
        guard let paging, !reachedStart, !isLoadingEarlier else { return }
        isLoadingEarlier = true
        defer { isLoadingEarlier = false }
        guard let page = try? await paging.loadPrevious() else {
            reachedStart = true
            return
        }
        earlier = AgentTranscriptAssembler.attachResults(page.items + earlier)
        reachedStart = page.reachedStart
    }
}

/// 聊天里 App 自己说的话。
@MainActor
enum AgentSessionText {
    static var stopped: String { String(localized: "已停止", comment: "Code 聊天：用户停下了这一轮") }
    static var failed: String { String(localized: "这一轮没有完成", comment: "Code 聊天：Agent 出错了但没给原因") }
    static var interrupted: String { String(localized: "连接断开，这一轮没有完成", comment: "Code 聊天：执行程序中途退出") }
    static var startInChat: String { String(localized: "用聊天开始", comment: "Code 新会话页：不进终端，在聊天里新开会话") }
    static var resumeInChat: String { String(localized: "用聊天继续", comment: "Code 历史记录：不进终端，在聊天里续接会话") }
    static var busyInChat: String { String(localized: "这个会话正在 Code 的聊天里运行。先结束那个聊天，再继续。") }
    static var busyInTerminal: String { String(localized: "这个会话正在终端里运行。先在终端里退出它，再用聊天继续。") }

    static func message(for error: any Error) -> String {
        switch error as? AgentdWire.Failure {
        case .disconnected?, .notReady?:
            return String(localized: "执行程序意外退出或没有响应。", comment: "Code 聊天断开的原因")
        case .unsupportedVersion?, .malformed?, .lostMessages?, .lineTooLong?:
            return String(localized: "和执行程序的通信出错，已断开。", comment: "Code 聊天断开的原因：协议版本不符或丢了消息")
        case .rejected(_, let message)?:
            return message
        case nil:
            return error.localizedDescription
        }
    }
}
