#if DEBUG
import AppKit
import SwiftUI

/// 打包签名后的这份 App 自己走一遍 bot 窗口：`uTerm --check-bots`（scripts/tolo-native-check.sh 一起跑）。
/// bot 是造的，记录在临时目录里：不读用户的 bot 和会话，不连执行程序，不登记后台。窗口在屏幕外面，点击、按键送进这扇窗口。
@MainActor
enum BotSelfCheck {
    static let isAsked = ProcessInfo.processInfo.arguments.contains("--check-bots")

    static func check() async {
        let suite = "bot-check-\(UUID().uuidString)", folder = FileManager.default.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
        guard let defaults = UserDefaults(suiteName: suite) else { exit(2) }
        let agentd = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { throw AgentdWire.Failure.notReady })
        let store = BotStore(defaults: defaults)
        let first = BotProfile(name: "发布助手", directory: "/tmp/check-a"), second = BotProfile(name: "文档", directory: "/tmp/check-b")
        store.upsert(first)
        store.upsert(second)
        let runtime = BotRuntime(store: store, environment: .init(host: agentd, isAvailable: { false }, use: { _ in .free }, readFile: { _ in throw CocoaError(.fileNoSuchFile) },
                                                                  attachments: { folder.appending(path: $0.uuidString) }),
                                 makeHub: { ConsoleChatHub(consoleID: $0, storage: ConsoleChatStorage(directory: folder.appending(path: $0.uuidString))) })
        CodeTabBots.catalog = CodeTabBots(store: store, runtime: runtime)
        let model = TerminalWindowModel(role: .bots)
        guard let code = model.openBots() else { exit(2) }
        code.chatHost = CodeTabChatHost(isAvailable: { false }, host: agentd, use: { _ in .free }, defaults: defaults)
        code.install(AgentHistoryConnection(preferredDirectory: nil, connect: { _ in throw CancellationError() }))

        let window = ToloSelfCheck.HiddenWindow(contentRect: NSRect(x: 20000, y: 60, width: 1100, height: 700), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: BotWindowView(windowID: BotWindowID(), catalogModel: model).environment(TerminalSessionRegistry()))
        window.orderFront(nil)
        await wait("打开就选中第一个 bot") { code.detail == .bot(first.id) }
        await wait("聊天画出来了") { composer(in: window.contentView) != nil }

        // 侧栏：标题栏 38、顶上一行 44，之后一行一个。
        click(window, x: 90, fromTop: 156)
        await wait("点侧栏里的另一个 bot 就换过去") { code.detail == .bot(second.id) }
        await wait("换过去的聊天也画出来了") { composer(in: window.contentView) != nil }
        try? await Task.sleep(for: .milliseconds(500)) // 原来那个 bot 的聊天这时才撤下。
        // 这个进程不能到前台，点击放不进光标，直接把焦点给它。
        if let field = composer(in: window.contentView) { window.makeFirstResponder(field) }
        report(window.firstResponder is NSTextView, "输入框接得住焦点")
        if let editor = window.firstResponder as? NSTextView {
            editor.insertText("自检", replacementRange: NSRange(location: NSNotFound, length: 0))
            try? await Task.sleep(for: .milliseconds(300))
            key(window, "\r", code: 36)
        }
        await wait("打字、按回车，话进了这个 bot 的聊天") { runtime.hub(for: second.id)?.items.contains { $0.text == "自检" } == true }
        click(window, x: 236, fromTop: 60)
        await wait("点「＋」出新建面板") { code.botEditor != nil }
        code.botEditor = nil
        try? await Task.sleep(for: .milliseconds(500))
        var closes = 0
        model.handleCloseShortcut(window: window) { closes += 1 }
        report(closes == 1, "⌘W 关窗口")
        if let view = window.contentView, let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: picture)
            if let png = picture.representation(using: .png, properties: [:]) { print("PNG " + png.base64EncodedString()) }
        }
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
        exit(0)
    }

    private static func composer(in view: NSView?) -> NSView? {
        guard let view, !view.isHidden else { return nil }
        if let text = view as? NSTextField, text.isEditable { return text }
        if let text = view as? NSTextView, text.isEditable { return text }
        for child in view.subviews { if let found = composer(in: child) { return found } }
        return nil
    }

    private static func click(_ window: NSWindow, x: CGFloat, fromTop y: CGFloat) {
        let point = NSPoint(x: x, y: (window.contentView?.bounds.height ?? 0) - y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) { window.sendEvent(event) }
        }
    }

    private static func key(_ window: NSWindow, _ characters: String, code: UInt16) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) { NSApp.sendEvent(event) }
        }
    }

    private static func wait(_ what: String, until done: () -> Bool) async {
        for _ in 0..<80 where !done() { try? await Task.sleep(for: .milliseconds(100)) }
        report(done(), what)
    }

    private static func report(_ passed: Bool, _ what: String) { print(passed ? "ok   \(what)" : "FAIL \(what)") }
}
#endif
