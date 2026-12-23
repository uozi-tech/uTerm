import AppKit
import ApplicationServices
import Foundation
import os

/// 互传文件、文件夹、截图：被控端这一侧（协议见 `RemoteShareProtocol`，令牌与读写见 `RemoteShareHost`）。
///
/// 这里只在主线程上办低频的事：报「刚拷贝了什么」、开暂存目录、收尾之后放进剪贴板并按 ⌘V。内容不经过这里。
@MainActor
final class RemoteHostShareState {
    /// 对端认得互传，本机也能做。
    var isEnabled = false
    /// 对端认得剪贴板自动同步。
    var syncsClipboard = false
    /// 已经处理过的剪贴板版本号：开着几扇窗口时每一路画面都各自盯着剪贴板，同一次拷贝只报一次。
    var lastChange: Int?
    var lastDrag: Int?
    /// 报给对端、还作数的那一份（剪贴板）。
    var offered: UUID?
    /// 本机有 App 在等主控端的内容：主控端推完（或给不了）时唤醒。
    var needs: [UUID: CheckedContinuation<[URL]?, Never>] = [:]
    /// 正替主控端守着的那一份。
    var promised: UUID?
    var promisedIsData = false
    /// 最近一次还有画面被控制着的时刻。主控端换尺寸、换窗口是「停流再开」，中间那一下不能把令牌作废。
    /// nil = 这条连接还没有控制过任何画面（只连着、只在看的都不能互传）。
    var controlledAt: ContinuousClock.Instant?
    static let streamGap: Duration = .seconds(3)
    /// 先取回来备着的那一份（图片、大段文字）：粘贴时不用等。
    var prefetched: (token: UUID, task: Task<[URL]?, Never>)?
    static let prefetchLimit: Int64 = 64 * 1024 * 1024
    /// 自动同步来的文件被这台的开关挡下，已经跟那边说过一次了。
    var toldRefusal = false
}

extension RemoteHostConnection {
    /// 认证通过后调一次。`peerSupports`：对端握手时声明了互传。
    func enableShare(peerSupports: Bool, syncsClipboard: Bool) {
        guard peerSupports, server.localFeatures.contains(RemoteFeature.desktopShare),
              server.desktopEnvironment.shareBoard != nil else { return }
        share.isEnabled = true
        share.syncsClipboard = syncsClipboard && server.localFeatures.contains(RemoteFeature.clipboardSync)
        shareHost.enable { [weak self] in self?.shareGateChanged() }
    }

    /// 门禁可能变了（设置里的开关、对端还在不在控制）：重新看一次，立刻生效。不再放行的当场作废，并告诉主控端别再传了。
    @discardableResult
    func shareGateChanged() -> RemoteShareHost.Refusal {
        guard share.isEnabled else { return RemoteShareHost.notControlled }
        let refusal = shareRefusal()
        for token in shareHost.apply(refusal) {
            send(.prepared(requestID: token, token: nil, error: (refusal.all ?? refusal.files)?.message))
            if share.offered == token {
                share.offered = nil
                send(.withdraw(token: token))
            }
        }
        if refusal.covers(isData: share.promisedIsData) != nil { dropPromise() }
        return refusal
    }

    /// 不再替主控端守着它的剪贴板，等着的人放回去。
    private func dropPromise() {
        if let promised = share.promised {
            share.promised = nil
            server.desktopEnvironment.shareBoard?.withdraw(promised)
        }
        let waiting = share.needs
        share.needs = [:]
        waiting.values.forEach { $0.resume(returning: nil) }
    }

    /// 和它的跨屏开着，走的是局域网、雷电或自己填的地址：剪贴板自动同步，不用开着画面。
    var isBridged: Bool {
        guard share.syncsClipboard, !isClosed, isAuthorized, origin.path == .localNetwork || origin.path == .customAddress,
              let peerID else { return false }
        return server.screenBridge.isActive(with: peerID)
    }

