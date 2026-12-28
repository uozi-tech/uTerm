import AppKit
import Foundation

/// bot 窗口的身份：只有一扇，相等与哈希不看 `id`。`id` 是窗口在会话注册表里的身份。
nonisolated struct BotWindowID: Codable, Hashable, Sendable, Identifiable {
    let id: UUID

    init(id: UUID = UUID()) { self.id = id }

    static func == (lhs: Self, rhs: Self) -> Bool { true }
    func hash(into hasher: inout Hasher) {}
}

/// bot 窗口的路由：整个 App 只有一扇。开着就带到前台、直接在里面做；没开就开一扇（`BotWindowID` 只能在 Scene 环境里开，
/// 开窗口的入口由 App 装进来），窗口准备好之后再做（`register`）。
@MainActor
final class BotWindowRouter {
    static let shared = BotWindowRouter()

    /// 窗口准备好之后要在它的模型上做的事。
    typealias Step = @MainActor (TerminalWindowModel) -> Void

    /// 开窗口（App 在 Scene 环境里装）。
    var openWindow: (@MainActor (BotWindowID) -> Void)?

    private struct Entry {
        let id: UUID
        weak var window: NSWindow?
        weak var model: TerminalWindowModel?
    }

    /// 已经请求打开、还没准备好的窗口。这段时间里再来的请求等它，不另开。
    private struct Opening {
        let id: UUID
        let deadline: ContinuousClock.Instant
        var steps: [Step] = []
    }

    private var entry: Entry?
    private var opening: Opening?
    private let openingTimeout: Duration

    init(openingTimeout: Duration = .seconds(5)) {
        self.openingTimeout = openingTimeout
    }

    var model: TerminalWindowModel? { entry?.model }

    // MARK: 登记

    /// 窗口准备好时登记。返回等着它的那些事。
    @discardableResult
    func register(windowID: UUID, window: NSWindow?, model: TerminalWindowModel) -> [Step] {
        entry = Entry(id: windowID, window: window ?? (entry?.id == windowID ? entry?.window : nil), model: model)
        defer { opening = nil }
        return opening?.steps ?? []
    }

    /// 窗口对象晚于模型拿到时补上。
    func update(windowID: UUID, window: NSWindow?) {
        guard let window, entry?.id == windowID else { return }
        entry?.window = window
    }

    /// 窗口关了（或者一出来就关了）：等着它的事也放掉，下一次再开时重新开。
    func unregister(windowID: UUID) {
        if entry?.id == windowID { entry = nil }
        if opening?.id == windowID { opening = nil }
    }

    // MARK: 打开

    /// 打开窗口并带到前台，准备好之后做 `step`（已经开着就马上做）。
    func open(then step: @escaping Step) {
        if let entry, let model = entry.model {
            entry.window?.bringToFront()
            step(model)
            return
        }
        if opening != nil, ContinuousClock.now < opening!.deadline {
            opening!.steps.append(step)
            return
        }
        let id = UUID()
        opening = Opening(id: id, deadline: .now + openingTimeout, steps: [step])
        openWindow?(BotWindowID(id: id))
    }

    /// 「打开 bot」（⌥⌘K）、点了 bot 的通知：选中 `botID`（缺省第一个）。
    func showBot(_ botID: UUID? = nil) {
        let target = botID ?? BotStore.shared.profiles.first?.id
        open { $0.showBot(target) }
    }

    /// 点了会话的通知：bot 和它派出的任务在这里看；别的会话（iPhone 起的、升级前留下的）这台 Mac 上没有界面了，说一声。
    func showChat(_ remoteID: String) {
        let chats = CodeTabChatHost.live
        Task {
            // App 刚启动时还没连上。
            if chats.isAvailable() { await chats.host.start() }
            guard let chat = chats.host.sessions.first(where: { $0.remoteID == remoteID }) else { return OldSessionNotice.show() }
            let bot = chat.botID ?? BotStore.shared.profiles.first { profile in
                BotRuntime.shared.driver(for: profile.id)?.tasks.contains { $0 === chat } == true
            }?.id
            guard let bot else { return OldSessionNotice.show() }
            open { model in
                model.showBot(bot)
                if chat.task != nil { model.bots?.openBeside(chat) }
            }
        }
    }
}
