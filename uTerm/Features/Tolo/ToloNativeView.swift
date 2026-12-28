import AppKit
import ExtensionFoundation
import ExtensionKit
import os

/// tolo 的原生界面（docs/tolo-native-plan.md）：画面在扩展 `ToloUI.appex` 的进程里，这里是它在窗口里的位置，
/// 管拉起、断了重来、传话。扩展崩溃不影响 uTerm。
@MainActor
final class ToloNativeView: NSView {
    struct Start: Equatable {
        var origin: URL
        var locale: String
    }

    /// 包里带着扩展。
    static let isBundled = isBundled(in: Bundle.main.bundleURL)
    /// 不用 `Bundle.url(forResource:…)`：它不认 Resources 以外的目录，带着扩展也说没有。
    static func isBundled(in app: URL) -> Bool { FileManager.default.fileExists(atPath: app.appending(path: "Contents/Extensions/ToloUI.appex/Contents/Info.plist").path) }
    /// 扩展点和扩展自己的标识都从 App 的标识来，换了标识的构建互不相干。
    static let point = (Bundle.main.bundleIdentifier ?? "") + ".tolo-ui"
    /// 一分钟里断了这么多次就不再试。
    static let retryLimit = 3

    /// 登一次，回 cookie。
    var signIn: () async -> String? = { nil }
    /// 起不来，或者反复断开：窗口里说明，等用户点重试。
    var onGiveUp: (String) -> Void = { _ in }
    private(set) var isActive = false
    /// 核对过是这份 App 里的扩展，也叫它开始了。
    private(set) var isStarted = false