    /// 对方正控制着至少一路画面（换尺寸、换窗口的那一下也算）。
    private var isControlled: Bool {
        if desktops.values.contains(where: \.canControl) { share.controlledAt = .now }
        return share.controlledAt.map { ContinuousClock.now - $0 < RemoteHostShareState.streamGap } ?? false
    }

    /// 此刻放不放行：远程桌面开着、对方正控制着画面，或和它的跨屏开着；文件还要文件访问的开关开着。
    /// 只凭跨屏放行的，能进来的只有它自动同步的剪贴板和本机为此开口要的内容（见 `handleShare`）。
    func shareRefusal() -> RemoteShareHost.Refusal {
        let isControlled = isControlled
        guard !isClosed, isAuthorized, share.isEnabled, server.desktopEnvironment.isEnabled(),
              isControlled || isBridged else {
            return RemoteShareHost.notControlled
        }
        return RemoteShareHost.Refusal(files: server.fileAccess.refusal(.read) ?? server.fileAccess.refusal(.write))
    }

    // MARK: - 本机拷贝了东西

    /// 给桌面流的：本机的拷贝是不是已经由 App 推给这台了。
    var clipboardPushProbe: @Sendable () -> Bool {
        guard let peerID, let inbox = server.clipboardInbox else { return { false } }
        return { inbox.pushedPeers.withLock { $0.contains(peerID) } }
    }

