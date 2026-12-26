import Observation
import SwiftData
import SwiftUI
import UIKit
import UserNotifications

/// 配对的 Mac 上的控制台来了要你注意的事（Claude 的提醒、新的计划卡片、权限确认，`RemoteConsoleInfo.attention`）发成本地通知：
/// 你没在看那个控制台（App 在后台，或者 Code 页的详情不是它）时才发，点通知在 Code 页上打开那台 Mac、选中它。
///
/// 只在和那台 Mac 连着时收得到：uTerm 没有推送（要服务器上放团队的 APNs 钥匙，中继是用户自建的），App 被系统挂起后
/// 就收不到了，回来连上时只补最近的一件。
///
/// 只认「新来的一件」：`attention.seq` 比上次见过的大、而且不是同一条记录（Mac 重启后旧记录的版本号会变大）。
/// 第一次见到的控制台从现在算起，不补发旧的。
@MainActor
@Observable
final class MobileConsoleNotifier {
    static let shared = MobileConsoleNotifier()

    nonisolated static let consoleKey = "uterm.console"
    nonisolated static let macKey = "uterm.console.mac"
    /// Code 里不进终端的会话（在 `agentd` 里的编号）。
    nonisolated static let chatKey = "uterm.chat"
    /// 直连的 SSH 主机（`ServerProfile.id`）；和 `macKey` 二选一。
    nonisolated static let serverKey = "uterm.chat.server"

    /// 点了通知、还没打开的那一个（根视图上的 `MobileConsoleLinkHandler` 消费）。
    var pendingOpen: OpenRequest?

    struct OpenRequest: Equatable {
        let id = UUID()
        /// 发通知时连着的那个客户端；App 被结束后重新打开时没有了，按 `mac` 去配对的 Mac 里找。
        let client: RemoteMacClient?
        /// 那台 Mac（`RemoteMacDirectory.Mac.id`，即设备 ID）。
        let mac: String
        let target: Target

        enum Target: Equatable {
            case console(UUID)
            case chat(String)
            /// 直连主机上的会话。
            case serverChat(String, server: UUID)
        }

        static func == (lhs: OpenRequest, rhs: OpenRequest) -> Bool { lhs.id == rhs.id }
    }

    @ObservationIgnored private var visible: Set<UUID> = []
    @ObservationIgnored private var seen: [String: (seq: Int64, item: String)] = [:]
    /// 每台 Mac 上报过的会话的事（审批、一轮的编号）。
    @ObservationIgnored private var seenChats: [String: Set<String>] = [:]
    @ObservationIgnored private var visibleChats: Set<String> = []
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
        RemoteMacClient.chatAttentionsChanged = { [weak self] client, chats in self?.receive(chats, from: client) }
        AgentdSSHHost.didMake = { [weak self] ssh, id in
            ssh.host.onAttention = { attention, _ in self?.receive(attention, server: id) }
        }
    }

    /// 直连的主机上一个会话的事：同一件只来一次（`AgentdHost.attentions`）。只在 App 开着、连着时有。
    func receive(_ chat: RemoteChatAttention, server: UUID) {
        guard !(isAppActive() && visibleChats.contains(chat.session)) else { return }
        post(chat, place: nil, userInfo: [Self.chatKey: chat.session, Self.serverKey: server.uuidString])
    }

    private func post(_ chat: RemoteChatAttention, place: String?, userInfo: [String: String]) {
        let content = UNMutableNotificationContent()
        content.title = chat.name
        content.subtitle = [chat.kindLabel, place].compactMap { $0 }.joined(separator: " · ")
        content.body = chat.text
        content.sound = .default
        content.threadIdentifier = "chat-\(chat.session)"
        content.userInfo = userInfo
        deliver(UNNotificationRequest(identifier: "chat-\(chat.session)", content: content, trigger: nil))
    }

    func setVisible(chat: String, _ isVisible: Bool) {
        if isVisible { visibleChats.insert(chat) } else { visibleChats.remove(chat) }
    }

    /// 第一次连上时已经在的不算；断开期间错过的，连上时补。
    func receive(_ chats: [RemoteChatAttention], from client: RemoteMacClient) {
        let mac = macKey(client)
        clients[mac] = WeakClient(client: client)
        let previous = seenChats[mac]
        seenChats[mac, default: []].formUnion(chats.map(\.item))
        guard let previous else { return }
        for chat in chats where !previous.contains(chat.item) && !(isAppActive() && visibleChats.contains(chat.session)) {
            post(chat, place: client.macName, userInfo: [Self.chatKey: chat.session, Self.macKey: mac])
        }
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
        content.subtitle = "\(attention.kindLabel(agent: console.agent)) · \(macName)"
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
        userInfo[consoleKey] is String || userInfo[chatKey] is String
    }

    /// 点了通知：打开它。不是控制台的通知返回 false。
    @discardableResult
    func handleClick(_ userInfo: [AnyHashable: Any]) -> Bool {
        if let chat = userInfo[Self.chatKey] as? String, let server = (userInfo[Self.serverKey] as? String).flatMap(UUID.init(uuidString:)) {
            pendingOpen = OpenRequest(client: nil, mac: "", target: .serverChat(chat, server: server))
            return true
        }
        guard let mac = userInfo[Self.macKey] as? String else { return false }
        let console = (userInfo[Self.consoleKey] as? String).flatMap(UUID.init(uuidString:))
        guard let target = console.map(OpenRequest.Target.console) ?? (userInfo[Self.chatKey] as? String).map(OpenRequest.Target.chat) else {
            return false
        }
        pendingOpen = OpenRequest(client: clients[mac]?.client, mac: mac, target: target)
        return true
    }
}