    private let host = EXHostViewController()
    private var identity: AppExtensionIdentity?
    private var connection: NSXPCConnection?
    private var start: Start?
    private var losses: [Date] = []
    /// 界面还没起来时要打开的会话、目录；后来的顶掉先前的。
    private var session: String?
    private var directory: String?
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
        (self.session, directory) = (session, nil)
        sendPending()
    }

    func open(directory: String) {
        (session, self.directory) = (nil, directory)
        sendPending()
    }

    /// 退出前请界面存好没发出去的，最多等两秒。
    func save() async {
        guard isStarted, let connection else { return }
        await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable () -> Void = { if done.withLock({ defer { $0 = true }; return !$0 }) { continuation.resume() } }
            Task { try? await Task.sleep(for: .seconds(2)); finish() }
            (connection.remoteObjectProxyWithErrorHandler { @Sendable _ in finish() } as? ToloUIRemote)?.save(reply: finish)
        }
    }

    func close() {
        opening?.cancel()
        connection?.invalidate()
        connection = nil
        host.configuration = nil
        (start, isActive, isStarted) = (nil, false, false)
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

    /// 盖在 `view` 上面的图层：它自己和每一级上层后面画的、碰得到它的都算。鼠标要能进扩展，这里必须是空的（`ToloCard`）。
    static func layersCovering(_ view: NSView) -> [CALayer] {
        guard var layer = view.layer else { return [] }
        var found: [CALayer] = []
        let target = layer
        while let parent = layer.superlayer {
            let siblings = parent.sublayers ?? [], index = siblings.firstIndex { $0 === layer } ?? 0
            for (i, other) in siblings.enumerated() where other !== layer && !other.isHidden && other.opacity > 0 {
                let isAbove = other.zPosition > layer.zPosition || other.zPosition == layer.zPosition && i > index
                if isAbove, !other.convert(other.bounds, to: target).insetBy(dx: 2, dy: 2).intersection(target.bounds.insetBy(dx: 2, dy: 2)).isEmpty { found.append(other) }
            }
            layer = parent
        }
        return found
    }

    struct Inspection { var didType: Bool; var colors: Int; var picture: Data? }

    /// 给自检用。
    func inspect(typing text: String?) async -> Inspection? {
        guard isStarted, let connection else { return nil }
        return await withCheckedContinuation { continuation in
            let remote = connection.remoteObjectProxyWithErrorHandler { @Sendable _ in continuation.resume(returning: nil) } as? ToloUIRemote
            guard let remote else { return continuation.resume(returning: nil) }
            remote.inspect(typing: text) { continuation.resume(returning: Inspection(didType: $0, colors: $1, picture: $2)) }
        }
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
        (isActive, isStarted) = (false, false)
        host.configuration = nil
        host.configuration = .init(appExtension: identity, sceneID: "main")
    }

    private func giveUp(_ reason: String) {
        close()
        onGiveUp(reason)
    }

    private var remote: ToloUIRemote? { connection?.remoteObjectProxyWithErrorHandler { @Sendable _ in } as? ToloUIRemote } // 出错回调在 XPC 的线程上。
    private var appearanceName: String { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? "dark" : "light" }

    private func sendPending() {
        guard isStarted, let remote else { return }
        if let session { remote.openSession(session) }
        if let directory { remote.openDirectory(directory) }
        (session, directory) = (nil, nil)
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
        // 旧的扩展不认得这一句，也算不是这份 App 里的。
        let current = ObjectIdentifier(connection)
        let asked = connection.remoteObjectProxyWithErrorHandler { @Sendable [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1)) // 刚好崩溃的话，下面那个会先处理。
                if let self, self.connection.map(ObjectIdentifier.init) == current { self.giveUp(Self.wrongCopy) }
            }
        } as? ToloUIRemote
        asked?.location { [weak self] path in
            Task { @MainActor in
                guard let self, self.connection.map(ObjectIdentifier.init) == current else { return }
                guard Self.isInside(path, Bundle.main.bundleURL) else { return self.giveUp(Self.wrongCopy) }
                self.begin(start)
            }
        }
    }

    static func isInside(_ path: String, _ app: URL) -> Bool {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path.hasPrefix(app.resolvingSymlinksInPath().path + "/")
    }

    private static var wrongCopy: String { String(localized: "系统打开的是另一份 App 里的 Tolo 界面，请退出并删掉旧的那份") }

    private func begin(_ start: Start) {
        isStarted = true
        // `hosts`：能把 SSH 主机接进来；`terminal`：能替它开终端。
        let params = ["app": "uTerm", "hosts": ToloSSHHosts.isOffered ? "on" : "", "terminal": "on"]
        let options: [String: Any] = ["origin": start.origin.absoluteString, "locale": start.locale, "appearance": appearanceName, "params": params]
        remote?.start(options: (try? JSONSerialization.data(withJSONObject: options)) ?? Data())
        sendPending()
    }

    func hostViewControllerWillDeactivate(_ controller: EXHostViewController, error: Error?) {
        // 自己换的、收起来的不算；真断开时带着错误。
        guard error != nil, start != nil else { return }
        connection?.invalidate()
        connection = nil
        (isActive, isStarted) = (false, false)
        losses.removeAll { $0.timeIntervalSinceNow < -60 }
        losses.append(Date())
        guard losses.count < Self.retryLimit else { return giveUp(String(localized: "Tolo 的界面反复退出")) }
        Task { if start != nil, !isActive { restart() } }
    }

    /// XPC 从别的线程来。
    nonisolated final class Owner: NSObject, ToloUIOwner, @unchecked Sendable {
        private weak var view: ToloNativeView?
        init(view: ToloNativeView) { self.view = view }
        func signIn(reply: @escaping @Sendable (String?) -> Void) { Task { @MainActor in reply(await view?.signIn()) } }
        func call(_ name: String, data: Data, reply: @escaping @Sendable (Bool) -> Void) { Task { @MainActor in reply(ToloAppCall.perform(name, data)) } }
        func pressed(_ characters: String, modifiers: UInt, keyCode: UInt16) {
            Task { @MainActor in view?.pressed(characters, .init(rawValue: modifiers), keyCode) }
        }
    }
}
