import AppKit

/// 退出 App 时终端（本机 shell 和 SSH）、Code 会话和 bot 怎么办。默认都是留着：重启、崩溃、Xcode Stop、Sparkle 更新都不该打断里面跑的东西。
/// 只有用户按 ⌘Q 时才问一声。
@MainActor
final class TerminalQuitPolicy {
    static let shared = TerminalQuitPolicy()
    /// 设置页也读写这个键。
    static let behaviorKey = DefaultsKey.terminalQuitBehavior

    enum Behavior: String, CaseIterable {
        case ask, keep
        /// 全部结束：终端、Code 会话和 bot。
        case endAll
        /// 旧版存的「全部结束」，那时只管终端：有会话在跑时再问一次。
        case end
    }

    private(set) var isQuitting = false
    private(set) var endsSessionsOnQuit = false
    /// 数一数、停下 Code 会话和 bot；测试换成假的。
    var daemon: (ongoing: () -> Int, stop: () -> Void) = ({ AgentdDaemon.shared.host.ongoing }, { AgentdDaemon.shared.stopBeforeQuit() })
    /// Sparkle 要重启 App 装更新，这时不弹框。
    var isRelaunchingForUpdate = false

    private init() {}

    private var liveCount: Int {
        HeldTerminalSessions.all.filter { $0.connectionState == .connected }.count
    }

    /// `applicationShouldTerminate` 用。返回 false = 用户取消了退出。
    func confirmQuit() -> Bool {
        switch decide(terminals: liveCount, chats: daemon.ongoing()) {
        case .keep: endsSessionsOnQuit = false
        case .end: endsSessionsOnQuit = true
        case .cancel: return false
        }
        isQuitting = true
        return true
    }

    /// 后面的环节（没上传的文件）取消了退出。
    func quitCancelled() {
        isQuitting = false
        endsSessionsOnQuit = false
    }

    enum Decision { case keep, end, cancel }

    private func decide(terminals: Int, chats: Int) -> Decision {
        guard !isRelaunchingForUpdate, !isSystemQuit else { return .keep }
        let stored = UserDefaults.standard.string(forKey: Self.behaviorKey).flatMap(Behavior.init(rawValue:)) ?? .ask
        return Self.decision(stored, terminals: terminals, chats: chats) ?? ask(terminals: terminals, chats: chats)
    }

    /// 不用问就能定的；nil = 要问。
    static func decision(_ behavior: Behavior, terminals: Int, chats: Int) -> Decision? {
        guard terminals > 0 || chats > 0 else { return behavior == .endAll ? .end : .keep }
        return switch behavior {
        case .keep: .keep
        case .endAll: .end
        case .end: chats == 0 ? .end : nil
        case .ask: nil
        }
    }

    static func question(terminals: Int, chats: Int) -> (title: String, text: String) {
        guard chats > 0 else {
            return (String(localized: "还有 \(terminals) 个终端在运行"),
                    String(localized: "选择保留，终端里的程序会继续运行，下次打开 uTerm 时自动接回。"))
        }
        let text = String(localized: "选择保留，它们会继续运行，包括后台命令和 bot 的定时，下次打开 uTerm 时自动接回。")
        let count = String(localized: "\(chats) 个 Code 会话或 bot", comment: "退出时还在运行的，拼进「还在运行：」后面")
        guard terminals > 0 else { return (String(localized: "还在运行：\(count)", comment: "退出时的提示；参数是「2 个终端、1 个 Code 会话或 bot」"), text) }
        let both = [String(localized: "\(terminals) 个终端", comment: "退出时还在运行的，拼进「还在运行：」后面"), count]
            .joined(separator: String(localized: "、", comment: "并列项之间的分隔符"))
        return (String(localized: "还在运行：\(both)", comment: "退出时的提示；参数是「2 个终端、1 个 Code 会话或 bot」"), text)
    }

    private func ask(terminals: Int, chats: Int) -> Decision {
        let alert = NSAlert(), question = Self.question(terminals: terminals, chats: chats)
        alert.messageText = question.title
        alert.informativeText = question.text
        alert.addButton(withTitle: String(localized: "保留并退出"))
        alert.addButton(withTitle: String(localized: "全部结束并退出"))
        alert.addButton(withTitle: String(localized: "取消"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "记住选择，不再询问")
        let decision: Decision
        switch alert.runModal() {
        case .alertFirstButtonReturn: decision = .keep
        case .alertSecondButtonReturn: decision = .end
        default: return .cancel
        }
        if alert.suppressionButton?.state == .on {
            UserDefaults.standard.set((decision == .end ? Behavior.endAll : Behavior.keep).rawValue, forKey: Self.behaviorKey)
        }
        return decision
    }

    /// 注销、关机、重启时系统发的退出：系统不等人回答，进程也随之结束。
    private var isSystemQuit: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication,
              let reason = event.attributeDescriptor(forKeyword: kAEQuitReason)?.typeCodeValue else { return false }
        return [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown]
            .contains(AEEventID(reason))
    }

    /// 进程马上结束。存最后一次检查点，要结束的告诉 holder 结束。
    func applicationWillTerminate() {
        isQuitting = true
        // 退出前最后一刻改的布局还在攒批里：趁连接还在写进 holder，下次按它接回。
        HeldLayoutWriters.flushPending()
        for session in HeldTerminalSessions.all {
            session.finishHeldForQuit(endingSession: endsSessionsOnQuit)
        }
        if endsSessionsOnQuit {
            daemon.stop()
            if ToloHost.isBundled { ToloHost.shared.stopBeforeQuit() }
        }
    }
}
