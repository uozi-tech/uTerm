import Foundation

extension RemoteMacClient {
    // MARK: - 接入

    /// 接入 Mac 上的一个终端。返回后输出开始经 `sink` 流入（第一帧是快照）。
    ///
    /// `watched`：这个标签此刻有没有人看。有人看的马上发；没人看的排队，同时只放几个在途（见 `RemoteAttachScheduler`）。
    func attach(sessionID: UUID, size: RemoteGridSize, sink: RemoteChannelSink,
                watched: Bool = true) async throws -> RemoteAttachment {
        await connect()
        guard state == .connected, let link else {
            throw connectionFailure
        }
        // 那台 Mac 的终端引擎和本机快照格式不互认：两边都认得回放流就由 Mac 改发回放流（收到时在本机重画，见
        // `RemoteTerminalReplay.restorable`），否则它发来的快照解不开，不接入（Mac 那边也会拒绝）。
        let replayBothWays = peer?.supports(RemoteFeature.terminalReplay) == true
            && RemoteConstants.localFeatures.contains(RemoteFeature.terminalReplay)
        guard RemoteTerminalEngine.snapshotFormat(peer: peer?.terminalEngine, replayBothWays: replayBothWays) != nil else {
            throw RemoteAttachError.rejected(RemoteTerminalEngine.mismatchMessage)
        }
        let token = UUID()
        let begun = ContinuousClock.now
        attachTally.begin(token, at: begun)
        if !attachScheduler.request(token, sessionID: sessionID, watched: watched) {
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    queuedAttachSends[token] = continuation
                }
            } catch {
                _ = attachTally.end(token, sessionID: sessionID, error: error.localizedDescription)
                throw error
            }
            // 放行时连接已经换了（断开会以「已断开」交还排队者，这里只是兜底）。
            guard self.link === link, state == .connected else {
                attachSlotFreed(token)
                _ = attachTally.end(token, sessionID: sessionID, error: RemoteProtocolError.closed.localizedDescription)
                throw RemoteProtocolError.closed
            }
        }
        defer { attachSlotFreed(token) }
        table.expect(sessionID: sessionID, sink: sink)
        let timeout = attachReplyTimeout
        let timer = Task { [weak self, weak link] in
            // 按醒着的时间算：挂起回来不让几十个接入同时到点，把一条可能还活着的连接断掉。
            guard (try? await RemoteAwakeClock.sleep(for: timeout)) != nil else { return }
            self?.attachTimedOut(sessionID: sessionID, token: token, link: link)
        }
        defer { timer.cancel() }
        do {
            let channel = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt32, Error>) in
                attachWaiters.removeValue(forKey: sessionID)?.continuation.resume(throwing: RemoteProtocolError.closed)
                attachWaiters[sessionID] = (token, continuation)
                link.send(RemoteMessage(.attach, payload: RemoteJSON.encode(
                    RemoteAttachRequest(sessionID: sessionID, cols: size.cols, rows: size.rows))))
            }
            attachEnded(token, sessionID: sessionID, watched: watched, since: begun, error: nil)
            return RemoteAttachment(link: link, channel: channel)
        } catch {
            attachEnded(token, sessionID: sessionID, watched: watched, since: begun, error: error)
            throw error
        }
    }

    /// 排着队的那个标签被切到眼前：马上发它的接入，不再等前面的。
    func promoteAttach(sessionID: UUID) {
        for token in attachScheduler.promote(sessionID: sessionID) {
            queuedAttachSends.removeValue(forKey: token)?.resume()
        }
    }

    private func attachSlotFreed(_ token: UUID) {
        for next in attachScheduler.finish(token) {
            queuedAttachSends.removeValue(forKey: next)?.resume()
        }
    }

    /// 接入结束的落盘日志：失败逐个记（连接断开导致的不记，断开那条日志里有）；正看着的慢了单独记；一批结束记一行汇总。
    private func attachEnded(_ token: UUID, sessionID: UUID, watched: Bool, since begun: ContinuousClock.Instant,
                             error: Error?) {
        let took = RemoteConnectTrace.millis(ContinuousClock.now - begun)
        let session = sessionID.uuidString.prefix(8)
        if let error {
            switch error {
            case RemoteProtocolError.closed, RemoteProtocolError.timeout: break
            default:
                AppLogger.notice("远控：\(self.macName) 接入终端 \(session) 失败（\(took) ms）：\(error.localizedDescription)",
                                 category: RemoteLog.category)
            }
        } else if watched, took >= 1000 {
            AppLogger.notice("远控：\(self.macName) 正看着的终端 \(session) 接入用了 \(took) ms", category: RemoteLog.category)
        }
        if let summary = attachTally.end(token, sessionID: sessionID, error: error?.localizedDescription) {
            AppLogger.notice("远控：\(self.macName) \(summary.logLine)", category: RemoteLog.category)
        }
    }

    /// Mac 一直没回接入结果：断开这条连接重连，而不是在同一条连接上再要一次（迟到的回执会和下一次接入对错号）。
    /// 断开时所有等待都以「连接已断开」结束，各个标签照常退避重连。
    private func attachTimedOut(sessionID: UUID, token: UUID, link: RemoteLink?) {
        guard let link, self.link === link, attachWaiters[sessionID]?.token == token else { return }
        AppLogger.notice("远控：\(self.macName) \(RemoteConnectTrace.millis(self.attachReplyTimeout) / 1000) 秒没回接入结果，"
                         + "断开重连", category: RemoteLog.category)
        link.close(RemoteProtocolError.timeout)
    }

    func detach(_ attachment: RemoteAttachment) {
        attachment.link.send(RemoteMessage(.detach, channel: attachment.channel))
        _ = table.remove(attachment.channel)
    }

    /// 这台 Mac 能不能开本机终端（老 Mac 收到 `openLocalShell` 会断开整条连接）。
    var supportsLocalShell: Bool { macFeatures.contains(RemoteFeature.localShell) }

    /// 这台 Mac 认不认担保（老 Mac 收到 `vouchDevice` 会断开整条连接）。连上之后才知道。
    var supportsDeviceVouch: Bool { macFeatures.contains(RemoteFeature.deviceVouch) }

    /// 这台 Mac 认不认撤销同组设备。
    var supportsSiblingRevoke: Bool { macFeatures.contains(RemoteFeature.siblingRevoke) }

    /// 请 Mac 撤销同一组里丢了的那台设备。Mac 版本太旧抛 `RemoteAttachError.rejected`；Mac 不肯撤看结果。
    func revokeSibling(_ deviceID: UUID, publicKey: Data) async throws -> RemoteSiblingRevokeResult {
        await connect()
        guard state == .connected, let link else {
            throw connectionFailure
        }
        guard supportsSiblingRevoke else {
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持代为撤销。请先更新，或在那台 Mac 上撤销。"))
        }
        let request = RemoteSiblingRevokeRequest(requestID: UUID(), deviceID: deviceID, publicKey: publicKey)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RemoteSiblingRevokeResult, Error>) in
            revokeWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.revokeSibling, payload: RemoteJSON.encode(request)))
        }
    }

    /// 请 Mac 记下同一个人的另一台设备（和本机同在一个设备组里）。Mac 版本太旧抛 `RemoteAttachError.rejected`；
    /// 连不上照常抛连接失败。Mac 不肯记不算错误，看结果里的 `outcome`。
    func vouch(for device: RemoteGroupDevice) async throws -> RemoteVouchResult {
        await connect()
        guard state == .connected, let link else {
            throw connectionFailure
        }
        guard supportsDeviceVouch else {
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持为其他设备开通。请先更新，或在该设备上单独配对。"))
        }
        let request = RemoteVouchRequest(requestID: UUID(), deviceID: device.id, name: device.name, model: device.model,
                                         platform: device.platform, publicKey: device.publicKey)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RemoteVouchResult, Error>) in
            vouchWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.vouchDevice, payload: RemoteJSON.encode(request)))
        }
    }

    /// 远程桌面放大后能不能按看得见的那块重新取画面（老 Mac 收到 `desktopRegion` 会断开整条连接）。
    var supportsDesktopRegion: Bool { macFeatures.contains(RemoteFeature.desktopRegion) }

    /// 远程桌面能不能只看一个窗口（老 Mac 不认开流请求里的 `windowID`，收到 `desktopWindows` 会断开整条连接）。
    var supportsDesktopWindows: Bool { macFeatures.contains(RemoteFeature.desktopWindows) }

    /// 那台 Mac 上此刻能单独看的窗口，最前面的在前。Mac 版本太旧抛 `RemoteAttachError.rejected`；列不出来
    ///（没开远程桌面、没授权）不算错误，看结果里的 `message`。
    func desktopWindows() async throws -> RemoteDesktopWindowList {
        try await requestWindows(RemoteDesktopWindowListRequest(requestID: UUID()))
    }

    var supportsDesktopWindowThumbnails: Bool { macFeatures.contains(RemoteFeature.desktopWindowThumbnails) }

    /// 这几个窗口此刻的缩略图（JPEG，长边约 `pixels` 像素），键是窗口号。一次最多 `thumbnailBatch` 个；
    /// Mac 不支持、截不到的返回里没有。
    func desktopWindowThumbnails(_ ids: [UInt32], pixels: Int) async throws -> [UInt32: Data] {
        guard supportsDesktopWindowThumbnails, !ids.isEmpty else { return [:] }
        let list = try await requestWindows(RemoteDesktopWindowListRequest(
            requestID: UUID(), thumbnailsFor: Array(ids.prefix(RemoteDesktopWindowListRequest.thumbnailBatch)), thumbnailPixels: pixels))
        var result: [UInt32: Data] = [:]
        for (key, data) in list.thumbnails ?? [:] { if let id = UInt32(key) { result[id] = data } }
        return result
    }

    private func requestWindows(_ request: RemoteDesktopWindowListRequest) async throws -> RemoteDesktopWindowList {
        await connect()
        guard state == .connected, let link else { throw connectionFailure }
        guard supportsDesktopWindows else {
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持窗口模式。请先更新。"))
        }
        return try await withCheckedThrowingContinuation { continuation in
            windowListWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.desktopWindows, payload: RemoteJSON.encode(request)))
        }
    }

    /// 能不能列出那台 Mac 装着的 App 并打开一个（老 Mac 收到 `desktopApps` 会断开整条连接）。
    var supportsDesktopApps: Bool { macFeatures.contains(RemoteFeature.desktopApps) }

    /// 那台 Mac 上装着的 App（不含图标）。列不出来（没开远程桌面）不算错误，看结果里的 `message`。
    func desktopApps() async throws -> RemoteDesktopAppList {
        try await requestApps(RemoteDesktopAppsRequest(requestID: UUID()))
    }

    /// 其中几个 App 的图标（PNG），键是 `RemoteDesktopApp.id`。一次最多 `RemoteDesktopAppsRequest.iconBatch` 个。
    func desktopAppIcons(_ ids: [String]) async throws -> [String: Data] {
        try await requestApps(RemoteDesktopAppsRequest(requestID: UUID(), iconsFor: ids)).icons ?? [:]
    }

    /// 打开那台 Mac 上的一个 App，等它的窗口出来（最多十几秒）。
    func launchDesktopApp(_ id: String, activate: Bool) async throws -> RemoteDesktopAppLaunchResult {
        let link = try await appsLink()
        let request = RemoteDesktopAppLaunchRequest(requestID: UUID(), id: id, activate: activate)
        return try await withCheckedThrowingContinuation { continuation in
            appLaunchWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.desktopAppLaunch, payload: RemoteJSON.encode(request)))
        }
    }

    private func requestApps(_ request: RemoteDesktopAppsRequest) async throws -> RemoteDesktopAppList {
        let link = try await appsLink()
        return try await withCheckedThrowingContinuation { continuation in
            appListWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.desktopApps, payload: RemoteJSON.encode(request)))
        }
    }

    private func appsLink() async throws -> RemoteLink {
        await connect()
        guard state == .connected, let link else { throw connectionFailure }
        guard supportsDesktopApps else {
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持打开 App。请先更新。"))
        }
        return link
    }

    /// 关远控标签时能不能连 Mac 上的终端一起关（老 Mac 收到 `closeSession` 会断开整条连接）。
    var supportsCloseSession: Bool { macFeatures.contains(RemoteFeature.closeSession) }

    /// 请 Mac 关掉它上面的一条会话（所在标签连同连接 / shell）。只发不等：手机这边随后照常关自己的标签，
    /// Mac 关掉以后会话列表会推来新的一份。没连着或 Mac 不支持时什么也不做。
    func closeSessionOnMac(_ sessionID: UUID) {
        guard state == .connected, let link, supportsCloseSession else { return }
        link.send(RemoteMessage(.closeSession, payload: RemoteJSON.encode(RemoteCloseSessionRequest(sessionID: sessionID))))
    }

    /// 设备上排过的标签顺序能不能让 Mac 跟着排（老 Mac 收到 `arrangeSessions` 会断开整条连接）。
    var supportsArrangeSessions: Bool { macFeatures.contains(RemoteFeature.arrangeSessions) }

    /// 请 Mac 照设备上的顺序排它的标签（`RemoteArrangeSessionsRequest`）。只发不等：排完 Mac 会推新的会话列表。
    /// 没连着、Mac 不支持或顺序里不到两个标签时什么也不做。
    func arrangeSessionsOnMac(_ order: [UUID]) {
        guard order.count > 1, state == .connected, let link, supportsArrangeSessions else { return }
        link.send(RemoteMessage(.arrangeSessions, payload: RemoteJSON.encode(RemoteArrangeSessionsRequest(order: order))))
    }

    /// 远控终端里能不能贴图片（老 Mac 收到 `terminalImage` 会断开整条连接）。
    var supportsTerminalImage: Bool { macFeatures.contains(RemoteFeature.terminalImage) }

    /// 贴图等 Mac 回复的上限：SSH 会话要先把图片传到服务器上。
    private static let terminalImageTimeout = Duration.seconds(60)

    /// 把一张图片交给接入的终端，等 Mac 处理完：本机 shell 放进 Mac 剪贴板并按了 Ctrl+V（`.clipboard`），
    /// SSH 会话传成了服务器上的文件（`.file`，路径由调用方粘进终端）。
    func sendTerminalImage(_ image: TerminalImage, over attachment: RemoteAttachment) async throws -> TerminalImageDelivery {
        guard supportsTerminalImage else {
            throw TerminalImageError.unsupported(String(localized: "Mac 上的 uTerm 版本太旧，不支持向终端粘贴图片。请先更新。"))
        }
        guard image.data.count <= RemoteTerminalImageRequest.maxImageBytes else {
            throw TerminalImageError.unsupported(String(localized: "图片太大"))
        }
        // 重连的空档里调用方手上可能还是旧连接的接入：发出去不会有回音，断开时也不会被收尾（只认当前连接）。
        guard attachment.link === link else { throw RemoteProtocolError.closed }
        let request = RemoteTerminalImageRequest(requestID: UUID(), image: image)
        let requestID = request.requestID
        // 整张图是一条消息，量不出发了多少：发出去之前停在「发送」的起点，链路接走之后进「等对方处理」。
        // 进度的接收方要在这个任务里取，下面的回调在链路队列上。
        let progress = PasteProgressReporter.sink
        progress?(PasteProgress(.sending))
        let result = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<RemoteTerminalImageResult, Error>) in
            imageWaiters[requestID] = continuation
            let link = attachment.link, channel = attachment.channel
            link.queue.async {
                // 几 MB 的拼装不放主线程。
                link.sendOnQueue(RemoteMessage(.terminalImage, channel: channel, payload: request.encoded())) { error in
                    if error == nil { progress?(PasteProgress(.finishing)) }
                }
            }
            // Mac 一直不回（处理途中出错、旧版本丢了请求）也不能让贴图一直转圈。
            Task { [weak self] in
                try? await Task.sleep(for: Self.terminalImageTimeout)
                self?.imageWaiters.removeValue(forKey: requestID)?.resume(throwing: RemoteProtocolError.timeout)
            }
        }
        if let error = result.error { throw TerminalImageError.unsupported(error) }
        return result.path.map { .file(path: $0) } ?? .clipboard
    }

    /// 请 Mac 开一个本机 shell（Mac 上同时弹出它的终端窗口），返回会话 id；之后照常 `attach`。
    /// Mac 上没开「允许打开本机终端」、辅助程序没授权等情况抛 `RemoteAttachError.rejected`，带给人看的原因；
    /// 连不上 Mac 抛 `.unreachable`。
    func openLocalShell(directory: String? = nil) async throws -> UUID {
        await connect()
        guard state == .connected, let link else {
            throw connectionFailure
        }
        guard supportsLocalShell else {
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持新建本机终端。请先更新。"))
        }
        let requestID = UUID()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UUID, Error>) in
            localShellWaiters[requestID] = continuation
            link.send(RemoteMessage(.openLocalShell, payload: RemoteJSON.encode(RemoteOpenLocalShellRequest(requestID: requestID, directory: directory))))
        }
    }

    /// 问 Mac 最近的工作区，给「开在哪」用。连不上、老 Mac、Mac 没开本机终端都回 nil 或空列表：这时不用问，
    /// 直接走 `openLocalShell()`，开不了的原因由它报。
    func localWorkspaces() async -> RemoteLocalWorkspaces? {
        await connect()
        guard state == .connected, let link, macFeatures.contains(RemoteFeature.localWorkspaces) else { return nil }
        let requestID = UUID()
        return await withCheckedContinuation { continuation in
            workspaceWaiters[requestID] = continuation
            link.send(RemoteMessage(.listLocalWorkspaces, payload: RemoteJSON.encode(RemoteLocalWorkspacesRequest(requestID: requestID))))
        }
    }
}
