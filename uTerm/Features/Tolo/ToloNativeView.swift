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
    /// 隔多久看一次画面；连着几次空白、没答复才算坏了：刚起来时要加载，忙的时候会慢。
    var watchInterval: Duration = .seconds(10)
    static let blankLimit = 3

    /// 登一次，回 cookie。
    var signIn: () async -> String? = { nil }
    /// 强行结束卡住的扩展：系统会接着用还活着的那个，不结束就一直是坏的。
    var end: (Int32) async -> Void = { _ in }
    /// 找不到自己的扩展时，请系统重新认一遍这份 App。
    var register: () async -> Void = {}
    /// 起不来，或者反复断开：窗口里说明，等用户点重试。
    var onGiveUp: (String) -> Void = { _ in }
    private(set) var isActive = false
    /// 核对过是这份 App 里的扩展，也叫它开始了。
    private(set) var isStarted = false
    /// 起来过：再起时请它回到原来的会话和位置。
    private var wasStarted = false
    /// 断开后重来了几次（自检用）。
    private(set) var reconnections = 0

    private let host = EXHostViewController()
    private var connection: NSXPCConnection?
    private var start: Start?
    /// 核对过是这份 App 里的扩展，在等 `show` 给地址。
    private var isWaiting = false
    private var losses: [Date] = []
    /// 界面还没起来时要打开的会话、目录；后来的顶掉先前的。
    private var session: String?
    private var directory: String?
    private var opening: Task<Void, Never>?
    private var watching: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        host.delegate = self
        host.placeholderView = Self.placeholder()
        host.view.frame = bounds
        host.view.autoresizingMask = [.width, .height]
        addSubview(host.view)
    }

    required init?(coder: NSCoder) { nil }

    /// 没起来、没连上时露出来的：不能是一片白。
    private static func placeholder() -> NSView {
        let view = NSView(), spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        return view
    }

    /// 先把扩展的进程起好，不等后台：两边各要零点几秒，一起起就不用加在一起等。
    func prepare() {
        guard start == nil, !isActive, opening == nil else { return }
        launch()
    }

    /// 同样的地址、界面还连着就什么也不做；地址变了、界面没了就换一个新的扩展进程。
    func show(_ start: Start) {
        guard start != self.start || !isActive && opening == nil else { return }
        let isPrepared = self.start == nil && (isActive || opening != nil || host.configuration != nil)
        self.start = start
        guard isPrepared else { return launch() }
        if isWaiting { begin(start) }
    }

    /// 窗口开着没有。关着时后台会自己退出，界面不把连不上当回事；再开时先等后台，不报错，这时发出去的也等着。
    var isOpen = false {
        didSet { if isOpen != oldValue { tell(isOpen ? "windowOpened" : "windowClosed") } }
    }

    /// 后台好了（或者起不来，不用再等）。`isNew`：换了一份，马上重新接上，不等界面自己下一次重试。
    func serverReady(isNew: Bool) { tell("serverReady", ["restarted": isNew]) }

    private func tell(_ event: String, _ data: [String: Bool] = [:]) {
        guard isStarted else { return }
        remote?.tell(event, data: (try? JSONEncoder().encode(data)) ?? Data("{}".utf8))
    }

    /// 每次都重新找：App 换了位置、更新了，之前找到的那份就不能用了；系统刚改完登记的一小会儿里也可能找不到。
    private func launch(after delay: Duration = .zero, ending pid: Int32? = nil) {
        opening?.cancel()
        disconnect()
        opening = Task {
            if let pid { await end(pid) }
            try? await Task.sleep(for: delay)
            for attempt in 0..<6 {
                guard !Task.isCancelled else { return }
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                if attempt == 2 { await register() }
                guard let identity = await Self.find() else { continue }
                guard !Task.isCancelled else { return }
                opening = nil
                host.configuration = .init(appExtension: identity, sceneID: "main")
                return
            }
            guard !Task.isCancelled else { return }
            opening = nil
            giveUp(String(localized: "找不到 Tolo 的界面扩展，可能在系统设置里被关掉了"))
        }
    }

    /// 先把连接拿掉再收画面：之后系统报的断开就认得出是自己做的。
    private func disconnect() {
        watching?.cancel()
        let old = connection
        connection = nil
        old?.invalidate()
        (isActive, isStarted, isWaiting) = (false, false, false)
        host.configuration = nil
    }

    /// 不是自己收的，界面没了：崩溃、被系统结束（更新、注销扩展时是正常结束，不带错误）、画面空白。
    private func lost(_ why: String, isStuck: Bool = false) {
        guard start != nil else { return disconnect() } // 还没用上；`show` 时重新起。
        let stuck = isStuck ? connection?.processIdentifier : nil
        AppLogger.notice("Tolo 的界面断开：\(why)", category: "tolo")
        losses.removeAll { $0.timeIntervalSinceNow < -60 }
        losses.append(Date())
        reconnections += 1
        guard losses.count < Self.retryLimit else { 
            if let stuck { Task { await end(stuck) } }
            return giveUp(String(localized: "Tolo 的界面反复退出"))
        }
        launch(after: .milliseconds(500), ending: stuck)
    }

    /// 进程活着不等于看得见。只在窗口露着时看：藏着时系统可能不让它画。
    private func watch() {
        watching?.cancel()
        watching = Task { [weak self] in
            var blanks = 0
            while let interval = self?.watchInterval, (try? await Task.sleep(for: interval)) != nil {
                guard let self, self.isStarted else { return }
                guard self.isShown() else { continue }
                blanks = await self.isDrawn() ? 0 : blanks + 1
                guard !Task.isCancelled else { return }
                if blanks >= Self.blankLimit { return self.lost("画面是空的，或者没有答复", isStuck: true) }
            }
        }
    }

    /// 用户看得见它。自检的窗口在屏幕外面，另给。
    lazy var isShown: () -> Bool = { [unowned self] in window.map { $0.isVisible && $0.occlusionState.contains(.visible) } == true && !isHiddenOrHasHiddenAncestor }

    private func isDrawn() async -> Bool {
        guard let connection else { return false }
        return await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock(initialState: false)
            let answer: @Sendable (Bool) -> Void = { value in if done.withLock({ defer { $0 = true }; return !$0 }) { continuation.resume(returning: value) } }
            Task { try? await Task.sleep(for: .seconds(5)); answer(false) }
            guard let remote = connection.remoteObjectProxyWithErrorHandler({ @Sendable _ in answer(false) }) as? ToloUIRemote else { return answer(false) }
            remote.isDrawn(reply: answer)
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
        opening = nil
        start = nil
        disconnect()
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

    struct Inspection { var didType: Bool; var colors: Int; var picture: Data?; var typed: String }

    #if DEBUG
    struct Pressed { var didPress: Bool; var texts: [String]; var buttons: [String] }

    func press(_ label: String?) async -> Pressed? {
        guard isStarted, let connection else { return nil }
        return await withCheckedContinuation { continuation in
            let remote = connection.remoteObjectProxyWithErrorHandler { @Sendable _ in continuation.resume(returning: nil) } as? ToloUIRemote
            guard let remote else { return continuation.resume(returning: nil) }
            remote.press(label) { continuation.resume(returning: Pressed(didPress: $0, texts: $1, buttons: $2)) }
        }
    }

    /// 给自检用。
    func inspect(typing text: String?, sends: Bool = false) async -> Inspection? {
        guard isStarted, let connection else { return nil }
        return await withCheckedContinuation { continuation in
            let remote = connection.remoteObjectProxyWithErrorHandler { @Sendable _ in continuation.resume(returning: nil) } as? ToloUIRemote
            guard let remote else { return continuation.resume(returning: nil) }
            remote.inspect(typing: text, sends: sends) { continuation.resume(returning: Inspection(didType: $0, colors: $1, picture: $2, typed: $3)) }
        }
    }
    #endif

    // MARK: 扩展

    /// 别人的扩展不接。
    private static func find() async -> AppExtensionIdentity? {
        guard let point = try? AppExtensionIdentity.matching(appExtensionPointIDs: point) else { return nil }
        var found = point.makeAsyncIterator()
        let own = (Bundle.main.bundleIdentifier ?? "") + ".ToloUI"
        return await found.next()?.first { $0.bundleIdentifier == own }
    }

    private func giveUp(_ reason: String) {
        let isWanted = start != nil // 只是先起着的，等 `show` 时再试、再说明。
        close()
        if isWanted { onGiveUp(reason) }
    }

    private var remote: ToloUIRemote? { connection?.remoteObjectProxyWithErrorHandler { @Sendable _ in } as? ToloUIRemote } // 出错回调在 XPC 的线程上。
    private var appearanceName: String { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? "dark" : "light" }

    /// 登录着的服务器有变化时也叫一次。
    func showServers() {
        guard isStarted, let remote else { return }
        let list = ToloServers.shared.all.filter(\.isSignedIn).map { ["id": $0.id.uuidString, "name": $0.name] }
        remote.showServers((try? JSONEncoder().encode(list)) ?? Data("[]".utf8))
    }

    private func sendPending() {
        guard isStarted, let remote else { return }
        if let session { remote.openSession(session) }
        if let directory { remote.openDirectory(directory) }
        (session, directory) = (nil, nil)
    }
}

