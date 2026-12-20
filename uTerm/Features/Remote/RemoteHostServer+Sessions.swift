import Foundation

extension RemoteHostServer {
    // MARK: - 会话与接管

    /// 会话列表，按 Mac 上的标签顺序排（`TerminalSessionRegistry.orderedEntries`），每条带上排位。
    func sessionInfos() -> [RemoteSessionInfo] {
        let ordered = sessions.orderedSessions()
        listedTabOrder = ordered.map(\.id)
        return ordered.enumerated().map { index, entry in
            RemoteSessionInfo(id: entry.id, serverID: entry.serverID, serverName: entry.serverName, title: entry.title,
                              windowKind: entry.windowKind, connectedAt: entry.connectedAt,
                              controlledBy: controllers[entry.id].flatMap { connections[$0.connection]?.peerName },
                              tabTitle: entry.tabTitle, order: index)
        }
    }

    /// 此刻有程序状态的会话（订阅时的全量快照）。
    func programStatusSnapshot() -> [RemoteProgramStatusUpdate.Entry] {
        sessions.orderedSessions().compactMap { entry in
            entry.program.map { RemoteProgramStatusUpdate.Entry(sessionID: entry.id, status: RemoteProgramStatus($0)) }
        }
    }

    /// 接入、看列表之前要等的：Mac 刚重启时本机终端还没接回来。
    func waitForSessionRestoration() async {
        if let sessionRestoration { await sessionRestoration() }
        await sessions.waitUntilRestored()
    }

    /// 某个连接接管一个会话。之前接管它的另一个连接收到「已被接管」并断开该终端。
    func claim(sessionID: UUID, connection: RemoteHostConnection, channel: UInt32) {
        if let previous = controllers[sessionID],
           previous.connection != connection.id || previous.channel != channel,
           let holder = connections[previous.connection] {
            holder.detach(channel: previous.channel, notify: true, reason: String(localized: "已被 \(connection.peerName) 接管"))
        }
        controllers[sessionID] = (connection.id, channel)
        lastRemoteInput = Date()
        controllersChanged()
    }

    func isController(sessionID: UUID, connection: RemoteHostConnection, channel: UInt32) -> Bool {
        guard let current = controllers[sessionID] else { return false }
        return current.connection == connection.id && current.channel == channel
    }

    func release(sessionID: UUID, connection: RemoteHostConnection, channel: UInt32) {
        guard isController(sessionID: sessionID, connection: connection, channel: channel) else { return }
        controllers.removeValue(forKey: sessionID)
        controllersChanged()
    }

    private func controllersChanged() {
        updateActivity()
        for connection in connections.values { connection.sendSessions() }
        onStateChange?()
    }

    /// 手机发来了输入，或刚接入一个终端。
    func noteRemoteInput() {
        lastRemoteInput = Date()
        updateActivity()
    }

    /// 手机正在收输出。可能很频繁，所以调用方应当节流。
    func noteRemoteOutput() {
        lastRemoteOutput = Date()
        updateActivity()
    }

    /// 有人在用终端时别让 Mac 闲置睡眠，不然手机那头会突然断掉（规则见 `RemoteSleepPolicy`）；有人在看屏幕时
    /// 连显示器也不让熄（熄屏后 ScreenCaptureKit 不出帧，手机上就是一张冻住的画面）。
    func updateActivity() {
        var options: ProcessInfo.ActivityOptions = []
        let now = Date()
        if !controllers.isEmpty,
           RemoteSleepPolicy.holdsAwake(now: now, lastInput: lastRemoteInput, lastOutput: lastRemoteOutput) {
            options.insert(.idleSystemSleepDisabled)
            scheduleActivityRecheck(now: now)
        }
        if desktopViewer != nil || !agentViewers.isEmpty {
            options.formUnion([.idleSystemSleepDisabled, .idleDisplaySleepDisabled])
        }
        guard options != activityOptions else { return }
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        activityOptions = options
        if !options.isEmpty {
            activity = ProcessInfo.processInfo.beginActivity(
                options: options, reason: desktopViewer != nil ? "手机正在远程查看屏幕" : "手机正在远程控制终端")
        }
    }

