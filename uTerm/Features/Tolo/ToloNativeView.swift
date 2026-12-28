import AppKit
import ExtensionFoundation
import ExtensionKit

/// tolo 的原生界面（docs/tolo-native-plan.md）：画面在扩展 `ToloUI.appex` 的进程里，这里是它在窗口里的位置，
/// 管拉起、断了重来、传话。扩展崩溃不影响 uTerm。
@MainActor
final class ToloNativeView: NSView {
    struct Start: Equatable {
        var origin: URL
        var locale: String
    }

    /// 包里带着扩展。
    static let isBundled = Bundle.main.url(forResource: "ToloUI", withExtension: "appex", subdirectory: "../Extensions") != nil
    /// 扩展点和扩展自己的标识都从 App 的标识来，换了标识的构建互不相干。
    static let point = (Bundle.main.bundleIdentifier ?? "") + ".tolo-ui"
    /// 一分钟里断了这么多次就不再试。
    static let retryLimit = 3

    /// 登一次，回 cookie。
    var signIn: () async -> String? = { nil }
    /// 起不来，或者反复断开：换别的界面。
    var onGiveUp: (String) -> Void = { _ in }
    private(set) var isActive = false

    private let host = EXHostViewController()
    private var identity: AppExtensionIdentity?
    private var connection: NSXPCConnection?
    private var start: Start?
    private var losses: [Date] = []
    /// 界面还没起来时点的通知。
    private var session: String?
    private var opening: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        host.delegate = self
        host.placeholderView = NSView()
        host.view.frame = bounds
        host.view.autoresizingMask = [.width, .height]
        addSubview(host.view)
    }

    required init?(coder: NSCoder) { nil }

    /// 同样的地址再来一次什么也不做；地址变了就换一个新的扩展进程。
    func show(_ start: Start) {
        guard start != self.start || opening == nil && identity == nil else { return }
        self.start = start
        guard identity == nil else { return restart() }
        opening = Task {
            defer { opening = nil }
            identity = await Self.find()
            guard identity != nil else { return giveUp(String(localized: "找不到 Tolo 的界面扩展，可能在系统设置里被关掉了")) }
            restart()
        }
    }

    func open(session: String) {
        self.session = session
        sendSession()
    }

    func close() {
        opening?.cancel()
        connection?.invalidate()
        connection = nil
        host.configuration = nil
        (start, isActive) = (nil, false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        remote?.set("appearance", value: appearanceName)
    }

    /// 事件先到 uTerm 的那种情形；先到扩展的见 `Owner.pressed`。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        switch ToloShortcut.owner(event.charactersIgnoringModifiers ?? "", event.modifierFlags) {
        case .uTerm: return NSApp.mainMenu?.performKeyEquivalent(with: event) == true || super.performKeyEquivalent(with: event)
        case .tolo:
            _ = super.performKeyEquivalent(with: event)
            return true
        case .either: return super.performKeyEquivalent(with: event)
        }
    }

    fileprivate func pressed(_ characters: String, _ modifiers: NSEvent.ModifierFlags, _ keyCode: UInt16) {
        guard let window, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                       context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode) else { return }
        _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
    }

    // MARK: 扩展

    /// 别人的扩展不接。
    private static func find() async -> AppExtensionIdentity? {
        guard let point = try? AppExtensionIdentity.matching(appExtensionPointIDs: point) else { return nil }
        var found = point.makeAsyncIterator()
        let own = (Bundle.main.bundleIdentifier ?? "") + ".ToloUI"
        return await found.next()?.first { $0.bundleIdentifier == own }
    }

    private func restart() {
        guard let identity else { return }
        connection?.invalidate()
        connection = nil
        isActive = false
        host.configuration = nil
        host.configuration = .init(appExtension: identity, sceneID: "main")
    }

    private func giveUp(_ reason: String) {
        close()
        onGiveUp(reason)
    }

    private var remote: ToloUIRemote? { connection?.remoteObjectProxyWithErrorHandler { _ in } as? ToloUIRemote }
    private var appearanceName: String { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? "dark" : "light" }

    private func sendSession() {
        guard isActive, let session, let remote else { return }
        self.session = nil
        remote.openSession(session)
    }
}

extension ToloNativeView: @preconcurrency EXHostViewControllerDelegate {
    func hostViewControllerDidActivate(_ controller: EXHostViewController) {
        guard let start, let connection = try? controller.makeXPCConnection() else { return }
        connection.remoteObjectInterface = NSXPCInterface(with: ToloUIRemote.self)
        connection.exportedInterface = NSXPCInterface(with: ToloUIOwner.self)
        connection.exportedObject = Owner(view: self)
        connection.resume()
        self.connection = connection
        isActive = true
        let options = ["origin": start.origin.absoluteString, "locale": start.locale, "appearance": appearanceName]
        remote?.start(options: (try? JSONSerialization.data(withJSONObject: options)) ?? Data())
        sendSession()
    }

    func hostViewControllerWillDeactivate(_ controller: EXHostViewController, error: Error?) {
        // 自己换的、收起来的不算；真断开时带着错误。
        guard error != nil, start != nil else { return }
        connection?.invalidate()
        connection = nil
        isActive = false
        losses.removeAll { $0.timeIntervalSinceNow < -60 }
        losses.append(Date())
        guard losses.count < Self.retryLimit else { return giveUp(String(localized: "Tolo 的界面反复退出")) }
        Task { if start != nil, !isActive { restart() } }
    }

    /// XPC 从别的线程来。
    private nonisolated final class Owner: NSObject, ToloUIOwner, @unchecked Sendable {
        private weak var view: ToloNativeView?
        init(view: ToloNativeView) { self.view = view }
        func signIn(reply: @escaping @Sendable (String?) -> Void) { Task { @MainActor in reply(await view?.signIn()) } }
        func pressed(_ characters: String, modifiers: UInt, keyCode: UInt16) {
            Task { @MainActor in view?.pressed(characters, .init(rawValue: modifiers), keyCode) }
        }
    }
}