    /// 给桌面流的剪贴板回调（剪贴板队列上调）。对端不认得互传时没有。
    var shareClipboardHandler: (@Sendable (RemoteShareContent?, Int, RemoteShareOffer.Origin) -> Void)? {
        guard share.isEnabled else { return nil }
        return { [weak self, shareHost] content, change, origin in
            // 看一眼几样东西的名字和大小在剪贴板队列上做；图片的内容不读。
            let offer: (RemoteShareOffer, @Sendable () throws -> RemoteShareSource)?
            switch content {
            case .files(let urls):
                offer = RemoteShareSource(urls: urls).flatMap { source in
                    RemoteShareOffer.files(source, origin: origin).map { ($0, { source }) }
                }
            case .image(let type, let read):
                let name = RemoteShareClipboard.imageFileName(type: type)
                offer = (RemoteShareOffer(token: UUID(), origin: .clipboard,
                                          items: [RemoteShareItem(name: name, kind: .image, type: type)]),
                         { try RemoteShareSource.image(named: name, data: read(), in: RemoteShareHost.defaultFolder) })
            case nil:
                offer = nil
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if origin == .drag {
                        self?.localDragStarted(offer?.0, make: offer?.1, change: change, host: shareHost)
                    } else {
                        self?.localClipboardChanged(offer?.0, make: offer?.1, change: change, host: shareHost)
                    }
                }
            }
        }
    }

    private func localClipboardChanged(_ offer: RemoteShareOffer?, make: (@Sendable () throws -> RemoteShareSource)?,
                                       change: Int, host: RemoteShareHost) {
        guard share.lastChange != change else { return }
        share.lastChange = change
        let refusal = shareGateChanged().covers(isData: offer?.isData ?? true)
        guard let offer, let make, refusal == nil else {
            if offer != nil, let refusal {
                AppLogger.info("互传剪贴板：没有报给 \(self.peerName)：\(refusal.message)", category: RemoteLog.category)
            }
            host.retire(origin: .clipboard)
            if let old = share.offered {
                share.offered = nil
                send(.withdraw(token: old))
            }
            return
        }
        host.offer(origin: .clipboard, token: offer.token, isData: offer.isData, make: make)
        share.offered = offer.token
        send(.offer(offer))
    }

    /// 本机有文件正被拖着。是不是主控端那边的手在拖，主控端自己知道（它的左键按没按着），这里只管报。
    private func localDragStarted(_ offer: RemoteShareOffer?, make: (@Sendable () throws -> RemoteShareSource)?,
                                  change: Int, host: RemoteShareHost) {
        guard share.lastDrag != change else { return }
        share.lastDrag = change
        guard let offer, let make, shareGateChanged().covers(isData: false) == nil else { return }
        host.offer(origin: .drag, token: offer.token, isData: false, make: make)
        send(.offer(offer))
    }

    // MARK: - 拖着本机的文件推过屏幕边缘

    var takesDraggedFiles: Bool { share.isEnabled && peerTakesDraggedFiles && isBridged }

    /// 不让带过去的原因。文件要这台开着文件访问，和别的互传一样。
    func draggedFilesRefusal(isData: Bool) -> RemoteFileError? { shareGateChanged().covers(isData: isData) }

    /// 报给对端，它放下时按令牌来取。回有几样没带上。
    func offerDraggedFiles(_ content: RemoteBridgedDrag, session: UInt32) async throws -> Int {
        let source: RemoteShareSource, items: [RemoteShareItem], skipped: Int
        switch content {
        case .files(let urls, let failed):
            source = try await Task.detached(priority: .userInitiated) { try RemoteShareSource.complete(urls: urls) }.value
            items = source.items
            skipped = failed + source.unreadable.count
        case .image(let type, let data):
            let name = RemoteShareClipboard.imageFileName(type: type)
            source = try await Task.detached(priority: .userInitiated) {
                try RemoteShareSource.image(named: name, data: data, in: RemoteShareHost.defaultFolder)
            }.value
            items = [RemoteShareItem(name: name, kind: .image, size: Int64(data.count), type: type)]
            skipped = 0
        }
        guard items.count <= RemoteShareOffer.maxItems else { throw RemoteShareFileError.tooManySelected }
        guard !isClosed, takesDraggedFiles else { throw RemoteFileError(.unreachable, String(localized: "「\(peerName)」的连接断开了")) }
        let offer = RemoteShareOffer(token: UUID(), origin: .drag, items: items, bridge: session)
        if let refusal = draggedFilesRefusal(isData: offer.isData) { throw refusal }
        shareHost.offer(origin: .drag, token: offer.token, isData: offer.isData, isBridged: true) { source }
        send(.offer(offer))
        return skipped
    }

    /// 主控端把这次拖放接到它那边去了：按 Esc 取消本机这一次，再松开左键。
    private func takeLocalDrag(channel: UInt32) {
        guard let slot = desktops[channel], slot.canControl else { return }
        slot.streamer.cancelDrag()
    }

    /// 带令牌的 RDMA 直传：文件由这边按令牌打开，不看请求里的路径。
    func handleShareBulk(_ request: RemoteRDMABulkRequest) {
        let link = self.link
        let refuse: @Sendable (String) -> Void = { reason in
            link.send(RemoteMessage(.rdmaBulkReply, payload: RemoteJSON.encode(
                RemoteRDMABulkReply(requestID: request.requestID, ok: false, error: reason))))
        }
        guard share.isEnabled, let rdmaSender else { return refuse("RDMA inactive") }
        // 数值先过一遍再按它开文件、记账：对端报的长度没有上限。
        if let problem = RemoteRDMAPeerCheck.problem(in: request) { return refuse(problem) }
        // 撤销只认 RDMA 会话里的传输令牌，不碰文件：暂存目录这时可能已经删了，照样要能停下来。
        if request.direction == .uploadCancel { return rdmaSender.handleBulkRequest(request, link: link) }
        let host = shareHost
        Task.detached(priority: .userInitiated) {
            do {
                guard let file = try host.openForBulk(request) else { return refuse("invalid share path") }
                rdmaSender.handleBulkRequest(request, link: link, file: file)
            } catch {
                refuse(RemoteShareFailure.message(error))
            }
        }
    }

    func send(_ message: RemoteShareMessage, channel: UInt32 = 0) {
        link.send(RemoteMessage(.desktopShare, channel: channel, payload: message.encoded()))
    }

    // MARK: - 收到主控端的消息

    func handleShare(_ message: RemoteMessage) {
        guard share.isEnabled, let request = try? RemoteShareMessage(decoding: message.payload) else { return }
        switch request {
        case .offer(let offer) where offer.origin == .clipboard:
            if let refusal = shareGateChanged().covers(isData: offer.isData) {
                AppLogger.info("互传剪贴板：没有接 \(self.peerName) 的：\(refusal.message)", category: RemoteLog.category)
                // 不说的话，那边的人只会看到粘贴出来的还是旧东西。每次拷贝都说又太吵：一条连接一次。
                if offer.copied != nil, isBridged, !share.toldRefusal {
                    share.toldRefusal = true
                    send(.prepared(requestID: offer.token, token: nil, error: refusal.message))
                }
                return
            }
            guard let time = offer.copied, let peerID, isBridged else {
                guard isControlled else { return }
                server.noteRemoteInput()
                return promise(offer)
            }
            server.clipboardInbox?.receive(token: offer.token, time: time, from: peerID, isText: offer.items[0].kind == .contents) { [weak self] in
                guard let self, self.shareGateChanged().covers(isData: offer.isData) == nil else { return }
                self.promise(offer)
                self.prefetch(offer)
            }
        case .contents(let contents, let token, let time):
            guard let peerID, isBridged, let board = server.desktopEnvironment.shareBoard else { return }
            server.clipboardInbox?.receive(token: token, time: time, from: peerID, isText: true) { [weak self] in
                self?.dropPrefetched()
                self?.share.promised = nil
                board.put(contents, token: token)
            }
        case .withdraw(let token):
            if share.promised == token { share.promised = nil }
            server.desktopEnvironment.shareBoard?.withdraw(token)
        case .prepare(let prepare):
            let refusal = shareGateChanged().covers(isData: prepare.items.first?.kind.isData == true)
                ?? (isControlled || !share.needs.isEmpty ? nil : RemoteShareHost.notControlled.all)
            if let refusal {
                return send(.prepared(requestID: prepare.requestID, token: nil, error: refusal.message))
            }
            if isControlled { server.noteRemoteInput() }
            let host = shareHost
            Task { [weak self] in
                let result = await Task.detached { Result { try host.openSink(prepare) } }.value
                switch result {
                case .success(let token): self?.send(.prepared(requestID: prepare.requestID, token: token, error: nil))
                case .failure(let error):
                    self?.send(.prepared(requestID: prepare.requestID, token: nil, error: RemoteShareFailure.message(error)))
                }
            }
        case .commit(let commit):
            finishShare(commit, channel: message.channel)
        case .abandon(let token):
            shareHost.dropSink(token)
            shareHost.dropOffer(token)
        case .unavailable(let requestID):
            share.needs.removeValue(forKey: requestID)?.resume(returning: nil)
        case .takeDrag:
            takeLocalDrag(channel: message.channel)
        case .offer, .prepared, .need:
            break
        }
    }

    private func promise(_ offer: RemoteShareOffer) {
        if share.prefetched?.token != offer.token { dropPrefetched() }
        share.promised = offer.token
        share.promisedIsData = offer.isData
        server.desktopEnvironment.shareBoard?.promise(offer, provide: { [weak self] in await self?.provide(offer.token) }, finished: { _ in })
    }

    /// 图片、大段文字先取回来备着。太大的、大小不明的、不在局域网上的，等真有人粘贴。
    private func prefetch(_ offer: RemoteShareOffer) {
        guard offer.isData, origin.path == .localNetwork, share.prefetched?.token != offer.token,
              (1...RemoteHostShareState.prefetchLimit).contains(offer.items[0].size) else { return }
        share.prefetched = (offer.token, Task { [weak self] in await self?.askPeer(for: offer.token) })
    }

    /// 换了别的：先取回来的那份不会再有人要，删掉。
    private func dropPrefetched() {
        guard let old = share.prefetched else { return }
        share.prefetched = nil
        Task.detached {
            guard let file = await old.task.value?.first else { return }
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
    }

    private func provide(_ token: UUID) async -> [URL]? {
        if let held = share.prefetched, held.token == token {
            if let urls = await held.task.value { return urls }
            share.prefetched = nil
        }
        return await askPeer(for: token)
    }

    /// 本机有 App 在粘贴主控端那份：请主控端推过来，等它推完。
    private func askPeer(for token: UUID) async -> [URL]? {
        guard !isClosed, share.promised == token else { return nil }
        let requestID = UUID()
        return await withCheckedContinuation { continuation in
            share.needs[requestID] = continuation
            send(.need(requestID: requestID, token: token))
        }
    }

    private func finishShare(_ commit: RemoteShareCommit, channel: UInt32) {
        let host = shareHost
        Task { [weak self] in
            let result = await Task.detached { Result { try host.finishSink(commit.token) } }.value
            guard let self else { return }
            guard case .success(let (items, urls)) = result else {
                if case .failure(let error) = result {
                    // 主控端拿令牌当请求号认：东西传到了，但没能收尾。
                    self.send(.prepared(requestID: commit.token, token: nil, error: RemoteShareFailure.message(error)))
                }
                if case .fulfil(let requestID) = commit.action { self.share.needs.removeValue(forKey: requestID)?.resume(returning: nil) }
                return
            }
            AppLogger.info("互传：收到 \(self.peerName) 的 \(items.count) 样东西", category: RemoteLog.category)
            if case .fulfil(let requestID) = commit.action {
                self.share.needs.removeValue(forKey: requestID)?.resume(returning: urls)
                return
            }
            guard !self.isClosed, let board = self.server.desktopEnvironment.shareBoard else { return }
            let refusal = self.shareGateChanged().covers(isData: items.first?.kind.isData == true)
                ?? (self.isControlled ? nil : RemoteShareHost.notControlled.all)
            guard refusal == nil else {
                return self.send(.prepared(requestID: commit.token, token: nil, error: refusal?.message))
            }
            let slot = self.desktops[channel].flatMap { $0.canControl ? $0 : nil }
            if let slot, case .drop(let x, let y) = commit.action { await self.aim(slot, x: x, y: y) }
            board.put(items, files: urls, token: commit.token)
            guard let slot, self.desktops[channel] === slot else {
                // 传的途中换了画面或关了窗口：不知道该贴到哪儿，东西留在剪贴板里，跟主控端说一声。
                return self.send(.prepared(requestID: commit.token, token: nil,
                                           error: String(localized: "画面已经换了，没有自动粘贴。内容放进了那台 Mac 的剪贴板，可以再按 ⌘V 粘贴")))
            }
            slot.streamer.pressPaste()
        }
    }

    /// 放下之前先把落点那儿的 App 和输入框点成当前的，⌘V 才会贴到指针底下。落点正好是按钮、链接、菜单这类一点就有
    /// 动作的东西时不点，只把那个 App 提到前面。
    private func aim(_ slot: DesktopStreamSlot, x: Float, y: Float) async {
        let probe = server.desktopEnvironment.dropTarget
        let streamer = slot.streamer
        // 独立键鼠的窗口可能被别的窗口盖着：只在它自己的 App 里找落点。
        let pid = slot.ownsPointer ? slot.windowOwnerPID : nil
        let point = streamer.injector?.globalPoint(x: x, y: y)
        let target = await Task.detached { point.map { probe($0, pid) } ?? .content }.value
        switch target {
        case .content:
            streamer.clickForDrop(x: x, y: y)
        case .control(let owner):
            if pid == nil, let owner { NSRunningApplication(processIdentifier: owner)?.activate() }
        }
        // 等那个 App 变成当前的、输入框拿到焦点。
        try? await Task.sleep(for: .milliseconds(150))
    }

    /// 停了一路画面：过一会儿还是一路被控制的都没有，就收尾。
    func shareStreamStopped() {
        guard share.isEnabled, !isClosed, !desktops.values.contains(where: \.canControl) else { return }
        Task { [weak self] in
            try? await Task.sleep(for: RemoteHostShareState.streamGap)
            guard let self, !self.isClosed, !self.desktops.values.contains(where: \.canControl) else { return }
            self.endShare(keepsIncoming: self.isBridged)
        }
    }

    /// 令牌全部作废，等着的人放回去。
    /// - Parameter keepsIncoming: 画面关了、跨屏还开着：给出去的作废，主控端送来的照旧。
    func endShare(keepsIncoming: Bool = false) {
        guard share.isEnabled else { return }
        if keepsIncoming {
            shareHost.revokeOffers()
        } else {
            shareHost.revokeAll()
        }
        if let offered = share.offered {
            share.offered = nil
            if !isClosed { send(.withdraw(token: offered)) }
        }
        if !keepsIncoming { dropPromise() }
    }
}

