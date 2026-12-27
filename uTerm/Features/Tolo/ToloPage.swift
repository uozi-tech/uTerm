import AppKit
import WebKit

/// 内嵌 Tolo 的网页。没人看得见时把它的内存还回去：网页先存好没发出去的东西才丢掉它，再看时重新加载回到原处；
/// 加载的那一下盖一张它最后的样子。
@MainActor
final class ToloPage: NSView {
    enum Release: Equatable { case released, notShown, kept(String) }

    var releaseDelay: Duration = .seconds(5 * 60)
    var retryDelay: Duration = .seconds(60)

    private(set) var web: WKWebView?
    private let make: () -> WKWebView
    private let load: (WKWebView) async -> Void
    private var cover: NSImageView?
    private var waiting: Task<Void, Never>?
    /// 等网页好了再打开的会话。
    private var session: String?
    private var isReady = false
    /// 加载、恢复都做完了。
    private(set) var isSettled = false
    private(set) var isShown = false

    init(make: @escaping () -> WKWebView, load: @escaping (WKWebView) async -> Void) {
        (self.make, self.load) = (make, load)
        super.init(frame: NSRect(x: 0, y: 0, width: 1180, height: 760))
        for name in [NSWindow.didChangeOcclusionStateNotification, NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        visibilityChanged()
    }

    @objc private func visibilityChanged() {
        setShown(window?.occlusionState.contains(.visible) == true && !NSApp.isHidden)
    }

    /// 平时跟着窗口走；测试直接调。
    func setShown(_ shown: Bool) {
        guard shown != isShown else { return }
        isShown = shown
        waiting?.cancel()
        waiting = nil
        if shown {
            if web == nil { reload() }
        } else {
            waiting = Task { [weak self, releaseDelay] in
                try? await Task.sleep(for: releaseDelay)
                while !Task.isCancelled, let self {
                    guard case .kept = await self.release() else { return }
                    try? await Task.sleep(for: self.retryDelay)
                }
            }
        }
    }

    /// 从头加载：第一次、释放之后、换了地址、出错重试。
    func reload() {
        web?.removeFromSuperview()
        let web = make()
        web.frame = bounds
        web.autoresizingMask = [.width, .height]
        addSubview(web, positioned: .below, relativeTo: cover)
        self.web = web
        (isReady, isSettled) = (false, false)
        Task {
            await load(web)
            await reveal(web)
        }
    }

    func reloadIfShown() { if isShown, web == nil { reload() } }

    /// 请网页存好再丢掉它；它说不行（正在组字、上传、有没保存的内容……）就留着。
    func release(evenIfShown: Bool = false) async -> Release {
        guard let web else { return .notShown }
        let answer = await ask(web, "return JSON.stringify(window.toloPage ? await window.toloPage.release() : { ready: false, reason: 'loading' })")
        let reply = answer.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        guard reply?["ready"] as? Bool == true else { return .kept(reply?["reason"] as? String ?? "no answer") }
        let picture = try? await web.takeSnapshot(configuration: nil)
        // 这会儿可能又露出来了。
        guard evenIfShown || !isShown, self.web === web else { return .kept("shown") }
        if let picture { setCover(Self.compressed(picture)) }
        web.stopLoading()
        web.removeFromSuperview()
        self.web = nil
        (isReady, isSettled) = (false, false)
        return .released
    }

    /// 点了某个会话的通知。网页还没好、已经释放了的，好了再打开。
    func open(session: String) {
        self.session = session
        if isReady { Task { await openSession() } }
    }

    private func openSession() async {
        guard let web, let session else { return }
        self.session = nil
        _ = try? await web.callAsyncJavaScript("window.toloPage.openSession(id)", arguments: ["id": session], in: nil, contentWorld: .page)
    }

    /// 退出前存一次，不久等。
    func save() async {
        guard let web else { return }
        _ = await ask(web, "return String(window.toloPage ? await window.toloPage.save() : false)", limit: .seconds(2))
    }

    private func ask(_ web: WKWebView, _ script: String, limit: Duration = .seconds(10)) async -> String? {
        await withCheckedContinuation { continuation in
            var pending: CheckedContinuation<String?, Never>? = continuation
            func finish(_ value: String?) { pending?.resume(returning: value); pending = nil }
            web.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { finish((try? $0.get()) as? String) }
            Task { try? await Task.sleep(for: limit); finish(nil) }
        }
    }

    private func setCover(_ picture: NSImage) {
        cover?.removeFromSuperview()
        let view = NSImageView(frame: bounds)
        view.image = picture
        view.imageScaling = .scaleAxesIndependently
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        cover = view
    }

    /// 一整窗的位图有几十 MB；压缩过的只在画的时候解开。
    private static func compressed(_ picture: NSImage) -> NSImage {
        guard let tiff = picture.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]),
              let image = NSImage(data: png) else { return picture }
        image.size = picture.size
        return image
    }

    private func reveal(_ web: WKWebView) async {
        for _ in 0..<200 {
            guard self.web === web else { return }
            if await ask(web, "return String(Boolean(window.toloPage))", limit: .seconds(1)) == "true" { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        try? await Task.sleep(for: .milliseconds(150)) // 长会话第一次排版。
        guard self.web === web else { return }
        cover?.removeFromSuperview()
        cover = nil
        isReady = true
        await openSession()
        isSettled = true
        if isShown, window?.isKeyWindow == true { window?.makeFirstResponder(web) }
    }
}

/// 快捷键归谁（docs/tolo-embed.md「快捷键」）。网页会先收到全部 ⌘ 组合键，所以属于 uTerm 的要在给它之前拿走。
nonisolated enum ToloShortcut {
    case uTerm
    /// uTerm 的菜单里也有，但只对终端窗口起作用，在这里归 Tolo，不再传给菜单。
    case tolo
    /// 网页不处理时再给菜单。
    case either

    static func owner(_ key: String, _ modifiers: NSEvent.ModifierFlags) -> ToloShortcut {
        let modifiers = modifiers.intersection([.command, .shift, .option, .control])
        switch (key.lowercased(), modifiers) {
        case ("w", .command), ("n", .command), ("n", [.command, .shift]), (",", .command), ("q", .command), ("h", .command),
             ("h", [.command, .option]), ("m", .command), ("k", [.command, .option]), ("`", .command): return .uTerm
        case ("t", .command), ("s", .command), ("d", .command), ("d", [.command, .shift]): return .tolo
        default: return .either
        }
    }
}

final class ToloWebView: WKWebView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // 不看输入法之外的布局差别：和菜单一样按字符认。
        switch ToloShortcut.owner(event.charactersIgnoringModifiers ?? "", event.modifierFlags) {
        case .uTerm: return NSApp.mainMenu?.performKeyEquivalent(with: event) == true || super.performKeyEquivalent(with: event)
        case .tolo:
            _ = super.performKeyEquivalent(with: event)
            return true
        case .either: return super.performKeyEquivalent(with: event)
        }
    }
}
