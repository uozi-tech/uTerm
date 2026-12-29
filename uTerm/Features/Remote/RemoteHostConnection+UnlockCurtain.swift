import Foundation

// MARK: - 远程解锁与帘幕

extension RemoteHostConnection {
    /// 开桌面流后（手机支持远程解锁时）：挂本连接的锁屏状态监听并确保服务端统一接好本机解除幕帘出口（多流并发时幂等只挂一次）。
    func setupScreenControl() {
        // 不看开关：开关关着也要推锁屏状态，手机才能显示「已锁定、未开启远程解锁」并在开关打开后立刻可用。
        guard peerSupportsUnlock, let controller = server.screenController, lockObservers.isEmpty else { return }
        server.ensureScreenControlWired()
        let center = DistributedNotificationCenter.default()
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            let observer = center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.lockSituationChanged() }
            }
            lockObservers.append(observer)
        }
        watchAuthPrompts(controller)
    }

    /// 验证框、`SecureInput`、菜单栏露没露着都没有统一通知可听，每半秒看一次（几毫秒），变了就推新状态。
    private func watchAuthPrompts(_ controller: any RemoteScreenController) {
        authPromptWatch?.cancel()
        lastAuthPrompt = peerSupportsAuthPrompt ? reportableAuthPrompt(controller) : nil
        lastSecureInput = controller.isSecureInputActive
        lastMenuBarHeights = menuBarHeights(controller)
        lastShortcuts = server.desktopEnvironment.systemShortcuts()
        lastCurtainCovers = curtainCovers(controller)
        authPromptWatch = Task { [weak self, weak controller] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.authPromptPollInterval)
                guard let self, let controller, !Task.isCancelled else { return }
                let prompt = self.peerSupportsAuthPrompt ? self.reportableAuthPrompt(controller) : nil
                let secure = controller.isSecureInputActive
                guard prompt != self.lastAuthPrompt || secure != self.lastSecureInput
                    || self.menuBarHeights(controller) != self.lastMenuBarHeights
                    || self.server.desktopEnvironment.systemShortcuts() != self.lastShortcuts
                    || self.curtainCovers(controller) != self.lastCurtainCovers else { continue }
                if prompt != self.lastAuthPrompt, let prompt {
                    AppLogger.notice("远程桌面：Mac 上出现验证框（\(prompt.kind.rawValue)）", category: RemoteLog.category)
                }
                self.sendScreenState()
            }
        }
    }

    static let authPromptPollInterval: Duration = .milliseconds(500)

    /// 要报给主控端的框：锁屏上不报（先解锁），试过不收密码的不报。
    private func reportableAuthPrompt(_ controller: any RemoteScreenController) -> RemoteDesktopAuthPrompt? {
        guard !controller.isLocked, let prompt = controller.currentAuthPrompt(),
              !nonPasswordAuthPrompts.contains(prompt.id) else { return nil }
        return prompt
    }

    /// 看整块显示器的各路桌面流，那块屏顶上此刻显示着的菜单栏多高。锁屏上没有菜单栏；只看一个窗口的不报。
    private func menuBarHeights(_ controller: any RemoteScreenController) -> [UInt32: Double] {
        guard !controller.isLocked else { return [:] }
        return desktops.filter { $0.value.windowID == nil }
            .compactMapValues { server.desktopEnvironment.menuBarHeight($0.displayID) }
    }

    /// 帘幕开着时，各路桌面流看的那块屏上盖没盖黑窗口。插拔显示器会变。
    private func curtainCovers(_ controller: any RemoteScreenController) -> [UInt32: Bool] {
        guard controller.isCurtained else { return [:] }
        return desktops.mapValues { controller.curtainCovers($0.displayID) }
    }

    func teardownScreenControl() {
        authPromptWatch?.cancel()
        authPromptWatch = nil
        lastAuthPrompt = nil
        lastSecureInput = false
        lastMenuBarHeights = [:]
        lastShortcuts = nil
        lastCurtainCovers = [:]
        nonPasswordAuthPrompts.removeAll()
        for observer in lockObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        lockObservers.removeAll()
    }

    /// 锁上 / 解开了，或「允许远程解锁」开关变了：推新状态。开流时没查过插件的（看着的时候才锁上），查完有变化再推一次。
    func lockSituationChanged() {
        sendScreenState()
        guard let controller = server.screenController, controller.isLocked, server.desktopEnvironment.isUnlockEnabled() else { return }
        Task { [weak self] in
            guard let self, await server.refreshAutoUnlockIssue(), !isClosed else { return }
            sendScreenState()
        }
    }

    /// 把当前锁屏 / 帘幕 / 安全输入状态推给主控端（传通道只推给那一路，不传则广播给当前全部桌面流）。
    func sendScreenState(to targetChannel: UInt32? = nil) {
        guard peerSupportsUnlock, let controller = server.screenController else { return }
        let channels: [UInt32] = if let targetChannel {
            desktops[targetChannel] != nil ? [targetChannel] : []
        } else {
            Array(desktops.keys)
        }
        guard !channels.isEmpty else { return }
        let secure = controller.isSecureInputActive
        lastSecureInput = secure
        var state = RemoteDesktopScreenState(
            locked: controller.isLocked, curtained: controller.isCurtained,
            unlockAvailable: server.desktopEnvironment.isUnlockEnabled() && (server.desktopViewer?.canControl ?? false),
            secureInput: secure ? true : nil)
        state.shortcuts = server.desktopEnvironment.systemShortcuts()
        lastShortcuts = state.shortcuts
        if state.locked, state.unlockAvailable { state.autoUnlockIssue = server.autoUnlockIssue }
        if peerSupportsAuthPrompt {
            // 锁屏上不会有这类框；即使有也先解锁。
            state.authPrompt = reportableAuthPrompt(controller)
            lastAuthPrompt = state.authPrompt
        }
        let menuBars = menuBarHeights(controller)
        // 已经停掉的通道不留着：留着就一直和现状对不上，每半秒白推一次。
        lastMenuBarHeights = lastMenuBarHeights.filter { desktops[$0.key] != nil }
        let covers = curtainCovers(controller)
        lastCurtainCovers = lastCurtainCovers.filter { desktops[$0.key] != nil }
        for ch in channels {
            state.curtainCovers = covers[ch]
            lastCurtainCovers[ch] = covers[ch]
            state.menuBarHeight = menuBars[ch]
            lastMenuBarHeights[ch] = menuBars[ch]
            link.send(RemoteMessage(.desktopScreenState, channel: ch, payload: RemoteJSON.encode(state)))
        }
    }

    /// 发请求的这条连接正是在看屏幕、能控制的那一路（另一台已配对的手机没开桌面流，不能替它解锁）。
    private func ownsControllingDesktop(channel: UInt32) -> Bool {
        guard let slot = desktops[channel], slot.canControl, let viewer = server.desktopViewer else { return false }
        return viewer.connection == id && viewer.canControl
    }

    private func canUnlockRemotely(channel: UInt32) -> Bool {
        peerSupportsUnlock && server.desktopEnvironment.isUnlockEnabled()
            && ownsControllingDesktop(channel: channel) && server.screenController != nil
    }

    func handleUnlock(requestID: UUID, password: String, channel: UInt32) {
        func reply(_ outcome: RemoteDesktopUnlockResult.Outcome) {
            link.send(RemoteMessage(.desktopUnlockResult, channel: channel,
                                    payload: RemoteJSON.encode(RemoteDesktopUnlockResult(requestID: requestID, outcome: outcome))))
        }
        guard canUnlockRemotely(channel: channel), !unlockInFlight, !server.isAutoUnlockInFlight,
              let controller = server.screenController else { return reply(.notAllowed) }
        guard controller.isLocked else { return reply(.notLocked) }
        AppLogger.info("远程桌面：\(self.peerName) 请求解锁 Mac", category: RemoteLog.category)
        unlockInFlight = true
        // 帘幕开着时注入的按键进不了锁屏密码框（2026-11-09 真机实测，见 `RemoteUnlockTypist`）：打字时撤掉，
        // 打完密码、按回车之前再挂上——锁屏一消失物理屏已经是黑的，不会闪出桌面。打字期间物理屏上看到的只是锁屏。
        let wasCurtained = controller.isCurtained
        if wasCurtained { controller.setCurtain(false) }
        let peerName = self.peerName
        Task {
            let attempt = await controller.unlock(password: password) {
                _ = controller.enableCurtain(controllerName: peerName)
            }
            let success = attempt == .unlocked
            unlockInFlight = false
            guard !isClosed, let slot = desktops[channel] else {
                // 手机在解锁过程中走了：通过服务端幕帘持有者协调，若已无其他持有者则立刻锁回，绝不误踢其他活跃流。
                if success {
                    let tempHolder = UUID()
                    server.registerCurtainHolder(tempHolder, unlocked: true)
                    server.releaseCurtainHolder(tempHolder)
                } else if controller.isCurtained != wasCurtained, !server.hasActiveCurtainHolders {
                    controller.setCurtain(wasCurtained, controllerName: wasCurtained ? peerName : nil)
                }
                return
            }
            if success {
                // 中途被 Mac 前的人解开时没走到回车那一步，这里补上帘幕。
                if !controller.isCurtained { _ = controller.enableCurtain(controllerName: peerName) }
                let holderID = slot.curtainHolderID ?? UUID()
                slot.curtainHolderID = holderID
                server.registerCurtainHolder(holderID, unlocked: true)
                AppLogger.info("远程桌面：解锁成功，已进入帘幕", category: RemoteLog.category)
            } else {
                // 没解开：恢复解锁前的帘幕状态，Mac 前的人还能看到锁屏。
                if controller.isCurtained != wasCurtained {
                    controller.setCurtain(wasCurtained, controllerName: wasCurtained ? peerName : nil)
                }
                AppLogger.info(attempt == .inputBlocked ? "远程桌面：解锁未进行（有程序占着键盘）"
                                                        : "远程桌面：解锁未成功（输完密码仍锁着）", category: RemoteLog.category)
            }
            reply(Self.unlockOutcome(attempt, peerKnowsBlocked: peerSupportsUnlockOutcomes))
            sendScreenState()
        }
    }

    /// 回应屏上的验证框。和远程解锁同一道门：开了「允许远程解锁」、是正在看屏幕且能控制的那一路。
    func handleAuthPrompt(_ request: RemoteDesktopAuthPromptRequest, password: String?, channel: UInt32) {
        func reply(_ outcome: RemoteDesktopAuthPromptResult.Outcome) {
            link.send(RemoteMessage(.desktopAuthPromptResult, channel: channel, payload: RemoteJSON.encode(
                RemoteDesktopAuthPromptResult(requestID: request.requestID, outcome: outcome))))
        }
        guard peerSupportsAuthPrompt, canUnlockRemotely(channel: channel), !authPromptInFlight, !unlockInFlight,
              let controller = server.screenController else { return reply(.notAllowed) }
        guard !controller.isLocked else { return reply(.gone) }
        if request.action == .fill, password?.isEmpty ?? true { return reply(.notFocused) }
        AppLogger.info("远程桌面：\(self.peerName) 回应 Mac 上的验证框（\(request.action.rawValue)）",
                       category: RemoteLog.category)
        authPromptInFlight = true
        Task {
            let attempt = await controller.answerAuthPrompt(id: request.promptID, action: request.action,
                                                            password: password)
            authPromptInFlight = false
            if attempt == .noPasswordField { nonPasswordAuthPrompts.insert(request.promptID) }
            AppLogger.notice("远程桌面：验证框回应结果 \(String(describing: attempt))", category: RemoteLog.category)
            guard !isClosed, desktops[channel] != nil else { return }
            reply(Self.authPromptOutcome(attempt))
            sendScreenState()
        }
    }

    nonisolated static func authPromptOutcome(_ attempt: RemoteAuthPromptAttempt) -> RemoteDesktopAuthPromptResult.Outcome {
        switch attempt {
        case .accepted: .accepted
        case .rejected: .rejected
        case .cancelled: .cancelled
        case .gone: .gone
        case .notFocused: .notFocused
        case .noPasswordField: .noPasswordField
        }
    }

    /// 解锁结果怎么告诉对端：老对端不认 `inputBlocked`，退回 `stillLocked`。
    nonisolated static func unlockOutcome(_ attempt: RemoteUnlockAttempt,
                                          peerKnowsBlocked: Bool) -> RemoteDesktopUnlockResult.Outcome {
        switch attempt {
        case .unlocked: .unlocked
        case .stillLocked: .stillLocked
        case .inputBlocked: peerKnowsBlocked ? .inputBlocked : .stillLocked
        }
    }

    func setCurtain(_ on: Bool, channel: UInt32) {
        // 收到就记一笔（notice 落盘）：2026-12-11 解锁后帘幕关不掉、重连才关上，事后日志里看不出手机发没发、发的是开还是关。
        let current = server.screenController?.isCurtained
        AppLogger.notice("远程桌面：\(self.peerName) 要\(on ? "开" : "关")帘幕（现在\(current == true ? "开着" : "关着")）",
                         category: RemoteLog.category)
        guard let controller = server.screenController, ownsControllingDesktop(channel: channel) else {
            AppLogger.notice("远程桌面：帘幕请求没照办：这一路不是正在看、能控制的那一路"
                             + "（通道 \(channel)，在看的 \(self.server.desktopViewer.map { "\($0.deviceName) 通道 \($0.channel) 可控制 \($0.canControl)" } ?? "无")）",
                             category: RemoteLog.category)
            return
        }
        // 关帘幕不看开关：开关中途被关掉时，手机仍要能把帘幕撤掉。开帘幕才要求开关打开。
        if on, !canUnlockRemotely(channel: channel) {
            AppLogger.notice("远程桌面：帘幕请求没照办：没开「允许远程解锁」", category: RemoteLog.category)
            return
        }
        if on {
            if controller.enableCurtain(controllerName: peerName), let slot = desktops[channel] {
                let holderID = slot.curtainHolderID ?? UUID()
                slot.curtainHolderID = holderID
                server.registerCurtainHolder(holderID, unlocked: false)
            }
        } else {
            controller.setCurtain(false, controllerName: nil)
        }
        sendScreenState()
    }
}
