import Foundation

/// 盯着 Tolo 里每个会话的状态：等批准、做完、出错。网页可能已经释放，它自己也发不了系统通知，所以都由 uTerm 发。
@MainActor
final class ToloAttentionFeed {
    nonisolated struct Event: Equatable, Sendable {
        nonisolated enum Kind: Sendable { case approval, finished, failed }
        let session, title: String
        let kind: Kind
    }

    private nonisolated struct Delta: Decodable {
        struct Row: Decodable { let sessionId, title, status: String }
        let reset: Bool?
        let tasks: [Row]?
        let removed: [String]?
    }

    /// 连不上之后怎么办。
    enum Reconnection { case connected, missing, giveUp }

    private let login: ToloLogin
    private let reconnect: () async -> Reconnection
    private let onEvent: (Event) -> Void
    private var known: [String: String]?
    private var following: Task<Void, Never>?

    init(login: ToloLogin, reconnect: @escaping () async -> Reconnection, onEvent: @escaping (Event) -> Void) {
        (self.login, self.reconnect, self.onEvent) = (login, reconnect, onEvent)
    }

    func start() {
        guard following == nil else { return }
        following = Task { [weak self] in
            var misses = 0
            while !Task.isCancelled, let self {
                if await self.follow() { misses = 0 } else {
                    switch await self.reconnect() {
                    case .connected: misses = 0
                    // 可能正在换成新的一份，多看几次再当它退出了。
                    case .missing: misses += 1
                    case .giveUp: misses = .max
                    }
                    if misses > 5 { break }
                }
                try? await Task.sleep(for: .seconds(1))
            }
            if !Task.isCancelled { self?.following = nil }
        }
    }

    func stop() { following?.cancel(); following = nil }

    /// 回有没有接上过。
    private func follow() async -> Bool {
        guard let origin = login.origin else { return false }
        var request = URLRequest(url: origin.appending(path: "/api/state/events"), timeoutInterval: 60) // 每 20 秒有一次心跳。
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(await login.cookieHeader(), forHTTPHeaderField: "Cookie")
        request.httpShouldHandleCookies = false
        guard let (bytes, response) = try? await URLSession.shared.bytes(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        var name = ""
        do {
            for try await line in bytes.lines {
                if line.hasPrefix("event:") { name = line.dropFirst(6).trimmingCharacters(in: .whitespaces) }
                if line.hasPrefix("data:"), name == "session-activity" { apply(Data(line.dropFirst(5).utf8)) }
            }
        } catch {}
        return true
    }

    /// 重新接上时先来一份全的，和之前知道的比：中间断开的那会儿也不漏。
    func apply(_ data: Data) {
        guard let delta = try? JSONDecoder().decode(Delta.self, from: data) else { return }
        let isFirst = known == nil
        var next = delta.reset == true ? [:] : known ?? [:]
        for id in delta.removed ?? [] { next[id] = nil }
        for row in delta.tasks ?? [] {
            let before = known?[row.sessionId]
            next[row.sessionId] = row.status
            guard before != row.status, let kind = Self.kind(row.status) else { continue }
            // 刚打开时只有还等着批准的要紧。
            if isFirst && kind != .approval { continue }
            onEvent(Event(session: row.sessionId, title: row.title, kind: kind))
        }
        known = next
    }

    private static func kind(_ status: String) -> Event.Kind? {
        switch status {
        case "approval": .approval
        case "completed": .finished
        case "failed": .failed
        default: nil
        }
    }
}
