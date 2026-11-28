import Foundation
import XCTest
@testable import uTerm

/// 统一新会话认领引擎（`CodeRunSessionMatcher`）单元测试：
/// - Tier 1 preset 精确认领与保留；
/// - Tier 2 活进程认领与 `/clear` 自愈（以及原 preset 进程仍存活时不误抢）；
/// - Tier 3 目录 + 时间窗兜底（含 macOS `/private` 符号链归一化与 Mac/iOS 双策略）。
final class CodeRunSessionMatcherTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 50_000)

    func testPresetSessionIDMatchesRegardlessOfDirectoryOrOrderAndReservesID() {
        let r1 = CodeRunSessionMatcher.PendingRun(id: UUID(), tool: .claude, directory: "/srv/old-project",
                                                  startedAt: base, presetSessionID: "aaaa-1111")
        let r2 = CodeRunSessionMatcher.PendingRun(id: UUID(), tool: .claude, directory: "/srv/old-project",
                                                  startedAt: base.addingTimeInterval(5), presetSessionID: "bbbb-2222")
        let guessing = CodeRunSessionMatcher.PendingRun(id: UUID(), tool: .claude, directory: "/srv/old-project",
                                                        startedAt: base.addingTimeInterval(10))

        let c1 = CodeRunSessionMatcher.Candidate(path: "/p/aaaa.jsonl", sessionID: "AAAA-1111", tool: .claude,
                                                 directories: ["/srv/old-project"], modifiedAt: base.addingTimeInterval(30))
        let outcome = CodeRunSessionMatcher.reconcile(pending: [r1, r2, guessing], candidates: [c1],
                                                      ambiguousPolicy: .skipAmbiguous)
        XCTAssertEqual(outcome.matchedPaths, [r1.id: "/p/aaaa.jsonl"], "r1 精确匹配（大小写无关）")

        // r2 的记录尚未出现；即使后面出现属于 r2 的文件，guessing 也绝不能抢走。
        let c2 = CodeRunSessionMatcher.Candidate(path: "/p/bbbb.jsonl", sessionID: "bbbb-2222", tool: .claude,
                                                 directories: ["/srv/old-project"], modifiedAt: base.addingTimeInterval(40))
        let outcome2 = CodeRunSessionMatcher.reconcile(pending: [r2, guessing], candidates: [c2],
                                                       ambiguousPolicy: .skipAmbiguous)
        XCTAssertEqual(outcome2.matchedPaths, [r2.id: "/p/bbbb.jsonl"])
    }

    /// `--session-id` 启动的会话里敲了 `/clear`：原 ID 既无落盘文件也不再在活进程表里，
    /// 而同目录中同一个启动时刻的活进程换成了新 sessionId → 自动切换并认领新文件。
    func testClearCommandSelfHealsPresetSessionIDFromLiveProcess() {
        let run1 = CodeRunSessionMatcher.PendingRun(id: UUID(), tool: .claude, directory: "/srv/shop",
                                                    startedAt: base, presetSessionID: "preset-a")
        let run2 = CodeRunSessionMatcher.PendingRun(id: UUID(), tool: .claude, directory: "/srv/shop",
                                                    startedAt: base.addingTimeInterval(5), presetSessionID: "preset-b")

        // 1) 刚启动时两个进程都还挂着自己的 preset ID：还没写文件，不能误抢对方或自愈。
        let initialLive = [
            AgentLiveSession(tool: .claude, sessionID: "preset-a", pid: 101, directory: "/srv/shop", state: .idle,
                             startedAt: base.addingTimeInterval(1)),
            AgentLiveSession(tool: .claude, sessionID: "preset-b", pid: 102, directory: "/srv/shop", state: .idle,
                             startedAt: base.addingTimeInterval(6)),
        ]
        let initial = CodeRunSessionMatcher.reconcile(pending: [run1, run2], candidates: [], live: initialLive)
        XCTAssertTrue(initial.adoptedSessionIDs.isEmpty)
        XCTAssertTrue(initial.matchedPaths.isEmpty)

        // 2) run1 敲了 `/clear`：pid 101 的 sessionId 变成 cleared-c，startedAt 仍接近 run1；
        //    pid 102 仍是 preset-b（不动）。同时 cleared-c 写出了记录文件。
        let afterClearLive = [
            AgentLiveSession(tool: .claude, sessionID: "cleared-c", pid: 101, directory: "/srv/shop", state: .working,
                             startedAt: base.addingTimeInterval(1)),
            AgentLiveSession(tool: .claude, sessionID: "preset-b", pid: 102, directory: "/srv/shop", state: .idle,
                             startedAt: base.addingTimeInterval(6)),
        ]
        let clearedFile = CodeRunSessionMatcher.Candidate(path: "/p/cleared-c.jsonl", sessionID: "cleared-c", tool: .claude,
                                                          directories: ["/srv/shop"], modifiedAt: base.addingTimeInterval(20))
        let healed = CodeRunSessionMatcher.reconcile(pending: [run1, run2], candidates: [clearedFile], live: afterClearLive)
        XCTAssertEqual(healed.adoptedSessionIDs, [run1.id: "cleared-c"], "run1 自愈切换到 /clear 后的新 ID")
        XCTAssertEqual(healed.matchedPaths, [run1.id: "/p/cleared-c.jsonl"], "并立刻认领新文件；run2 保持不动")
    }

    /// macOS `/private/tmp` 与 `/tmp` 符号链等价：活进程认领与目录兜底都能对上。
    func testPrivateSymlinkDirectoryEquivalence() {
        let run = CodeRunSessionMatcher.PendingRun(id: UUID(), tool: .claude, directory: "/tmp/demo/", startedAt: base)
        let live = [AgentLiveSession(tool: .claude, sessionID: "live-1", pid: 55, directory: "/private/tmp/demo",
                                     state: .working, startedAt: base.addingTimeInterval(2))]
        let file = CodeRunSessionMatcher.Candidate(path: "/p/live-1.jsonl", sessionID: "live-1", tool: .claude,
                                                   directories: ["/private/tmp/demo"], modifiedAt: base.addingTimeInterval(5))
        let outcome = CodeRunSessionMatcher.reconcile(pending: [run], candidates: [file], live: live)
        XCTAssertEqual(outcome.adoptedSessionIDs, [run.id: "live-1"])
        XCTAssertEqual(outcome.matchedPaths, [run.id: "/p/live-1.jsonl"])

        // 无 live 时走目录兜底也能对上。
        let fallback = CodeRunSessionMatcher.reconcile(pending: [run], candidates: [file], live: [])
        XCTAssertEqual(fallback.matchedPaths, [run.id: "/p/live-1.jsonl"])
    }

    /// 同一目录多个未定 ID 会话：`skipAmbiguous`（Mac）保守不猜，`matchOldestFirst`（iOS）按启动顺序依次认领。
    func testAmbiguousDirectoryPolicies() {
        let first = CodeRunSessionMatcher.PendingRun(id: UUID(), tool: .codex, directory: "/w/shop", startedAt: base)
        let second = CodeRunSessionMatcher.PendingRun(id: UUID(), tool: .codex, directory: "/w/shop",
                                                      startedAt: base.addingTimeInterval(20))
        let file = CodeRunSessionMatcher.Candidate(path: "/x1", sessionID: "x1", tool: .codex,
                                                   directories: ["/w/shop"], modifiedAt: base.addingTimeInterval(30))

        let macOutcome = CodeRunSessionMatcher.reconcile(pending: [first, second], candidates: [file],
                                                         ambiguousPolicy: .skipAmbiguous)
        XCTAssertTrue(macOutcome.matchedPaths.isEmpty, "Mac 策略：同目录多个猜测会话时保守不猜")

        let iosOutcome = CodeRunSessionMatcher.reconcile(pending: [first, second], candidates: [file],
                                                         ambiguousPolicy: .matchOldestFirst)
        XCTAssertEqual(iosOutcome.matchedPaths, [first.id: "/x1"], "iOS 策略：先开的先认领")
    }
}
