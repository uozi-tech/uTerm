import Foundation

/// 结束了的子代理、工作流、后台命令：`agentd` 只在内存里留一阵，这里按会话记下最近的，重开 App、换过 `agentd` 还列得出来。
/// 只记它们自己报过的，没报过结果的不补。
@MainActor
final class AgentRunLedger {
    static let live = AgentRunLedger(file: URL.applicationSupportDirectory.appending(path: "uTerm/agent-runs.json"))
    static let runsPerSession = 40, sessions = 60

    private var saved: [String: [AgentRun]]
    private let file: URL?
    private var writing: Task<Void, Never>?

    /// `file` 为 nil：只在内存里（测试）。
    init(file: URL?) {
        self.file = file
        saved = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: [AgentRun.Saved]].self, from: $0) }?
            .mapValues { $0.map(\.run) } ?? [:]
    }

    func runs(of session: String) -> [AgentRun] { saved[session] ?? [] }

    /// `runs`：这个会话此刻知道的全部，在跑的不记。
    func note(_ runs: [AgentRun], of session: String) {
        var mine = saved[session] ?? [], isChanged = false
        for run in runs {
            let index = mine.firstIndex { $0.id == run.id }
            if run.status.isActive {
                // 又被唤起了：先拿掉，再结束时重新记。
                if let index { mine.remove(at: index); isChanged = true }
                continue
            }
            var ended = run
            ended.steps = [] // 过程看它自己的记录。
            guard index.map({ mine[$0] != ended }) ?? true else { continue }
            if let index { mine[index] = ended } else { mine.append(ended) }
            isChanged = true
        }
        guard isChanged else { return }
        mine.sort { ($0.completedAt ?? $0.startedAt ?? .distantPast) < ($1.completedAt ?? $1.startedAt ?? .distantPast) }
        saved[session] = Array(mine.suffix(Self.runsPerSession))
        if saved.count > Self.sessions, let oldest = saved.filter({ $0.key != session }).min(by: { Self.latest($0.value) < Self.latest($1.value) })?.key { saved[oldest] = nil }
        save()
    }

    private static func latest(_ runs: [AgentRun]) -> Date { runs.last.flatMap { $0.completedAt ?? $0.startedAt } ?? .distantPast }

    private func save() {
        guard let file, writing == nil else { return }
        writing = Task {
            try? await Task.sleep(for: .seconds(1))
            writing = nil
            guard let data = try? JSONEncoder().encode(saved.mapValues { $0.map(AgentRun.Saved.init) }) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: [.atomic])
        }
    }
}

nonisolated extension AgentRun {
    /// 存下来的样子。
    struct Saved: Codable {
        var id: String
        var kind: String
        var name: String
        var status: String
        var step: String?
        var summary: String?
        var startedAt: Date?
        var completedAt: Date?
        var parentID: String?
        var failedSteps: Int?

        init(_ run: AgentRun) {
            id = run.id
            kind = switch run.kind { case .subagent: "subagent"; case .command: "command"; case .workflow: "workflow"; case .task: "task" }
            name = run.name
            status = switch run.status { case .failed: "failed"; case .interrupted: "interrupted"; default: "completed" }
            step = run.step.isEmpty ? nil : run.step
            summary = run.summary.isEmpty ? nil : run.summary
            (startedAt, completedAt, parentID) = (run.startedAt, run.completedAt, run.parentID)
            failedSteps = run.failedSteps == 0 ? nil : run.failedSteps
        }

        var run: AgentRun {
            let kind: Kind = switch kind { case "subagent": .subagent; case "workflow": .workflow; case "task": .task; default: .command }
            return AgentRun(id: id, kind: kind, name: name, status: status == "failed" ? .failed : status == "interrupted" ? .interrupted : .completed,
                            step: step ?? "", startedAt: startedAt, completedAt: completedAt, failedSteps: failedSteps ?? 0, summary: summary ?? "", parentID: parentID)
        }
    }
}
