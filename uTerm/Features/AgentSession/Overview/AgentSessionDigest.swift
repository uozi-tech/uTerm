import Foundation
import Observation

/// 一个会话在总览里要的几样，单独观察：出字时 `AgentdSession.turns` 每 50 毫秒变一次，总览不跟着它重算。
/// `status` 只在换了状态时变（分组、排序看它）；`progress` 至多每秒变一次，只有那一行在看。
@MainActor
@Observable
final class AgentSessionDigest {
    nonisolated enum Kind: Equatable, Sendable {
        /// 等批准、等回答、计划等用户看。
        case waiting
        case failed
        case running
        case idle
    }

    nonisolated struct Status: Equatable, Sendable {
        var kind = Kind.idle
        /// 这个状态从什么时候开始：在跑的是这一轮开始，停下的是最后一轮结束。
        var since: Date?
        /// 最后一次做完的时间；取消的、没做完的不算新结果。
        var resultAt: Date?
    }

    private(set) var status = Status()
    /// 一句话进展；没有为空。
    private(set) var progress = ""
    /// 这个会话留在内存里的几轮改了几个文件。
    private(set) var changedFiles = 0

    static let progressInterval = Duration.seconds(1)
    @ObservationIgnored private var lastProgress: ContinuousClock.Instant?
    @ObservationIgnored private var pending: Task<Void, Never>?

    /// 状态变了：都马上换上。
    func update(_ status: Status, progress: String, changedFiles: Int) {
        pending?.cancel()
        pending = nil
        if self.status != status { self.status = status }
        show(progress, changedFiles)
    }

    /// 还在跑，内容又变了。没到时候的攒着，到点只取那一刻的样子。
    func noteOutput(_ current: @escaping @MainActor () -> (progress: String, changedFiles: Int)?) {
        guard pending == nil else { return }
        let elapsed = lastProgress.map { $0.duration(to: .now) } ?? Self.progressInterval
        pending = Task { [weak self] in
            if elapsed < Self.progressInterval { try? await Task.sleep(for: Self.progressInterval - elapsed) }
            guard !Task.isCancelled, let self else { return }
            pending = nil
            if let now = current() { show(now.progress, now.changedFiles) }
        }
    }

    private func show(_ progress: String, _ changedFiles: Int) {
        lastProgress = .now
        if self.progress != progress { self.progress = progress }
        if self.changedFiles != changedFiles { self.changedFiles = changedFiles }
    }
}

extension AgentdSession {
    func refreshDigest() {
        let kind = digestKind
        let last = turns.last
        digest.update(.init(kind: kind, since: kind == .running && last?.isFinished == false ? last?.startedAt : last?.finishedAt ?? task?.finishedAt ?? last?.startedAt ?? task?.createdAt,
                            resultAt: turns.last { $0.outcome == .completed }?.finishedAt),
                      progress: progressText(kind), changedFiles: changedFileCount)
    }

    func noteDigestOutput() {
        digest.noteOutput { [weak self] in
            guard let self else { return nil }
            return (progressText(digestKind), changedFileCount)
        }
    }

    private var digestKind: AgentSessionDigest.Kind {
        if !approvals.isEmpty || hasPlanReady { return .waiting }
        if isBusy || task?.status == .queued || background.contains(where: \.status.isActive) { return .running }
        return turns.last?.note?.isError == true || task?.status == .failed ? .failed : .idle
    }

    private var changedFileCount: Int { turns.reduce(into: Set<String>()) { $0.formUnion($1.transcript.changedFiles) }.count }

    private func progressText(_ kind: AgentSessionDigest.Kind) -> String {
        switch kind {
        case .waiting:
            guard let approval = approvals.first else { return AgentOverviewText.planReady }
            return switch approval.kind {
            case .plan: AgentOverviewText.planReady
            case .question(let questions): AgentOverviewText.asks(questions.first?.text ?? "")
            case .tool, .permissions: AgentOverviewText.asksApproval(AgentSessionText.request(approval, detail: detail(of: approval)))
            }
        case .failed:
            return AgentOverviewText.failed(turns.last?.note?.text ?? task?.errorMessage ?? "")
        case .running:
            if task?.status == .queued { return AgentSessionText.status(.queued) }
            guard isBusy, let turn = turns.last else { return AgentProcessText.background(background.filter(\.status.isActive)) }
            if let retry = turn.retry { return [AgentSessionText.retrying, retry.text].joined(separator: " ") }
            let agents = turn.transcript.items.count { if case .toolCall(let call) = $0.kind { call.run?.status.isActive == true } else { false } }
            let step = turn.transcript.items.last { if case .toolCall(let call) = $0.kind { call.isRunning && call.run == nil } else { false } }
            var parts: [String] = []
            if case .toolCall(let call)? = step?.kind {
                let shown = AgentToolPresentation(call)
                parts.append([shown.label, shown.target].filter { !$0.isEmpty }.joined(separator: " "))
            }
            if agents > 0 { parts.append(AgentOverviewText.subagents(agents)) }
            return parts.isEmpty ? String(localized: "思考") : parts.joined(separator: " · ")
        case .idle:
            if let task, task.status == .cancelled || task.status == .interrupted { return AgentSessionText.status(task.status) }
            if case .ended(let reason?) = phase { return reason }
            let reply = turns.last?.transcript.items.last { if case .assistantText = $0.kind { true } else { false } }
            if case .assistantText(let text)? = reply?.kind { return AgentOverviewText.headline(text) }
            return turns.last?.note?.text ?? AgentOverviewText.headline(task?.result ?? "")
        }
    }
}