/// 根视图上：点了控制台的通知，在 Code 页上打开那台 Mac、选中那个控制台、切到 Code 页。
/// 发通知时的连接没了（App 被系统结束后从通知点开）就在配对的 Mac 里找那一台；刚启动还没找到它时等它上线再开。
struct MobileConsoleLinkHandler: ViewModifier {
    @Environment(MobileStore.self) private var store
    @Environment(MobileWorkspace.self) private var workspace
    @Environment(RemoteMacDirectory.self) private var directory
    @Environment(\.modelContext) private var context
    @State private var waiting: MobileConsoleNotifier.OpenRequest?
    private let notifier = MobileConsoleNotifier.shared

    func body(content: Content) -> some View {
        content
            .onAppear { notifier.start() }
            .onChange(of: notifier.pendingOpen) { _, request in
                guard let request else { return }
                notifier.pendingOpen = nil
                open(request)
            }
            .onChange(of: onlineMacIDs) { _, _ in
                if let waiting { open(waiting) }
            }
    }

    /// 只在等着的时候才看在线的 Mac（不等时不订阅名单的变化）。
    private var onlineMacIDs: [String] {
        guard waiting != nil else { return [] }
        return directory.macs.filter(\.isOnline).map(\.id)
    }

    private func open(_ request: MobileConsoleNotifier.OpenRequest) {
        if case .serverChat(let id, let server) = request.target {
            guard let host = (try? context.fetch(FetchDescriptor<ServerProfile>(predicate: #Predicate { $0.id == server })))?.first else { return }
            let code = workspace.openHistory(ClaudeHistoryTab(server: host, directory: nil, container: context.container))
            store.showCodePage()
            Task { await code.showChat(remoteID: id) }
            return
        }
        let client = request.client
            ?? directory.macs.first { $0.id == request.mac && $0.isOnline }.map { directory.client(for: $0) }
        guard let client else {
            waiting = request
            return
        }
        waiting = nil
        let code = workspace.openHistory(ClaudeHistoryTab(pairedMac: client))
        switch request.target {
        case .console(let id): code.selectConsole(id)
        case .chat(let id): Task { await code.showChat(remoteID: id) }
        case .serverChat: break
        }
        store.showCodePage()
    }
}
