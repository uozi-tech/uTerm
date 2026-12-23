import AppKit
import Foundation

/// 和一台 Mac 互传剪贴板与拖放里的文件、文件夹、截图：主控端这一侧，每条连接一个（协议见 `RemoteShareProtocol`）。
///
/// 远程桌面窗口和独立远程窗口都用它，两边只接几行：⌘V 时调 `paste`、松手时调 `drop`、窗口成为当前窗口时调
/// `windowActivated`、拖到窗口外时调 `takeDrag`。内容的收发都由这边发起，全程在后台；主线程上只有开头和结尾。
@MainActor
final class RemoteShareController {
    private weak var client: RemoteMacClient?
    private let board: any RemoteShareBoard
    private let pasteboard: NSPasteboard
    private let folder: URL
    let status: RemoteShareStatus

    /// 那台 Mac 剪贴板里、此刻作数的那一份。
    private(set) var remoteOffer: RemoteShareOffer?
    /// 那台 Mac 上正被拖着的。只在本机左键按着时有用。
    private(set) var dragOffer: RemoteShareOffer?
    /// 左键已经拖出窗口、那台 Mac 的清单却还没到：到了就调一次。
    var onDragOffer: (@MainActor (RemoteShareOffer) -> Void)?
    /// 当前窗口是独立远程窗口时，每份拖放清单都转给它的代理进程。
    var onProxyDragOffer: (@MainActor (RemoteShareOffer) -> Void)?

    /// 推过屏幕边缘来的（`RemoteBridgeFileDrop` 等着时才有）。
    var onBridgedDrag: (@MainActor (RemoteShareOffer) -> Void)?

    /// 代理进程拖出去的那一份：左键抬起之后才来取内容。
    private var dragOfferTaken: RemoteShareOffer?

    /// 一份内容取回来的那一趟。取好了也留着，再粘贴直接用。
    private final class Fetch {
        var task: Task<[URL], Error>?
        /// 正在跑的传输，取消按钮和「令牌作废了」都停它。
        var cancel: (() -> Void)?
        let progress = RemoteShareProgress()
        /// 没人在等、自己先取的。有人来等了就变成 false：出进度条、能取消、不限大小。
        var isPrefetch: Bool
        var row: UUID?
        /// 那台 Mac 说不能再传了，附原因。
        var refused: RemoteFileError?
        init(isPrefetch: Bool) { self.isPrefetch = isPrefetch }
    }

    private var fetches: [UUID: Fetch] = [:]
    /// 正往那台 Mac 推的：令牌 → 停下它。
    private var uploads: [UUID: (RemoteFileError) -> Void] = [:]
    private var prepareWaiters: [UUID: CheckedContinuation<UUID, Error>] = [:]
    /// 报给那台 Mac、它可能来要的本机剪贴板。
    private var localOffer: LocalOffer?
    private struct LocalOffer {
        var token: UUID
        var items: [RemoteShareItem]
        var skipped: Int
        /// 那台 Mac 会自己先来取着备用，没人在等：不出进度条，没成也不提示。
        var isQuiet = false
        var make: @Sendable () throws -> RemoteShareSource
    }
    /// 跨屏的剪贴板自动同步正管着这台：窗口成为当前窗口时不用再报一遍。
    var isClipboardSynced = false
    private var seenLocalChange: Int
    /// 已经改放成现成文件的那一份。
    private var landed: UUID?
    private var pasteMonitor: Any?
    private static var all: [Weak] = []

    private struct Weak { weak var value: RemoteShareController? }

    /// 用到这条连接的画面。一路都没在控制时，那台 Mac 说拷贝了什么一概不理。
    private var sessions: [WeakSession] = []
    private struct WeakSession { weak var value: RemoteDesktopSession? }
    /// 截图自动先取回来的上限，按实际收到的字节算。
    static let prefetchLimit: Int64 = 64 * 1024 * 1024
    private let prefetchLimit: Int64

