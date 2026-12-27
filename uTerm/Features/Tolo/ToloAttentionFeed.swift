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

    private let login: ToloLogin
    /// 连不上时还要不要：不要了就停（窗口关着，后台那边闲下来自己退出了）。
    private let isNeeded: () -> Bool
    private let onEvent: (Event) -> Void
    private var known: [String: String]?
    private var following: Task<Void, Never>?

    init(login: ToloLogin, isNeeded: @escaping () -> Bool, onEvent: @escaping (Event) -> Void) {
        (self.login, self.isNeeded, self.onEvent) = (login, isNeeded, onEvent)
    }

    func start() {
        guard following == nil else { return }
        following = Task { [weak self] in
            while !Task.isCancelled, let self {
                if await !self.follow() {
                    guard self.isNeeded() else { break }
                    // 没在跑就拉起来，登录失效就再登；起不来时由 `ToloHost` 说明，不接着试。
                    guard (try? await self.login.signIn()) != nil else { break }
                }
                try? await Task.sleep(for: .seconds(1))
            }
            self?.following = nil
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