    /// 不用了不会有人来通知，到点自己重算一次。
    private func scheduleActivityRecheck(now: Date) {
        guard activityRecheck == nil else { return }
        let expiry = RemoteSleepPolicy.expiry(lastInput: lastRemoteInput, lastOutput: lastRemoteOutput)
        let delay = max(1, (expiry ?? now).timeIntervalSince(now))
        activityRecheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.activityRecheck = nil
            self.updateActivity()
        }
    }

    func observeSessions(generation: Int) {
        sessions.observe(RemoteHostSessionObserver(
            sessionsChanged: { [weak self] alive in
                guard let self, self.isRunning, generation == self.observationGeneration else { return }
                for connection in self.connections.values { connection.sessionsChanged(alive: alive) }
            },
            // 程序可能每秒改很多次标题（Claude Code 的转圈动画），所以标签名不走即时通道，
            // 第一次变化后等一个间隔，把这段时间的变化合成一次推送。
            titlesChanged: { [weak self] in self?.scheduleTabTitlePush(generation: generation) },
            // 程序状态不节流：「等待确认」要马上到手机上。同一轮主线程里的多次变化由观察回调合成一次。
            programStatusChanged: { [weak self] in
                guard let self, self.isRunning, generation == self.observationGeneration else { return }
                self.pushProgramStatusChanges()
            },
            // Mac 上重排、拆分、跨组拖动标签：重发会话列表，设备上的标签跟着换顺序。新开、关掉标签时列表已经随之发过了。
            orderChanged: { [weak self] in
                guard let self, self.isRunning, generation == self.observationGeneration else { return }
                if self.sessions.orderedSessions().map(\.id) != self.listedTabOrder {
                    for connection in self.connections.values { connection.sendSessions() }
                }
            },
            // Code 标签页：会话增减、结束、选中、位置马上推；只是标题、记录路径变了同标签名一样节流。
            codeTabsChanged: { [weak self] in
                guard let self, self.isRunning, generation == self.observationGeneration else { return }
                self.codeTabsChanged(generation: generation)
            },
            // 控制台：状态、聊天的版本号变了马上推（设备据此取新的聊天记录）。
            consolesChanged: { [weak self] in
                guard let self, self.isRunning, generation == self.observationGeneration else { return }
                for connection in self.connections.values { connection.sendConsolesIfChanged() }
            }))
    }

    private func codeTabsChanged(generation: Int) {
        let current = sessions.codeTabs()
        let titlesOnly = current.map { $0.sameShape(as: observedCodeTabs) } ?? false
        observedCodeTabs = current
        guard titlesOnly else {
            for connection in connections.values { connection.sendCodeTabsIfChanged() }
            return
        }
        guard codeTabPush == nil else { return }
        codeTabPush = Task { [weak self] in
            try? await Task.sleep(for: RemoteConstants.tabTitlePushInterval)
            guard let self, generation == self.observationGeneration else { return }
            self.codeTabPush = nil
            guard self.isRunning else { return }
            for connection in self.connections.values { connection.sendCodeTabsIfChanged() }
        }
    }

    func currentProgramReports() -> [UUID: ProgramStatusRecord] {
        var reports: [UUID: ProgramStatusRecord] = [:]
        for entry in sessions.orderedSessions() {
            if let report = entry.program { reports[entry.id] = report }
        }
        return reports
    }

    private func pushProgramStatusChanges() {
        let current = currentProgramReports()
        let previous = pushedProgramReports
        pushedProgramReports = current
        let changed = Set(current.keys).union(previous.keys).filter { current[$0] != previous[$0] }
        guard !changed.isEmpty else { return }
        let update = RemoteProgramStatusUpdate(replacesAll: false, entries: changed.sorted { $0.uuidString < $1.uuidString }.map {
            RemoteProgramStatusUpdate.Entry(sessionID: $0, status: current[$0].map(RemoteProgramStatus.init))
        })
        for connection in connections.values { connection.sendProgramStatus(update) }
    }

    private func scheduleTabTitlePush(generation: Int) {
        guard isRunning, generation == observationGeneration, tabTitlePush == nil else { return }
        tabTitlePush = Task { [weak self] in
            try? await Task.sleep(for: RemoteConstants.tabTitlePushInterval)
            // 旧代次的任务（start() 已经撤掉它）不碰 tabTitlePush：那里可能已经是新代次的任务。
            guard let self, generation == self.observationGeneration else { return }
            self.tabTitlePush = nil
            guard self.isRunning else { return }
            for connection in self.connections.values { connection.sendSessions() }
        }
    }
}
