import Foundation

/// Mac（`CodeTabModel`）与 iOS（`CodeRunBoard` / `ClaudeHistoryTab+Runs`）共用的三层新会话记录认领引擎。
///
/// 认领优先级：
/// 1. **活进程认领 + `/clear` 自愈**：
///    - 没定 `presetSessionID` 的运行中新会话，按同工具、同目录、进程启动时刻落在 `adoptWindow` 内且未占用，
///      以时间差最小 1-to-1 认领活进程的 `sessionID`；
///    - 已带 `presetSessionID` 的运行中新会话若在会话里敲了 `/clear` 或 `/resume`，原 ID 既没有落盘记录也不再出现于
///      `liveSessions`，而同目录中恰好有一个未占用、启动时刻仍与该 run 对得上的活进程，则自动切换成新 ID（自愈）。
/// 2. **Tier 1 精确匹配**：带有效 `presetSessionID`（含刚认领/自愈出来的）的 run 在全量候选里按 `(tool, sessionID.lowercased())`
///    $O(1)$ 精确认领，并把尚未落盘的 preset ID 保留起来，不让别的 run 猜走。
/// 3. **Tier 3 目录 + 时间窗兜底**：其余无 preset ID 的 run 按 `knownPaths`、`matchSlack`、目录等价（含 macOS `/private` 符号链归一化）
///    和 `AmbiguousDirectoryPolicy` 认领最近改过的未占用候选。
nonisolated enum CodeRunSessionMatcher {
    /// 没定会话 ID 的新会话认主机上哪个进程的启动时间差窗口（秒）：敲命令到进程起来通常 1–2 秒，SSH 还要先连上。
    static let adoptWindow: ClosedRange<TimeInterval> = -10...120

    /// 同一工具、同一目录有多个无 `presetSessionID` 的新会话同时等待认领时的策略。
    enum AmbiguousDirectoryPolicy: Sendable {
        /// 保守不猜：同时等着好几个时分不清谁是谁，都不对，等跑完剩下一个或认到进程后再对（Mac）。
        case skipAmbiguous
        /// 按启动先后依次认领最新未占用的候选（iOS）。
        case matchOldestFirst
    }

    struct PendingRun: Sendable {
        var id: UUID
        var tool: AgentHistoryTool
        var directory: String
        var startedAt: Date
        var isRunning: Bool
        var knownPaths: Set<String>
        /// 起的时候定好、或之前从活进程认出来的会话 ID（小写）；没有为 nil。
        var presetSessionID: String?

        init(id: UUID,
             tool: AgentHistoryTool,
             directory: String,
             startedAt: Date,
             isRunning: Bool = true,
             knownPaths: Set<String> = [],
             presetSessionID: String? = nil) {
            self.id = id
            self.tool = tool
            self.directory = directory
            self.startedAt = startedAt
            self.isRunning = isRunning
            self.knownPaths = knownPaths
            self.presetSessionID = presetSessionID?.lowercased()
        }
    }

    struct Candidate: Sendable {
        var path: String
        var sessionID: String
        var tool: AgentHistoryTool
        /// 候选记录已知的目录列表（项目目录、resumeDirectory、lastDirectory）。
        var directories: [String]
        /// Claude Code 的项目目录编码名（仅用于 `tool == .claude` 兜底匹配）。
        var claudeProjectID: String?
        var modifiedAt: Date

        init(path: String,
             sessionID: String,
             tool: AgentHistoryTool,
             directories: [String],
             claudeProjectID: String? = nil,
             modifiedAt: Date) {
            self.path = path
            self.sessionID = sessionID
            self.tool = tool
            self.directories = directories
            self.claudeProjectID = claudeProjectID
            self.modifiedAt = modifiedAt
        }

        init(file: AgentHistorySessionFile, metadata: AgentHistorySessionMetadata?) {
            self.path = file.path
            self.sessionID = file.sessionID
            self.tool = file.tool
            self.directories = [file.project.directory, metadata?.resumeDirectory, metadata?.lastDirectory].compactMap { $0 }
            self.claudeProjectID = file.tool == .claude ? file.project.id : nil
            self.modifiedAt = file.modifiedAt
        }
    }

    struct Outcome: Equatable, Sendable {
        /// 需要回写到 run 上的 `presetSessionID`（首次活进程认领或 `/clear` 自愈后的新 ID，小写）。
        var adoptedSessionIDs: [UUID: String] = [:]
        /// 成功认领到的记录路径（run.id → candidate.path）。
        var matchedPaths: [UUID: String] = [:]
    }

    /// 单独执行活进程认领（不含记录匹配；与旧 `CodeTabModel.adopt` 保持语义一致）。
    static func adopt(pending: [PendingRun],
                      live: [AgentLiveSession],
                      claimedSessionIDs: Set<String>) -> [UUID: String] {
        guard !pending.isEmpty, !live.isEmpty else { return [:] }
        var pairs: [(run: UUID, sessionID: String, gap: TimeInterval)] = []
        for run in pending where run.isRunning && run.presetSessionID == nil {
            for session in live where session.tool == run.tool {
                let sid = session.sessionID.lowercased()
                guard let startedAt = session.startedAt, let directory = session.directory,
                      sameDirectory(directory, run.directory),
                      !claimedSessionIDs.contains(sid) else { continue }
                let gap = startedAt.timeIntervalSince(run.startedAt)
                guard adoptWindow.contains(gap) else { continue }
                pairs.append((run.id, sid, abs(gap)))
            }
        }
        var result: [UUID: String] = [:]
        var taken: Set<String> = []
        for pair in pairs.sorted(by: { $0.gap < $1.gap })
        where result[pair.run] == nil && !taken.contains(pair.sessionID) {
            result[pair.run] = pair.sessionID
            taken.insert(pair.sessionID)
        }
        return result
    }

    /// 完整三层认领：活进程认领 + `/clear` 自愈 + preset 精确认领 + 目录时间窗兜底。
    static func reconcile(pending: [PendingRun],
                          candidates: [Candidate],
                          live: [AgentLiveSession] = [],
                          claimedPaths: Set<String> = [],
                          claimedSessionIDs: Set<String> = [],
                          matchSlack: TimeInterval = 60,
                          ambiguousPolicy: AmbiguousDirectoryPolicy = .skipAmbiguous) -> Outcome {
        guard !pending.isEmpty else { return Outcome() }
        var outcome = Outcome()

        // 1. 整理候选索引与存活进程集合（均为 O(N)）。
        var candidatesByKey: [AgentLiveSession.Key: [Candidate]] = [:]
        candidatesByKey.reserveCapacity(candidates.count)
        for candidate in candidates {
            let key = AgentLiveSession.Key(tool: candidate.tool, sessionID: candidate.sessionID.lowercased())
            candidatesByKey[key, default: []].append(candidate)
        }
        let liveKeys = Set(live.map(\.key))

        var effectivePresets: [UUID: String] = [:]
        var claimedIDs = Set(claimedSessionIDs.map { $0.lowercased() })
        for run in pending {
            if let preset = run.presetSessionID {
                effectivePresets[run.id] = preset
                claimedIDs.insert(preset)
            }
        }

        // 1a. 没有 presetSessionID 的运行中新会话先从活进程认领自己的会话 ID。
        if !live.isEmpty {
            let adopted = adopt(pending: pending, live: live, claimedSessionIDs: claimedIDs)
            for (id, sid) in adopted {
                outcome.adoptedSessionIDs[id] = sid
                effectivePresets[id] = sid
                claimedIDs.insert(sid)
            }

            // 1b. `/clear` 或 `/resume` 自愈：原 preset ID 既没有落盘记录也不再处于存活进程中，
            //     而同目录里有一个未占用的存活进程且启动时间与本 run 对得上，则切换到新的 sessionID。
            var healPairs: [(run: UUID, sessionID: String, gap: TimeInterval)] = []
            for run in pending where run.isRunning {
                guard let preset = effectivePresets[run.id] else { continue }
                let presetKey = AgentLiveSession.Key(tool: run.tool, sessionID: preset)
                let hasUnclaimedCandidate = candidatesByKey[presetKey]?.contains(where: { !claimedPaths.contains($0.path) }) == true
                guard !hasUnclaimedCandidate, !liveKeys.contains(presetKey) else { continue }
                for session in live where session.tool == run.tool {
                    let sid = session.sessionID.lowercased()
                    guard sid != preset, !claimedIDs.contains(sid),
                          let startedAt = session.startedAt, let directory = session.directory,
                          sameDirectory(directory, run.directory) else { continue }
                    let gap = startedAt.timeIntervalSince(run.startedAt)
                    guard adoptWindow.contains(gap) else { continue }
                    healPairs.append((run.id, sid, abs(gap)))
                }
            }
            var healedRuns: Set<UUID> = []
            var takenHealed: Set<String> = []
            for pair in healPairs.sorted(by: { $0.gap < $1.gap })
            where !healedRuns.contains(pair.run) && !takenHealed.contains(pair.sessionID) {
                healedRuns.insert(pair.run)
                takenHealed.insert(pair.sessionID)
                outcome.adoptedSessionIDs[pair.run] = pair.sessionID
                effectivePresets[pair.run] = pair.sessionID
                claimedIDs.insert(pair.sessionID)
            }
        }

        // 2. Tier 1：带有效 presetSessionID 的 run 按 (tool, sessionID) O(1) 精确认领。
        var takenPaths = claimedPaths
        var reservedKeys: Set<AgentLiveSession.Key> = []
        for run in pending {
            guard let preset = effectivePresets[run.id] else { continue }
            let key = AgentLiveSession.Key(tool: run.tool, sessionID: preset)
            reservedKeys.insert(key)
            guard let pick = candidatesByKey[key]?.first(where: { !takenPaths.contains($0.path) }) else { continue }
            outcome.matchedPaths[run.id] = pick.path
            takenPaths.insert(pick.path)
        }

        // 3. Tier 3：其余没定 ID 的 run 按目录 + 时间窗兜底认领。
        let guessing = pending.enumerated().filter { effectivePresets[$0.element.id] == nil }
        guard !guessing.isEmpty else { return outcome }

        let groupCounts = Dictionary(grouping: guessing.map(\.element)) {
            "\($0.tool.rawValue)\u{0}\(canonicalDirectory($0.directory))"
        }.mapValues(\.count)

        let orderedGuessing = guessing.sorted { a, b in
            if a.element.startedAt != b.element.startedAt { return a.element.startedAt < b.element.startedAt }
            return a.offset < b.offset
        }
        for (_, run) in orderedGuessing {
            if ambiguousPolicy == .skipAmbiguous {
                let key = "\(run.tool.rawValue)\u{0}\(canonicalDirectory(run.directory))"
                guard groupCounts[key] == 1 else { continue }
            }
            let earliest = run.startedAt.addingTimeInterval(-matchSlack)
            var best: Candidate?
            for candidate in candidates {
                guard candidate.tool == run.tool,
                      !run.knownPaths.contains(candidate.path),
                      !takenPaths.contains(candidate.path),
                      !reservedKeys.contains(AgentLiveSession.Key(tool: candidate.tool, sessionID: candidate.sessionID.lowercased())),
                      candidate.modifiedAt >= earliest,
                      directoryMatches(candidate, directory: run.directory) else { continue }
                if let current = best {
                    if candidate.modifiedAt > current.modifiedAt { best = candidate }
                } else {
                    best = candidate
                }
            }
            guard let best else { continue }
            outcome.matchedPaths[run.id] = best.path
            takenPaths.insert(best.path)
        }

        return outcome
    }

    // MARK: - 目录等价判定

    static func sameDirectory(_ a: String, _ b: String) -> Bool {
        canonicalDirectory(a) == canonicalDirectory(b)
    }

    /// 规整路径（去末尾斜杠，并统一 macOS `/private/tmp` / `/private/var` / `/private/etc` 符号链前缀）。
    static func canonicalDirectory(_ path: String) -> String {
        var value = ClaudeProjectPath.normalized(path) ?? trimmedTrailingSlash(path)
        for prefix in ["/private/tmp", "/private/var", "/private/etc"] {
            if value == prefix || value.hasPrefix(prefix + "/") {
                value = String(value.dropFirst("/private".count))
                break
            }
        }
        return value
    }

    private static func trimmedTrailingSlash(_ path: String) -> String {
        var value = path
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }

    private static func directoryMatches(_ candidate: Candidate, directory: String) -> Bool {
        let wanted = canonicalDirectory(directory)
        for known in candidate.directories where canonicalDirectory(known) == wanted {
            return true
        }
        if candidate.tool == .claude, let projectID = candidate.claudeProjectID {
            let normalized = ClaudeProjectPath.normalized(directory) ?? trimmedTrailingSlash(directory)
            if projectID == ClaudeProjectPath.encode(normalized) || projectID == ClaudeProjectPath.encode(wanted) {
                return true
            }
            if wanted.hasPrefix("/tmp/") || wanted == "/tmp"
                || wanted.hasPrefix("/var/") || wanted == "/var"
                || wanted.hasPrefix("/etc/") || wanted == "/etc" {
                if projectID == ClaudeProjectPath.encode("/private" + wanted) { return true }
            }
        }
        return false
    }
}