/// 拖进来的东西落在什么上面。
nonisolated enum RemoteShareDropTarget: Equatable, Sendable {
    case content
    /// 一点就有动作的东西；附它所属的进程。
    case control(pid_t?)

    /// 一点就会触发动作的控件：放下文件时不能替用户点它们。
    static let controlRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton",
        "AXDisclosureTriangle", "AXSlider", "AXIncrementor", "AXDockItem", "AXTabGroup",
    ]

    /// 用辅助功能看落点是什么。看不出来就当作内容区。
    static func probe(_ point: CGPoint, pid: pid_t?) -> RemoteShareDropTarget {
        let root = pid.map(AXUIElementCreateApplication) ?? AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(root, 0.2)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success, let hit else { return .content }
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(hit, kAXRoleAttribute as CFString, &role) == .success,
              let role = role as? String, controlRoles.contains(role) else { return .content }
        var owner: pid_t = 0
        return .control(AXUIElementGetPid(hit, &owner) == .success ? owner : nil)
    }
}

nonisolated extension RemoteDesktopStreamer {
    /// 剪贴板已经放好：按一下 ⌘V。
    func pressPaste() {
        link.queue.async { [self] in
            guard isLive, let injector else { return }
            humanInput?.touch()
            injector.pressPaste()
        }
    }

    /// 取消 Mac 上正进行的拖放（Esc），再松开左键。
    func cancelDrag() {
        link.queue.async { [self] in
            guard isLive, let injector else { return }
            injector.inject(.key(code: RemoteKeyMap.Key.escape, down: true, modifiers: []))
            injector.inject(.key(code: RemoteKeyMap.Key.escape, down: false, modifiers: []))
            injector.releaseButtons()
        }
    }

    /// 在放下的位置点一下。
    func clickForDrop(x: Float, y: Float) {
        link.queue.async { [self] in
            guard isLive, let injector else { return }
            humanInput?.touch()
            injector.inject(.move(x: x, y: y))
            injector.inject(.button(.left, down: true, clickCount: 1, x: x, y: y, modifiers: []))
            injector.inject(.button(.left, down: false, clickCount: 1, x: x, y: y, modifiers: []))
        }
    }
}

nonisolated extension RemoteShareSource {
    /// 剪贴板里的一张图片写成临时文件，当成一样东西来传。
    static func image(named name: String, data: Data?, in folder: URL) throws -> RemoteShareSource {
        guard let data, !data.isEmpty else { throw RemoteShareFileError.unreadable(name, ENOENT) }
        RemoteShareSink.purge(folder)
        let place = folder.appendingPathComponent("image-\(UUID().uuidString)", isDirectory: true)
        let file = place.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            try data.write(to: file)
        } catch {
            throw RemoteShareFileError.unwritable(name, errno)
        }
        guard let source = RemoteShareSource(urls: [file]) else { throw RemoteShareFileError.unreadable(name, ENOENT) }
        return source
    }
}
