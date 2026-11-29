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

    /// 已经对上会话 ID 的会话：用于在活进程表里按进程 1-to-1 扣掉它自己对应的 PID，
    /// 让同会话 ID 的第二个独立进程（例如另开终端后在 Claude 里 `/resume` 进同一会话）仍能被认领。
    struct ExistingRun: Sendable {
        var tool: AgentHistoryTool
        var directory: String
        var startedAt: Date
        var sessionID: String
        var isRunning: Bool

        init(tool: AgentHistoryTool,
             directory: String,
             startedAt: Date,
             sessionID: String,
             isRunning: Bool = true) {
            self.tool = tool
            self.directory = directory
            self.startedAt = startedAt
            self.sessionID = sessionID.lowercased()
            self.isRunning = isRunning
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
                      claimedSessionIDs: Set<String>,
                      existingRuns: [ExistingRun] = []) -> [UUID: String] {
        guard !pending.isEmpty, !live.isEmpty else { return [:] }
        var available = unclaimedLiveIndices(live: live, existingRuns: existingRuns, pending: pending,
                                             claimedSessionIDs: claimedSessionIDs)
        return adoptFromAvailable(pending: pending, live: live, availableIndices: &available)
    }

    private static func adoptFromAvailable(pending: [PendingRun],
                                           live: [AgentLiveSession],
                                           availableIndices: inout Set<Int>) -> [UUID: String] {
        guard !availableIndices.isEmpty else { return [:] }
        var pairs: [(run: UUID, liveIndex: Int, sessionID: String, gap: TimeInterval)] = []
        for run in pending where run.isRunning && run.presetSessionID == nil {
            for liveIndex in availableIndices {
                let session = live[liveIndex]
                guard session.tool == run.tool,
                      let startedAt = session.startedAt, let directory = session.directory,
                      sameDirectory(directory, run.directory) else { continue }
                let gap = startedAt.timeIntervalSince(run.startedAt)
                guard adoptWindow.contains(gap) else { continue }
                pairs.append((run.id, liveIndex, session.sessionID.lowercased(), abs(gap)))
            }
        }
        var result: [UUID: String] = [:]
        var takenIndices: Set<Int> = []
        for pair in pairs.sorted(by: {
            if $0.gap != $1.gap { return $0.gap < $1.gap }
            return $0.liveIndex < $1.liveIndex
        }) where result[pair.run] == nil && !takenIndices.contains(pair.liveIndex) {
            result[pair.run] = pair.sessionID
            takenIndices.insert(pair.liveIndex)
        }
        availableIndices.subtract(takenIndices)
        return result
    }

    /// 扣掉已被运行中的已有会话或带有效 preset 的等待会话占用的活进程（按进程 1-to-1 配对，而不是把整条 `sessionID` 封死）。
    /// 对没有对应 `ExistingRun` 的纯字符串 `claimedSessionIDs`（如旧调用方或单测）沿用旧语义整条屏蔽。
    private static func unclaimedLiveIndices(live: [AgentLiveSession],
                                             existingRuns: [ExistingRun],
                                             pending: [PendingRun],
                                             claimedSessionIDs: Set<String>) -> Set<Int> {
        guard !live.isEmpty else { return [] }
        let normalizedClaimed = Set(claimedSessionIDs.map { $0.lowercased() })
        var accountedIDs = Set(existingRuns.map(\.sessionID))
        for run in pending {
            if let preset = run.presetSessionID { accountedIDs.insert(preset) }
        }
        let blockedIDs = normalizedClaimed.subtracting(accountedIDs)

        struct Owner {
            let tool: AgentHistoryTool
            let directory: String
            let startedAt: Date
            let sessionID: String
        }
        var owners: [Owner] = []
        for run in existingRuns where run.isRunning {
            owners.append(Owner(tool: run.tool, directory: run.directory, startedAt: run.startedAt, sessionID: run.sessionID))
        }
        for run in pending where run.isRunning {
            if let preset = run.presetSessionID {
                owners.append(Owner(tool: run.tool, directory: run.directory, startedAt: run.startedAt, sessionID: preset))
            }
        }

        var claimedIndices: Set<Int> = []
        if !owners.isEmpty {
            var pairs: [(owner: Int, liveIndex: Int, tier: Int, gap: TimeInterval)] = []
            for (ownerIndex, owner) in owners.enumerated() {
                for (liveIndex, session) in live.enumerated()
                where session.tool == owner.tool && session.sessionID.lowercased() == owner.sessionID {
                    if let startedAt = session.startedAt {
                        let delta = startedAt.timeIntervalSince(owner.startedAt)
                        let dirMatches = session.directory.map { sameDirectory($0, owner.directory) } ?? false
                        let tier = (dirMatches && adoptWindow.contains(delta)) ? 0 : 1
                        pairs.append((ownerIndex, liveIndex, tier, abs(delta)))
                    } else {
                        pairs.append((ownerIndex, liveIndex, 2, 0))
                    }
                }
            }
            var matchedOwners: Set<Int> = []
            for pair in pairs.sorted(by: {
                if $0.tier != $1.tier { return $0.tier < $1.tier }
                if $0.gap != $1.gap { return $0.gap < $1.gap }
                if $0.owner != $1.owner { return $0.owner < $1.owner }
                return $0.liveIndex < $1.liveIndex
            }) where !matchedOwners.contains(pair.owner) && !claimedIndices.contains(pair.liveIndex) {
                matchedOwners.insert(pair.owner)
                claimedIndices.insert(pair.liveIndex)
            }
        }

        var available: Set<Int> = []
        for (index, session) in live.enumerated() {
            guard !claimedIndices.contains(index),
                  !blockedIDs.contains(session.sessionID.lowercased()) else { continue }
            available.insert(index)
        }
        return available
    }

    /// 完整三层认领：活进程认领 + `/clear` 自愈 + preset 精确认领 + 目录时间窗兜底。
    static func reconcile(pending: [PendingRun],
                          candidates: [Candidate],
                          live: [AgentLiveSession] = [],
                          claimedPaths: Set<String> = [],
                          claimedSessionIDs: Set<String> = [],
                          existingRuns: [ExistingRun] = [],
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
        for run in pending {
            if let preset = run.presetSessionID {
                effectivePresets[run.id] = preset
            }
        }

        // 1a. 没有 presetSessionID 的运行中新会话先从尚未被占用的活进程认领自己的会话 ID。
        if !live.isEmpty {
            var availableLive = unclaimedLiveIndices(live: live, existingRuns: existingRuns, pending: pending,
                                                     claimedSessionIDs: claimedSessionIDs)
            let adopted = adoptFromAvailable(pending: pending, live: live, availableIndices: &availableLive)
            for (id, sid) in adopted {
                outcome.adoptedSessionIDs[id] = sid
                effectivePresets[id] = sid
            }

            // 1b. `/clear` 或 `/resume` 自愈：原 preset ID 既没有落盘记录也不再处于存活进程中，
            //     而同目录里有一个未占用的存活进程且启动时间与本 run 对得上，则切换到新的 sessionID
            //     （即使新 sessionID 与另一条已有终端共享，只要它对应的是另一个独立的活进程也允许收敛）。
            var healPairs: [(run: UUID, liveIndex: Int, sessionID: String, gap: TimeInterval)] = []
            for run in pending where run.isRunning {
                guard let preset = effectivePresets[run.id] else { continue }
                let presetKey = AgentLiveSession.Key(tool: run.tool, sessionID: preset)
                let hasCandidate = !(candidatesByKey[presetKey]?.isEmpty ?? true)
                guard !hasCandidate, !liveKeys.contains(presetKey) else { continue }
                for liveIndex in availableLive {
                    let session = live[liveIndex]
                    guard session.tool == run.tool else { continue }
                    let sid = session.sessionID.lowercased()
                    guard sid != preset,
                          let startedAt = session.startedAt, let directory = session.directory,
                          sameDirectory(directory, run.directory) else { continue }
                    let gap = startedAt.timeIntervalSince(run.startedAt)
                    guard adoptWindow.contains(gap) else { continue }
                    healPairs.append((run.id, liveIndex, sid, abs(gap)))
                }
            }
            var healedRuns: Set<UUID> = []
            var takenHealedIndices: Set<Int> = []
            for pair in healPairs.sorted(by: {
                if $0.gap != $1.gap { return $0.gap < $1.gap }
                return $0.liveIndex < $1.liveIndex
            }) where !healedRuns.contains(pair.run) && !takenHealedIndices.contains(pair.liveIndex) {
                healedRuns.insert(pair.run)
                takenHealedIndices.insert(pair.liveIndex)
                outcome.adoptedSessionIDs[pair.run] = pair.sessionID
                effectivePresets[pair.run] = pair.sessionID
            }
        }

        // 2. Tier 1：带有效 presetSessionID（含从独立活进程认领/自愈的）的 run 按 (tool, sessionID) O(1) 精确认领。
        //    优先选尚未被占用的路径；若两个终端确实共享同一会话 ID，精确 ID 仍允许绑定到该记录而不永久卡在「新会话」。
        var takenPaths = claimedPaths
        var reservedKeys: Set<AgentLiveSession.Key> = []
        for run in pending {
            guard let preset = effectivePresets[run.id] else { continue }
            let key = AgentLiveSession.Key(tool: run.tool, sessionID: preset)
            reservedKeys.insert(key)
            guard let matches = candidatesByKey[key], !matches.isEmpty else { continue }
            let pick = matches.first(where: { !takenPaths.contains($0.path) }) ?? matches[0]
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