    init(client: RemoteMacClient, board: any RemoteShareBoard = RemoteSystemShareBoard.shared,
         pasteboard: NSPasteboard = .general, folder: URL = RemoteShareController.defaultFolder,
         status: RemoteShareStatus = .shared, prefetchLimit: Int64 = RemoteShareController.prefetchLimit) {
        self.prefetchLimit = prefetchLimit
        self.client = client
        self.board = board
        self.pasteboard = pasteboard
        self.folder = folder
        self.status = status
        // 开着窗口之前就在剪贴板里的，不主动报过去（按 ⌘V 照样粘得过去）。
        seenLocalChange = pasteboard.changeCount
        client.shareController = self
        client.onShare = { [weak self] in self?.receive($0) }
        client.onShareLinkClosed = { [weak self] in self?.linkClosed() }
        Self.all.removeAll { $0.value == nil }
        Self.all.append(Weak(value: self))
    }

    static var defaultFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("RemoteShare", isDirectory: true)
    }

    /// 这一路画面能不能互传：两端都是认得它的 Mac、有控制权。没有就建一个。
    static func attached(to session: RemoteDesktopSession) -> RemoteShareController? {
        guard session.external == nil, session.canControl, isSupported(session.client) else { return nil }
        let share = session.client.shareController as? RemoteShareController ?? RemoteShareController(client: session.client)
        share.note(session)
        return share
    }

    /// 跨屏自动同步用的：不用开着画面。
    static func attached(to client: RemoteMacClient) -> RemoteShareController {
        client.shareController as? RemoteShareController ?? RemoteShareController(client: client)
    }

    func isAttached(to client: RemoteMacClient) -> Bool { self.client === client }

    /// 这个标记是从某台 Mac 报来、归主程序取的那一份。
    static func owns(_ marker: String?) -> Bool {
        all.contains { $0.value?.remoteOffer?.token.uuidString == marker }
    }

    private func note(_ session: RemoteDesktopSession) {
        sessions.removeAll { $0.value == nil }
        if !sessions.contains(where: { $0.value === session }) { sessions.append(WeakSession(value: session)) }
    }

    /// 至少有一路画面正被控制着。
    private var isControlling: Bool {
        sessions.contains { $0.value.map { $0.canControl && $0.state != .idle && !$0.state.isTerminal } ?? false }
    }

    static func isSupported(_ client: RemoteMacClient) -> Bool {
        client.macFeatures.contains(RemoteFeature.desktopShare) && RemoteConstants.localFeatures.contains(RemoteFeature.desktopShare)
    }

    private var macName: String { client?.macName ?? "Mac" }

    // MARK: - 那台 Mac 发来的消息

    private func receive(_ message: RemoteShareMessage) {
        switch message {
        case .offer(let offer) where offer.bridge != nil:
            // 没人等着的（已经推回去了、松手了）让那边把令牌作废。
            if let onBridgedDrag, offer.origin == .drag { onBridgedDrag(offer) } else { send(.abandon(token: offer.token)) }
        case .offer where !isControlling:
            // 没在控制它：它拷贝什么都不该动本机的剪贴板。
            break
        case .offer(let offer) where offer.origin == .drag:
            dragOffer = offer
            onDragOffer?(offer)
            onProxyDragOffer?(offer)
        case .offer(let offer):
            dropUnusedPrefetch()
            remoteOffer = offer
            // 本机接下来看到的这个版本号是我们自己放的（里面有标记），不用再报回去。
            board.promise(offer, provide: { [weak self] in await self?.provide(offer) },
                          finished: { [weak self] inTime in
                              if !inTime { self?.status.note(String(localized: "内容已取回，请再粘贴一次")) }
                          })
            // 单独一张截图一般几 MB，直接带过来：粘贴时不用等。超过上限的、公网上的，还是等真要粘贴。
            if offer.isImage, client?.path?.isInternet == false { _ = fetch(offer, prefetch: true) }
            if let skipped = offer.skipped, skipped > 0 {
                status.note(String(localized: "「\(macName)」上拷贝的内容里有 \(skipped) 个项目读不了，不会一起粘贴"))
            }
            watchOwnPaste()
        case .withdraw(let token):
            if remoteOffer?.token == token {
                dropUnusedPrefetch()
                remoteOffer = nil
                board.withdraw(token)
                stopWatchingOwnPaste()
            }
        case .prepared(let requestID, let token, let error):
            if let waiter = prepareWaiters.removeValue(forKey: requestID) {
                if let token {
                    waiter.resume(returning: token)
                } else {
                    waiter.resume(throwing: RemoteFileError(.failed, error ?? String(localized: "那台 Mac 没有接受")))
                }
            } else if let fetch = fetches[requestID], let cancel = fetch.cancel {
                fetch.refused = RemoteFileError(.disabled, error ?? String(localized: "那台 Mac 没有接受"))
                cancel()
            } else if let stop = uploads[requestID] {
                stop(RemoteFileError(.disabled, error ?? String(localized: "那台 Mac 没有接受")))
            } else if let error {
                status.note(error)
            }
        case .need(let requestID, let token):
            answer(requestID, token: token)
        case .prepare, .commit, .abandon, .unavailable, .takeDrag, .contents:
            break
        }
    }

    private func linkClosed() {
        dropUnusedPrefetch()
        fetches.values.forEach { $0.cancel?() }
        fetches = [:]
        dragOffer = nil
        localOffer = nil
        let waiting = prepareWaiters
        prepareWaiters = [:]
        waiting.values.forEach { $0.resume(throwing: RemoteFileError(.unreachable, String(localized: "没有连上 Mac"))) }
        if let offer = remoteOffer {
            remoteOffer = nil
            board.withdraw(offer.token)
        }
        stopWatchingOwnPaste()
    }

    /// 先取回来备着、还没人用过的那一张：不作数了就停掉、删掉。所以一条连接上预取占的地方最多就一张的上限，
    /// 对端一张接一张地发也攒不满磁盘。有人粘贴过的留着。
    private func dropUnusedPrefetch() {
        guard let token = remoteOffer?.token, fetches[token]?.isPrefetch == true else { return }
        dropFetch(token)
    }

    private func dropFetch(_ token: UUID) {
        guard let old = fetches[token] else { return }
        fetches[token] = nil
        old.cancel?()
        Task {
            // 每次取回单独一个目录。
            guard let file = try? await old.task?.value.first else { return }
            await Task.detached { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }.value
        }
    }

    private func send(_ message: RemoteShareMessage, channel: UInt32 = 0) {
        client?.link?.send(RemoteMessage(.desktopShare, channel: channel, payload: message.encoded()))
    }

    // MARK: - 那台 Mac → 本机

    /// 有 App 在粘贴：取回来给它。取不回来在提示条上说为什么。
    private func provide(_ offer: RemoteShareOffer) async -> [URL]? {
        do {
            return try await fetch(offer).value
        } catch is CancellationError {
            return nil
        } catch {
            status.note(String(localized: "无法从「\(macName)」取回内容：\(RemoteShareFailure.message(error))"))
            return nil
        }
    }

    // MARK: - 粘贴到 uTerm 自己的窗口

    /// 在 uTerm 自己的终端、控制台里按 ⌘V：它们在主线程上直接读剪贴板，会卡住主线程等内容，而取内容又要用主线程，
    /// 只能等到超时。所以先截住这一下，取好、改放成现成的文件，再把按键放回去。远程画面自己会处理（不必取回来）。
    private func watchOwnPaste() {
        guard pasteMonitor == nil, pasteboard.name == .general else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard Self.isOwnPaste(event), let self, self.needsLanding else { return event }
            Task { if await self.landForOwnPaste() { NSApp.postEvent(event, atStart: false) } }
            return nil
        }
    }

    /// 在 uTerm 自己的窗口里按了 ⌘V（远程画面自己会处理，不算）。
    static func isOwnPaste(_ event: NSEvent) -> Bool {
        event.keyCode == 9 && !event.modifierFlags.isDisjoint(with: [.command, .control])
            && event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock).isSubset(of: [.command, .control])
            && !(event.window?.firstResponder is RemoteDesktopCanvasNSView)
    }

    private func stopWatchingOwnPaste() {
        if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
        pasteMonitor = nil
    }

    /// 剪贴板里是那台 Mac 的、还没取回来的那一份。
    var needsLanding: Bool {
        guard let offer = remoteOffer, landed != offer.token else { return false }
        return pasteboard.string(forType: SharePasteboard.marker) == offer.token.uuidString
    }

    /// 取回来、改放成现成的。回 false：没取到，或这期间剪贴板已经换了。
    func landForOwnPaste() async -> Bool {
        guard let offer = remoteOffer, let urls = await provide(offer), needsLanding else { return false }
        landed = offer.token
        board.put(offer.items, files: urls, token: offer.token)
        return true
    }

    /// 把一份内容取到本机的暂存目录。同一份只取一次，再要就用取好的。
    /// - Parameter prefetch: 没人在等，先取回来备着：不出进度条，超过上限就算了，等真有人粘贴再取。
    @discardableResult
    func fetch(_ offer: RemoteShareOffer, prefetch: Bool = false) -> Task<[URL], Error> {
        if let running = fetches[offer.token], let task = running.task {
            if !prefetch, running.isPrefetch {
                running.isPrefetch = false
                if running.cancel != nil { showProgress(running, offer) }
            }
            return task
        }
        let fetch = Fetch(isPrefetch: prefetch)
        let task = Task<[URL], Error> { [weak self] in
            guard let self else { throw CancellationError() }
            defer {
                fetch.cancel = nil
                fetch.row.map(self.status.end)
            }
            do {
                do {
                    return try await self.download(offer, fetch, limit: fetch.isPrefetch ? self.prefetchLimit : nil)
                } catch RemoteShareFileError.tooLargeToPrefetch where !fetch.isPrefetch {
                    // 先取着的时候有人来粘贴了：不再受上限管。
                    return try await self.download(offer, fetch, limit: nil)
                } catch RemoteShareFileError.overQuota where !fetch.isPrefetch {
                    return try await self.download(offer, fetch, limit: nil)
                }
            } catch {
                // 失败了下次再粘贴要能重来。
                if self.fetches[offer.token] === fetch { self.fetches[offer.token] = nil }
                throw fetch.refused ?? error
            }
        }
        fetch.task = task
        // 只留最近几份：旧的剪贴板不会再有人来取，文件由暂存目录自己按时清。
        if fetches.count >= 4 { fetches = fetches.filter { [remoteOffer?.token, dragOffer?.token, dragOfferTaken?.token].contains($0.key) } }
        fetches[offer.token] = fetch
        return task
    }

    private func showProgress(_ fetch: Fetch, _ offer: RemoteShareOffer) {
        guard fetch.row == nil else { return }
        fetch.row = status.begin(String(localized: "正在从「\(macName)」取回 \(offer.items.count) 个项目"),
                                 progress: fetch.progress) { [weak fetch] in fetch?.cancel?() }
    }

    private func download(_ offer: RemoteShareOffer, _ fetch: Fetch, limit: Int64?) async throws -> [URL] {
        guard let client else { throw CancellationError() }
        let wire = try RemoteShareWire(client: client)
        let folder = self.folder, progress = fetch.progress
        let work = Task.detached(priority: .userInitiated) {
            RemoteShareSink.purge(folder)
            return try await RemoteShareTransfer.download(token: offer.token, items: offer.items, wire: wire, into: folder,
                                                          limit: limit, progress: progress)
        }
        fetch.cancel = { work.cancel() }
        if !fetch.isPrefetch { showProgress(fetch, offer) }
        let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        // 取好的留在本机反复用，令牌用过就还。
        send(.abandon(token: offer.token))
        if result.skippedLinks > 0 {
            status.note(String(localized: "\(result.skippedLinks) 个指向文件夹外的符号链接没有拷贝"))
        }
        return result.urls
    }

    // MARK: - 本机 → 那台 Mac

    /// 按了 ⌘V：本机剪贴板里是文件、文件夹或大图时送过去再粘贴。回 false = 不归这里管，照旧走文字 / 小图片或直接按键。
    func paste(into session: RemoteDesktopSession) async throws -> Bool {
        let types = pasteboard.types ?? []
        if types.contains(SharePasteboard.marker) {
            guard let token = pasteboard.string(forType: SharePasteboard.marker).flatMap(UUID.init(uuidString:)),
                  let owner = Self.all.compactMap(\.value).first(where: { $0.remoteOffer?.token == token }), owner !== self,
                  let offer = owner.remoteOffer else { return false }
            // 从另一台 Mac 拷来、还没落地的：先取回来，再送过去。
            let urls = try await owner.fetch(offer).value
            try await push(urls: urls, items: offer.isImage ? offer.items : nil, action: .paste, session: session)
            return true
        }
        guard let content = await readPasteboard() else { return false }
        switch content {
        case .files(let urls):
            try await push(urls: urls, items: nil, action: .paste, session: session)
            return true
        case .image(let type, let read):
            // 公网上照旧压小了再送；装得进一条消息的 PNG / JPEG 本来就是原样送的。
            guard client?.path?.isInternet == false else { return false }
            let name = RemoteShareClipboard.imageFileName(type: type)
            let folder = self.folder
            let source = try await Task.detached { () -> RemoteShareSource? in
                guard let data = read() else { return nil }
                let fits = data.count <= RemoteDesktopPaste.maxContentBytes
                    && (data.starts(with: [0x89, 0x50, 0x4E, 0x47]) || data.starts(with: [0xFF, 0xD8, 0xFF]))
                return fits ? nil : try RemoteShareSource.image(named: name, data: data, in: folder)
            }.value
            guard let source else { return false }
            let items = [RemoteShareItem(name: name, kind: .image, size: source.roots[0].size, type: type)]
            try await push(source, items: items, action: .paste, session: session)
            return true
        }
    }

    /// 不在主线程上读：选中几千个文件时，系统逐个开读权限要大半秒。
    private func readPasteboard() async -> RemoteShareContent? {
        let name = pasteboard.name
        return await Task.detached(priority: .userInitiated) { RemoteShareClipboard.content(of: NSPasteboard(name: name)) }.value
    }

    /// 从访达拖到画面上松手。`point` 是画面里的归一化坐标。
    /// `failed`：一起拖来、但来源 App 没给成的个数。
    func drop(_ urls: [URL], failed: Int = 0, at point: CGPoint, session: RemoteDesktopSession) {
        if failed > 0 {
            status.note(urls.isEmpty ? String(localized: "拖来的 \(failed) 个项目都没有取到，请稍后再试")
                : String(localized: "拖来的内容里有 \(failed) 个项目没有取到，其余的照常送过去"))
        }
        guard !urls.isEmpty else { return }
        let action = RemoteShareCommit.Action.drop(x: Float(min(1, max(0, point.x))), y: Float(min(1, max(0, point.y))))
        Task { [weak self] in
            do {
                try await self?.push(urls: urls, items: nil, action: action, session: session)
            } catch {
                self?.report(error)
            }
        }
    }

    func report(_ error: Error) {
        guard !(error is CancellationError) else { return }
        status.note(String(localized: "无法送到「\(macName)」：\(RemoteShareFailure.message(error))"))
    }

    private func push(urls: [URL], items: [RemoteShareItem]?, action: RemoteShareCommit.Action,
                      session: RemoteDesktopSession) async throws {
        let source = try await Task.detached { try RemoteShareSource.complete(urls: urls) }.value
        noteSkipped(source.unreadable.count)
        try await push(source, items: items ?? source.items, action: action, session: session)
    }

    private func noteSkipped(_ count: Int) {
        if count > 0 { status.note(String(localized: "选中的内容里有 \(count) 个项目读不了，没有送过去")) }
    }

    /// 推过去、说明怎么用。取消或失败时让那台 Mac 删掉已经写的。
    /// - Parameter session: 贴进哪一路画面；nil = 不用画面（那边的 App 自己在等）。
    /// - Parameter isQuiet: 没人在等，不出进度条。
    private func push(_ source: RemoteShareSource, items: [RemoteShareItem], action: RemoteShareCommit.Action,
                      session: RemoteDesktopSession?, isQuiet: Bool = false) async throws {
        guard let client else { throw RemoteFileError(.unreachable, String(localized: "没有连上 Mac")) }
        guard items.count <= RemoteShareOffer.maxItems else { throw RemoteShareFileError.tooManySelected }
        let wire = try RemoteShareWire(client: client)
        let aim = session.map(Aim.init)
        let progress = RemoteShareProgress()
        let opened = TokenBox()
        let work = Task.detached(priority: .userInitiated) { [weak self] in
            try await RemoteShareTransfer.upload(source, wire: wire, progress: progress) { [weak self] total in
                guard let self else { throw CancellationError() }
                let token = try await self.prepare(items, totalBytes: total)
                opened.set(token)
                await self.uploading(token, opened)
                return token
            }
        }
        // 传完之后还可能要等画面重开，那时取消也要算数。
        opened.cancel = {
            opened.isCancelled = true
            work.cancel()
        }
        let row = isQuiet ? nil : status.begin(String(localized: "正在送 \(items.count) 个项目到「\(macName)」"), progress: progress) { opened.cancel?() }
        defer {
            row.map(status.end)
            opened.value.map { uploads[$0] = nil }
        }
        do {
            let token = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            var channel: UInt32 = 0
            if let session, let aim { channel = await self.channel(of: session, aim: aim, action: action, box: opened) }
            guard !opened.isCancelled, !Task.isCancelled else { throw CancellationError() }
            send(.commit(RemoteShareCommit(token: token, action: action)), channel: channel)
        } catch {
            if let token = opened.value { send(.abandon(token: token)) }
            throw opened.refused ?? error
        }
    }

    private func uploading(_ token: UUID, _ box: TokenBox) {
        uploads[token] = { reason in
            box.refused = reason
            box.cancel?()
        }
    }

    /// 传完时该贴到哪一路。传的途中流可能重开过（换尺寸、断线重连），通道号要用现在的；正在重开就等一等。
    /// 已经换成别的窗口（放下时还包括别的显示器）了就不能往那儿贴：回 0，那台 Mac 把东西留在剪贴板里并说一声。
    private func channel(of session: RemoteDesktopSession, aim: Aim, action: RemoteShareCommit.Action, box: TokenBox) async -> UInt32 {
        for _ in 0..<30 where session.attachment == nil && session.state != .idle && !session.state.isTerminal {
            guard !box.isCancelled, !Task.isCancelled else { return 0 }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let now = Aim(session)
        guard now.windowID == aim.windowID else { return 0 }
        if case .drop = action, now != aim { return 0 }
        return session.attachment?.channel ?? 0
    }

    /// 看着哪扇窗口、哪块屏。主显示器和虚拟扩展屏的 `displayID` 都是 nil，得另外分。
    private struct Aim: Equatable {
        var windowID: UInt32?
        var displayID: UInt32?
        var isVirtual: Bool
        @MainActor init(_ session: RemoteDesktopSession) {
            (windowID, displayID, isVirtual) = (session.windowID, session.displayID, session.usesVirtualDisplay)
        }
    }

    private nonisolated final class TokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: UUID?
        var value: UUID? { lock.withLock { token } }
        func set(_ value: UUID) { lock.withLock { token = value } }
        /// 下面几个只在主线程上碰。
        var isCancelled = false
        var cancel: (() -> Void)?
        var refused: RemoteFileError?
    }

    private func prepare(_ items: [RemoteShareItem], totalBytes: Int64) async throws -> UUID {
        let requestID = UUID()
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            self?.prepareWaiters.removeValue(forKey: requestID)?
                .resume(throwing: RemoteFileError(.timeout, String(localized: "那台 Mac 没有回应")))
        }
        defer { timeout.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            prepareWaiters[requestID] = continuation
            send(.prepare(RemoteSharePrepare(requestID: requestID, items: items, totalBytes: totalBytes)))
        }
    }

    /// 远程窗口成了当前窗口：本机剪贴板里有新拷贝的文件或图片就报过去，在那边用右键菜单也粘得出来。
    /// 只看一眼版本号；没变就什么都不做。
    func windowActivated() {
        let change = pasteboard.changeCount
        // 空的：刚清空、还没写进去，下次再看。
        guard !isClipboardSynced, change != seenLocalChange, pasteboard.types?.isEmpty == false else { return }
        seenLocalChange = change
        // 新的报不报得出去都一样：旧的那份已经不是剪贴板里的东西了，先收回，免得那边粘出上一次的文件。
        withdrawLocalOffer()
        Task { [weak self] in
            guard let content = await self?.readPasteboard() else { return }
            do {
                let local: LocalOffer
                switch content {
                case .files(let urls):
                    guard urls.count <= RemoteShareOffer.maxItems else { throw RemoteShareFileError.tooManySelected }
                    let source = try await Task.detached { try RemoteShareSource.complete(urls: urls) }.value
                    let kept = source.readable
                    // 那边按报过去的顺序认第几个：少了一个就对不上了，所以一个都不能少。
                    local = LocalOffer(token: UUID(), items: source.items, skipped: source.unreadable.count) {
                        try RemoteShareSource.complete(urls: kept, exact: true)
                    }
                case .image(let type, let read):
                    guard let folder = self?.folder else { return }
                    let name = RemoteShareClipboard.imageFileName(type: type)
                    local = LocalOffer(token: UUID(), items: [RemoteShareItem(name: name, kind: .image, type: type)], skipped: 0) {
                        try RemoteShareSource.image(named: name, data: read(), in: folder)
                    }
                }
                guard let self, self.seenLocalChange == change else { return }
                self.localOffer = local
                self.send(.offer(RemoteShareOffer(token: local.token, origin: .clipboard, items: local.items)))
            } catch {
                guard let self, self.seenLocalChange == change else { return }
                self.report(error)
            }
        }
    }

    /// 跨屏自动同步：本机刚拷贝了这份，推过去。nil = 这次拷贝的东西送不了，那边旧的那份也不作数了。
    func sync(_ copy: RemoteClipboardCopy?, change: Int, copiedAt: Int64) {
        seenLocalChange = change
        switch copy {
        case .contents(let contents):
            localOffer = nil
            send(.contents(contents, token: UUID(), copied: RemoteCopyTime(at: copiedAt)))
        case .offer(let items, let skipped, let make):
            let isQuiet = items[0].kind.isData && items[0].size <= RemoteHostShareState.prefetchLimit
            let local = LocalOffer(token: UUID(), items: items, skipped: skipped, isQuiet: isQuiet, make: make)
            localOffer = local
            send(.offer(RemoteShareOffer(token: local.token, origin: .clipboard, items: items, copied: RemoteCopyTime(at: copiedAt))))
        case nil:
            withdrawLocalOffer()
        }
    }

    private func withdrawLocalOffer() {
        guard let old = localOffer else { return }
        localOffer = nil
        send(.withdraw(token: old.token))
    }

    /// 那台 Mac 上有 App 在粘贴本机这份。
    private func answer(_ requestID: UUID, token: UUID) {
        guard let offer = localOffer, offer.token == token else { return send(.unavailable(requestID: requestID)) }
        Task { [weak self] in
            do {
                let source = try await Task.detached { try offer.make() }.value
                self?.noteSkipped(offer.skipped)
                try await self?.push(source, items: offer.items, action: .fulfil(requestID: requestID), session: nil, isQuiet: offer.isQuiet)
            } catch {
                self?.send(.unavailable(requestID: requestID))
                if !offer.isQuiet { self?.report(error) }
            }
        }
    }

    // MARK: - 推过屏幕边缘来的

    func note(_ text: String) { status.note(text) }

    /// 趁还在拖先取回来，最多等 `limit`。取不完（或太大不该先取）回 nil，取着的不停：放下时接着用。
    func fetchedEarly(_ offer: RemoteShareOffer, within limit: Duration) async -> [URL]? {
        guard client?.path?.isInternet == false, offer.knownBytes <= prefetchLimit else { return nil }
        let task = fetch(offer, prefetch: true)
        return await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<[URL]?, Never>? = continuation
            func answer(_ urls: [URL]?) {
                waiting?.resume(returning: urls)
                waiting = nil
            }
            Task { answer(try? await task.value) }
            Task {
                try? await Task.sleep(for: limit)
                answer(nil)
            }
        }
    }

    /// 放下时才取的那种条目。
    func promisedItems(_ offer: RemoteShareOffer) -> [RemoteSharePromiseProvider] {
        let names = RemoteShareName.unique(offer.items.map(\.name))
        return offer.items.enumerated().map { index, item in
            RemoteSharePromiseProvider(name: names[index], isFolder: item.kind == .directory) { [weak self] in
                try await Self.fetched(self, offer, index)
            }
        }
    }

    /// 放下了的留着：接收的 App 这会儿才来取。没放下的停掉、删掉，那边的令牌也还了。
    func bridgedDragEnded(_ offer: RemoteShareOffer, dropped: Bool) {
        guard !dropped else { return dragOfferTaken = offer }
        dropFetch(offer.token)
        send(.abandon(token: offer.token))
    }

    // MARK: - 拖出

    /// 左键抬起（或按下新的一次）：上一次拖放的清单不作数了。
    func dragEnded() {
        dragOffer = nil
        onDragOffer = nil
    }

    /// 把那台 Mac 上正拖着的东西接到本机来：回给本机拖放用的条目，并让那台 Mac 结束它自己的拖放。
    func takeDrag(_ offer: RemoteShareOffer, channel: UInt32) -> [RemoteSharePromiseProvider] {
        onDragOffer = nil
        send(.takeDrag(token: offer.token), channel: channel)
        return promisedItems(offer)
    }

    private static func fetched(_ controller: RemoteShareController?, _ offer: RemoteShareOffer, _ index: Int) async throws -> URL {
        guard let task = controller?.fetch(offer) else { throw CancellationError() }
        let urls = try await task.value
        guard urls.indices.contains(index) else { throw CocoaError(.fileNoSuchFile) }
        return urls[index]
    }

    /// 独立远程窗口（代理进程）的拖出：文件由这边取好，代理进程拿位置去拷。
    func fetchedPath(token: UUID, index: Int) async throws -> String {
        guard let offer = dragOfferTaken, offer.token == token else { throw CocoaError(.fileNoSuchFile) }
        return try await Self.fetched(self, offer, index).path
    }

    /// 代理进程开始了一次拖出。
    func proxyTookDrag(token: UUID, channel: UInt32) {
        guard let offer = dragOffer, offer.token == token else { return }
        dragOfferTaken = offer
        send(.takeDrag(token: token), channel: channel)
    }
}
