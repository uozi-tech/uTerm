import Foundation

/// 一条连接上接入终端的记账，两端共用（手机：从发出接入到收到结果；Mac：从收到请求到回出结果）。
///
/// 为什么要它：重连后终端要等接入结果和那一份快照回来才有画面，这一段以前两端都不落盘
///（手机只在 75 秒超时时记一笔，Mac 成功只记 info、失败不记），画面卡住时从日志里看不出停在哪一步。
/// 一次重连常常同时接入几十个终端，逐个落盘太吵：一批（在途从 0 涨起到再落回 0）只出一行汇总，失败另记。
nonisolated struct RemoteAttachTally {
    /// 一批接入的汇总，落盘日志用。
    struct Summary: Equatable {
        var count: Int
        var failures: Int
        var fastest: Duration
        var slowest: Duration
        var slowestSession: UUID
        /// 这一批第一个开始到最后一个结束。
        var span: Duration

        var logLine: String {
            "接入 \(count) 个终端，共 \(RemoteConnectTrace.millis(span)) ms（最快 \(RemoteConnectTrace.millis(fastest)) ms，"
                + "最慢 \(RemoteConnectTrace.millis(slowest)) ms：\(slowestSession.uuidString.prefix(8))）"
                + (failures > 0 ? "，失败 \(failures) 个" : "")
        }
    }

    private var started: [UUID: ContinuousClock.Instant] = [:]
    private var batchStart: ContinuousClock.Instant?
    private var batch: Summary?

    /// 还没结束的接入个数。
    var pending: Int { started.count }

    mutating func begin(_ key: UUID, at now: ContinuousClock.Instant = .now) {
        if started.isEmpty { batchStart = now }
        started[key] = now
    }

    /// 一次接入结束（成功或失败）。这一批全部结束时返回汇总；`key` 没登记过（或连接已经断过）返回 nil。
    mutating func end(_ key: UUID, sessionID: UUID, error: String?,
                      at now: ContinuousClock.Instant = .now) -> Summary? {
        guard let begun = started.removeValue(forKey: key) else { return nil }
        let took = now - begun
        var summary = batch ?? Summary(count: 0, failures: 0, fastest: took, slowest: took, slowestSession: sessionID,
                                       span: .zero)
        summary.count += 1
        if error != nil { summary.failures += 1 }
        summary.fastest = min(summary.fastest, took)
        if took >= summary.slowest {
            summary.slowest = took
            summary.slowestSession = sessionID
        }
        guard started.isEmpty else {
            batch = summary
            return nil
        }
        summary.span = now - (batchStart ?? begun)
        batch = nil
        batchStart = nil
        return summary
    }

    /// 连接断了：没结束的作废，返回作废了几个（记进断开的日志：断开时还有几个接入没回）。
    mutating func reset() -> Int {
        defer {
            started = [:]
            batch = nil
            batchStart = nil
        }
        return started.count
    }
}
