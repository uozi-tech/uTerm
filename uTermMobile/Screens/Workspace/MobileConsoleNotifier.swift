import Observation
import SwiftUI
import UIKit
import UserNotifications

/// 配对的 Mac 上的控制台来了要你注意的事（Claude 的提醒、新的计划卡片、权限确认，`RemoteConsoleInfo.attention`）发成本地通知：
/// 你没在看那个控制台（App 在后台，或者 Code 标签页详情不是它）时才发，点通知打开那台 Mac 的 Code 标签页、选中它。
///
/// 只在和那台 Mac 连着时收得到：uTerm 没有推送（要服务器上放团队的 APNs 钥匙，中继是用户自建的），App 被系统挂起后
/// 就收不到了，回来连上时只补最近的一件。离开 App 也要提醒的，在 Mac 上给控制台打开「推送到手机」（Claude Code 的
/// Remote Control，由 Claude 的 App 推送）。
///
/// 只认「新来的一件」：`attention.seq` 比上次见过的大、而且不是同一条记录（Mac 重启后旧记录的版本号会变大）。
/// 第一次见到的控制台从现在算起，不补发旧的。
@MainActor
@Observable
final class MobileConsoleNotifier {
    static let shared = MobileConsoleNotifier()

    nonisolated static let consoleKey = "uterm.console"
    nonisolated static let macKey = "uterm.console.mac"

    /// 点了通知、还没打开的那一个（根视图上的 `MobileConsoleLinkHandler` 消费）。
    var pendingOpen: OpenRequest?

    struct OpenRequest: Equatable {
        let id = UUID()
        let client: RemoteMacClient
        let console: UUID

        static func == (lhs: OpenRequest, rhs: OpenRequest) -> Bool { lhs.id == rhs.id }
    }

    @ObservationIgnored private var visible: Set<UUID> = []
    @ObservationIgnored private var seen: [String: (seq: Int64, item: String)] = [:]
    @ObservationIgnored private var clients: [String: WeakClient] = [:]
    @ObservationIgnored private var started = false
    /// 发出去（测试换成记下来的）。
    @ObservationIgnored var deliver: @MainActor (UNNotificationRequest) -> Void = MobileConsoleNotifier.postToSystem
    /// App 在不在前台（测试换成固定的）。
    @ObservationIgnored var isAppActive: @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }

    private struct WeakClient { weak var client: RemoteMacClient? }

    func start() {
        guard !started else { return }
        started = true
        RemoteMacClient.consolesChanged = { [weak self] client in self?.receive(client) }
    }

    /// 详情露着、App 在前台时这个控制台算「在看」（`MobileConsoleView` 报）。
    func setVisible(_ console: UUID, _ isVisible: Bool) {
        if isVisible { visible.insert(console) } else { visible.remove(console) }
    }

    private func macKey(_ client: RemoteMacClient) -> String {
        client.macDeviceID?.uuidString ?? client.macName
    }

    func receive(_ client: RemoteMacClient) {
        let mac = macKey(client)
        clients[mac] = WeakClient(client: client)
        let active = isAppActive()
        for info in client.consoles ?? [] {
            guard let attention = info.attention else { continue }
            let key = "\(mac)/\(info.id.uuidString)"
            let previous = seen[key]
            seen[key] = (attention.seq, attention.item)
            guard let previous, attention.seq > previous.seq, attention.item != previous.item else { continue }
            if active, visible.contains(info.id) { continue }
            post(attention, console: info, mac: mac, macName: client.macName)
        }
    }

    private func post(_ attention: RemoteConsoleInfo.Attention, console: RemoteConsoleInfo, mac: String, macName: String) {
        let content = UNMutableNotificationContent()
        content.title = console.name
        content.subtitle = "\(attention.kindLabel) · \(macName)"
        content.body = attention.text
        content.sound = .default
        content.threadIdentifier = "console-\(console.id.uuidString)"
        content.userInfo = [Self.consoleKey: console.id.uuidString, Self.macKey: mac]
        // 同一个控制台后来的顶掉先前的。
        deliver(UNNotificationRequest(identifier: "console-\(console.id.uuidString)", content: content, trigger: nil))
    }

    private static func postToSystem(_ request: UNNotificationRequest) {
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            try? await center.add(request)
        }
    }

    /// 是控制台的通知吗（通知中心的 delegate 据此决定前台要不要出横幅）。
    nonisolated static func isConsoleNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        userInfo[consoleKey] is String
    }

    /// 点了通知：打开它。不是控制台的通知返回 false。
    @discardableResult
    func handleClick(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let text = userInfo[Self.consoleKey] as? String, let console = UUID(uuidString: text),
              let mac = userInfo[Self.macKey] as? String else { return false }
        guard let client = clients[mac]?.client else { return true }
        pendingOpen = OpenRequest(client: client, console: console)
        return true
    }
}

/// 根视图上：点了控制台的通知，打开那台 Mac 的 Code 标签页、选中那个控制台、展开工作区。
struct MobileConsoleLinkHandler: ViewModifier {
    @Environment(MobileStore.self) private var store
    @Environment(MobileWorkspace.self) private var workspace
    private let notifier = MobileConsoleNotifier.shared

    func body(content: Content) -> some View {
        content
            .onAppear { notifier.start() }
            .onChange(of: notifier.pendingOpen) { _, request in
                guard let request else { return }
                notifier.pendingOpen = nil
                let tab = workspace.openHistory(ClaudeHistoryTab(pairedMac: request.client))
                tab.selectConsole(request.console)
                store.showWorkspace = true
            }
    }
}
