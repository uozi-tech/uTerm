#if os(macOS)
import AppKit
import UserNotifications

/// Code 里不进终端的会话等批准、提问、做完了，发成 Mac 的系统通知：没在看它（App 不在前台，或者右边不是它）时才发。
/// 做法和系统通知的权限同 bot（`ConsoleNotifier`）；iPhone 上的在 `MobileConsoleNotifier`。
@MainActor
final class AgentChatNotifier {
    static let shared = AgentChatNotifier()

    /// 这台 Mac 自己的；SSH 主机的是 `ServerProfile.id`。
    nonisolated static let localHost = "local"
    nonisolated private static let sessionKey = "agentChat"
    nonisolated private static let hostKey = "agentChatHost"
    /// 打开某个会话（App 启动时接上）。`server` 为 nil 是本机的。
    static var openChat: ((_ session: String, _ server: UUID?) -> Void)?

    private var visible: [UUID: Int] = [:]
    /// 测试换成记下来的、固定的。
    var deliver: @MainActor (UNNotificationRequest) -> Void = { request in
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            try? await center.add(request)
        }
    }
    var isAppActive: @MainActor () -> Bool = { NSApp.isActive }

    func watch(_ host: AgentdHost, on hostID: String) {
        host.onAttention = { [weak self] attention, session in self?.receive(attention, session: session.id, host: hostID) }
    }

    /// 两个窗口可能都露着它。
    func setVisible(_ id: UUID, _ isVisible: Bool) {
        let count = visible[id, default: 0] + (isVisible ? 1 : -1)
        visible[id] = count > 0 ? count : nil
    }

    private func receive(_ attention: RemoteChatAttention, session: UUID, host: String) {
        if isAppActive(), visible[session] != nil { return }
        let content = UNMutableNotificationContent()
        content.title = attention.name
        content.subtitle = attention.kindLabel
        content.body = attention.text
        content.sound = .default
        content.userInfo = [Self.sessionKey: attention.session, Self.hostKey: host]
        // 同一个会话后来的顶掉先前的。
        deliver(UNNotificationRequest(identifier: "agent-chat-\(attention.session)", content: content, trigger: nil))
    }

    /// 点的是哪个会话的通知；不是会话的为 nil。
    nonisolated static func target(of userInfo: [AnyHashable: Any]) -> (session: String, server: UUID?)? {
        guard let session = userInfo[sessionKey] as? String else { return nil }
        return (session, (userInfo[hostKey] as? String).flatMap(UUID.init(uuidString:)))
    }
}
#endif
