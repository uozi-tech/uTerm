import Foundation

/// 一条连接上接入请求的先后：正看着的标签先接，没人看的排队、同时只放几个在途。
///
/// 为什么：整台 Mac 接管时一台 Mac 上常有几十个终端，重连那一刻每个标签都要重新接入，Mac 那边每个接入都要经
/// XPC 让 App 拍一份快照。以前几十个一起发（2026-12-06 日志：同一毫秒 42 个接入超时），正看着的那个排在别的后面
/// 才拿到画面。没人看的标签晚几百毫秒接上，人看不出来。
///
/// 以 token（每次接入一个）而不是会话 ID 记账：连接断开重置之后，旧连接上那一次迟到的结束不能占新连接的名额。
nonisolated struct RemoteAttachScheduler {
    private struct Entry {
        let token: UUID
        let sessionID: UUID
    }

    /// 没人看的接入同时最多几个在途。
    let unwatchedLimit: Int
    private var watchedInFlight: Set<UUID> = []
    private var unwatchedInFlight: Set<UUID> = []
    private var queue: [Entry] = []

    init(unwatchedLimit: Int = 3) {
        self.unwatchedLimit = max(1, unwatchedLimit)
    }

    /// 要发一个接入。返回 true = 现在就发；false = 排队，等 `finish` / `promote` 交回它的 token 再发。
    mutating func request(_ token: UUID, sessionID: UUID, watched: Bool) -> Bool {
        if watched {
            watchedInFlight.insert(token)
            return true
        }
        guard queue.isEmpty, canSendUnwatched else {
            queue.append(Entry(token: token, sessionID: sessionID))
            return false
        }
        unwatchedInFlight.insert(token)
        return true
    }

    /// 一个接入结束了（回了结果、超时或失败）。返回现在可以发的排队者。
    mutating func finish(_ token: UUID) -> [UUID] {
        guard watchedInFlight.remove(token) != nil || unwatchedInFlight.remove(token) != nil else { return [] }
        return admit()
    }

    /// 排着队的那个会话被切到眼前：马上发。不在队里返回空。
    mutating func promote(sessionID: UUID) -> [UUID] {
        guard let index = queue.firstIndex(where: { $0.sessionID == sessionID }) else { return [] }
        let entry = queue.remove(at: index)
        watchedInFlight.insert(entry.token)
        return [entry.token]
    }

    /// 连接断了：在途的不再计数，排着的全部交还（调用方让它们以「已断开」结束）。
    mutating func reset() -> [UUID] {
        defer {
            watchedInFlight = []
            unwatchedInFlight = []
            queue = []
        }
        return queue.map(\.token)
    }

    private var canSendUnwatched: Bool {
        watchedInFlight.isEmpty && unwatchedInFlight.count < unwatchedLimit
    }

    private mutating func admit() -> [UUID] {
        var admitted: [UUID] = []
        while !queue.isEmpty, canSendUnwatched {
            let entry = queue.removeFirst()
            unwatchedInFlight.insert(entry.token)
            admitted.append(entry.token)
        }
        return admitted
    }
}

/// 按「醒着的时间」等：App 被系统挂起的那段不算。
///
/// 没有哪个时钟能把 App 挂起（设备没睡）的时间扣掉，所以分小段睡：一段睡出来比原定长出 3 倍以上，说明中间被挂起过，
/// 这一段只算原定的长度。接入超时用它：以前挂起几分钟回来，几十个接入的 75 秒同时到点，
/// 把一条可能还活着、回执正躺在缓冲区里的连接直接断掉。
nonisolated enum RemoteAwakeClock {
    static func sleep(for duration: Duration, slice: Duration = .seconds(5),
                      now: () -> ContinuousClock.Instant = { .now },
                      sleeper: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws {
        var remaining = duration
        while remaining > .zero {
            let step = min(slice, remaining)
            let start = now()
            try await sleeper(step)
            let took = now() - start
            remaining -= took > step * 3 ? step : took
        }
    }
}