extension ToloNativeView: @preconcurrency EXHostViewControllerDelegate {
    func hostViewControllerDidActivate(_ controller: EXHostViewController) {
        guard let connection = try? controller.makeXPCConnection() else { return }
        connection.remoteObjectInterface = NSXPCInterface(with: ToloUIRemote.self)
        connection.exportedInterface = NSXPCInterface(with: ToloUIOwner.self)
        connection.exportedObject = Owner(view: self)
        // 对面的进程没了，这里最先知道，而且不论它是怎么没的。
        let id = ObjectIdentifier(connection)
        let gone: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, self.connection.map(ObjectIdentifier.init) == id else { return }
                self.lost("进程没了")
            }
        }
        connection.invalidationHandler = gone
        connection.interruptionHandler = gone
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
                if let start = self.start { self.begin(start) } else { self.isWaiting = true }
            }
        }
    }

    static func isInside(_ path: String, _ app: URL) -> Bool {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path.hasPrefix(app.resolvingSymlinksInPath().path + "/")
    }

    private static var wrongCopy: String { String(localized: "系统打开的是另一份 App 里的 Tolo 界面，请退出并删掉旧的那份") }

    private func begin(_ start: Start) {
        (isStarted, isWaiting) = (true, false)
        // `hosts`：能把 SSH 主机接进来；`terminal`：能替它开终端。
        let params = ["app": "uTerm", "hosts": ToloSSHHosts.isOffered ? "on" : "", "terminal": "on", "servers": "on", "resume": wasStarted ? "on" : ""]
        wasStarted = true
        let options: [String: Any] = ["origin": start.origin.absoluteString, "locale": start.locale, "appearance": appearanceName, "params": params]
        remote?.start(options: (try? JSONSerialization.data(withJSONObject: options)) ?? Data())
        if !isOpen { tell("windowClosed") }
        showServers()
        sendPending()
        watch()
    }

    func hostViewControllerWillDeactivate(_ controller: EXHostViewController, error: Error?) {
        // 还没连上就断了（起不来）的在这里；连上之后断的，连接那边先知道。自己收的不带错误。
        guard let error, opening == nil else { return }
        lost(error.localizedDescription)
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
