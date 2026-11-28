import AppKit
import Foundation
import UserNotifications

/// 控制台要你注意的事（Claude 的提醒、新的计划卡片、权限确认，`ConsoleChatHub.attention`）发成 Mac 的系统通知：
/// 你没在看那个控制台（App 不在前台，或者 Code 标签页右边不是它）时才发。点通知回到那个控制台。
///
/// 只认「新来的一件」（`attention.seq` 比上次见到的大）：卡片状态变了、App 重启后读回来的旧记录都不发。
/// 全 App 只有一个通知 delegate（`TerminalAttentionCenter`），点通知由它转回这里（`handleClick`）。
@MainActor
final class ConsoleNotifier {
    static let shared = ConsoleNotifier()

    /// 通知 userInfo 里控制台 id 的键。
    nonisolated static let consoleKey = "consoleID"
    /// 打开某个控制台（App 启动时接上：切到本机终端窗口的 Code 标签页、选中它）。
    static var openConsole: ((UUID) -> Void)?

    /// Code 标签页右边正显示着的控制台（`ConsoleDetailView` 出现 / 消失时报）。
    private(set) var visible: Set<UUID> = []
    private var lastSeen: [UUID: Int64] = [:]
    private var store: ConsoleProfileStore?
    private var runtime: ConsoleRuntime?
    private var started = false

    func start(store: ConsoleProfileStore = .shared, runtime: ConsoleRuntime = .shared) {
        guard !started else { return }
        started = true
        self.store = store
        self.runtime = runtime
        for profile in store.profiles { lastSeen[profile.id] = runtime.hub(for: profile.id)?.attention?.seq ?? 0 }
        observe()
    }

    func setVisible(_ id: UUID, _ isVisible: Bool) {
        if isVisible { visible.insert(id) } else { visible.remove(id) }
    }

    private func observe() {
        guard let store, let runtime else { return }
        withObservationTracking {
            for profile in store.profiles { _ = runtime.hub(for: profile.id)?.attention }
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.check()
                self?.observe()
            }
        }
    }

    private func check() {
        guard let store, let runtime else { return }
        for profile in store.profiles {
            guard let attention = runtime.hub(for: profile.id)?.attention else { continue }
            let seen = lastSeen[profile.id]
            lastSeen[profile.id] = attention.seq
            // 刚建的控制台（以前没见过）：从现在算起。
            guard let seen, attention.seq > seen else { continue }
            if NSApp.isActive, visible.contains(profile.id) { continue }
            post(attention, console: profile)
        }
    }

    private func post(_ attention: RemoteConsoleInfo.Attention, console: ConsoleProfile) {
        let content = UNMutableNotificationContent()
        content.title = console.name
        content.subtitle = attention.kindLabel
        content.body = attention.text
        content.sound = .default
        content.userInfo = [Self.consoleKey: console.id.uuidString]
        // 同一个控制台的通知后来的顶掉先前的：通知中心里只留最新的一件。
        let request = UNNotificationRequest(identifier: "console-\(console.id.uuidString)", content: content, trigger: nil)
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            try? await center.add(request)
        }
    }

    /// 点了通知：打开那个控制台。
    static func handleClick(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let text = userInfo[consoleKey] as? String, let id = UUID(uuidString: text) else { return false }
        openConsole?(id)
        return true
    }
}
