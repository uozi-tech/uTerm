import Foundation

/// 控制台经远控链路给设备用（`RemoteConsoles.swift`）在 App 里的这一半：报控制台列表、办设备的请求。
///
/// 门禁同 Code 标签页：要打开「允许打开本机终端」（控制台就是在这台 Mac 上跑 Claude）。没打开时列表是空的、请求一律拒绝。
@MainActor
enum ConsoleRemote {
    /// 66 号消息的内容。
    static func catalog(store: ConsoleProfileStore = .shared, runtime: ConsoleRuntime = .shared,
                        allowed: Bool) -> [RemoteConsoleInfo] {
        guard allowed else { return [] }
        return store.profiles.map { profile in
            let hub = runtime.hub(for: profile.id)
            let state = runtime.state(for: profile.id)
            let failure: String? = if case .failed(let message) = state { message } else { nil }
            return RemoteConsoleInfo(id: profile.id, name: profile.name, directory: profile.directory,
                                     state: stateName(state).rawValue, failure: failure,
                                     connected: hub?.isBridgeConnected ?? false, revision: hub?.revision ?? 0,
                                     waiting: hub?.waitingCount ?? 0, lastActivity: hub?.items.last?.date,
                                     attention: hub?.attention,
                                     bridgeOutdated: hub?.isBridgeOutdated == true ? true : nil,
                                     sessionIDs: hub?.sessionIDs,
                                     terminal: attachableTerminal(of: profile.id, runtime: runtime)?.id)
        }
    }

    /// 设备能接入的那个 shell：控制台在跑（含 Claude 已退出、shell 还在）且连着。
    private static func attachableTerminal(of profileID: UUID, runtime: ConsoleRuntime) -> LocalShellPane? {
        guard let pane = runtime.instance(for: profileID)?.pane, pane.session.connectionState == .connected else { return nil }
        return pane
    }

    /// 设备按 `RemoteConsoleInfo.terminal` 接入时找会话本体（`RemoteRegistrySessions.consoleTerminal`）。门禁同列表。
    static func terminalSession(_ id: UUID, runtime: ConsoleRuntime = .shared, allowed: Bool) -> TerminalSession? {
        guard allowed else { return nil }
        for profileID in runtime.instances.keys {
            if let pane = attachableTerminal(of: profileID, runtime: runtime), pane.id == id { return pane.session }
        }
        return nil
    }

    static func stateName(_ state: ConsoleRuntime.State) -> RemoteConsoleState {
        switch state {
        case .stopped: .stopped
        case .starting: .starting
        case .running: .running
        case .ended: .ended
        case .failed: .failed
        }
    }

    /// 办设备的一个请求。
    static func perform(_ request: RemoteConsoleRequest, store: ConsoleProfileStore = .shared,
                        runtime: ConsoleRuntime = .shared, allowed: Bool) async -> RemoteConsoleReply {
        guard allowed else {
            return .failure(request, String(localized: "Mac 上没有打开「允许打开本机终端」。在 Mac 的 uTerm 里打开「设置 › 远程控制」。"))
        }
        guard let action = request.knownAction else {
            return .failure(request, String(localized: "Mac 上的 uTerm 不认识这个操作。把 Mac 上的 uTerm 更新到最新版后再试"))
        }
        guard store.profile(request.console) != nil, let hub = runtime.hub(for: request.console) else {
            return .failure(request, String(localized: "Mac 上没有这个控制台了"))
        }
        switch action {
        case .history:
            let page = hub.remoteHistory(since: request.since)
            return RemoteConsoleReply(requestID: request.requestID, revision: page.revision, items: page.items,
                                      reset: page.reset, hasEarlier: page.hasEarlier)
        case .send:
            let files = (request.files ?? []).map { (name: $0.name, data: $0.data) }
            guard files.allSatisfy({ $0.data.count <= RemoteConsoleLimits.attachmentBytes }) else {
                return .failure(request, String(localized: "附件太大，在 Mac 上发"))
            }
            do {
                try hub.send(text: request.text ?? "", files: files)
                return .done(request)
            } catch {
                return .failure(request, error.localizedDescription)
            }
        case .planAction:
            guard let item = request.item, let key = request.key,
                  let planAction = request.planAction.flatMap(ConsoleWire.PlanAction.init(rawValue:)) else {
                return .failure(request, String(localized: "这个按钮的信息不全"))
            }
            // 旧版设备不认后来加的状态（「执行中」「已转到新卡片」），当成待批照出按钮：告诉它这一项已经不用处理。
            guard let status = hub.itemStatus(itemID: item, key: key), ConsoleCopy.isPending(status) else {
                return .failure(request, String(localized: "这一项已经处理过了，或者已转到新的卡片上。把这台设备上的 uTerm 更新到最新版后看得更清楚。",
                                                comment: "控制台：设备按了一项已经不在待处理的计划项"))
            }
            // 不认选项的旧版只会按「批准」：要选的项不收，告诉它去更新（不然 Claude 收到一个不知道选了哪个的批准）。
            if planAction == .approve, hub.planItem(itemID: item, key: key)?.isChoice == true {
                return .failure(request, String(localized: "这一项要在几个选项里选一个。把这台设备上的 uTerm 更新到最新版后再选，或者在 Mac 上选。",
                                                comment: "控制台：旧版手机对要选的计划项按了批准"))
            }
            hub.planAction(itemID: item, key: key, action: planAction, option: request.option,
                           editedDraft: request.draft)
            return .done(request)
        case .answer:
            guard let item = request.item, let key = request.key else {
                return .failure(request, String(localized: "这个按钮的信息不全"))
            }
            guard let status = hub.itemStatus(itemID: item, key: key), ConsoleCopy.isPending(status) else {
                return .failure(request, String(localized: "这一项已经处理过了，或者已转到新的卡片上。把这台设备上的 uTerm 更新到最新版后看得更清楚。",
                                                comment: "控制台：设备按了一项已经不在待处理的计划项"))
            }
            guard hub.planAnswer(itemID: item, key: key, text: request.text ?? "") else {
                return .failure(request, String(localized: "这个按钮的信息不全"))
            }
            return .done(request)
        case .permission:
            guard let item = request.item, let allow = request.allow else {
                return .failure(request, String(localized: "这个确认的信息不全"))
            }
            hub.answerPermission(itemID: item, allow: allow)
            return .done(request)
        case .edit, .recall:
            guard let item = request.item else {
                return .failure(request, String(localized: "这条消息的信息不全", comment: "控制台：设备改 / 撤回消息，请求里缺了是哪一条"))
            }
            do {
                if action == .edit {
                    try hub.edit(messageID: item, text: request.text ?? "")
                } else {
                    try hub.recall(messageID: item)
                }
                return .done(request)
            } catch {
                return .failure(request, error.localizedDescription)
            }
        case .steer, .interrupt:
            guard let item = request.item else {
                return .failure(request, String(localized: "这条消息的信息不全", comment: "控制台：设备改 / 撤回消息，请求里缺了是哪一条"))
            }
            do {
                if action == .steer {
                    try hub.steer(messageID: item)
                } else {
                    try hub.interrupt(messageID: item)
                }
                return .done(request)
            } catch {
                return .failure(request, error.localizedDescription)
            }
        case .start:
            await runtime.start(request.console)
            return .done(request)
        case .stop:
            runtime.stop(request.console)
            return .done(request)
        case .restart:
            await runtime.restart(request.console)
            return .done(request)
        case .attachment:
            guard let id = request.attachment, let found = try? hub.attachmentData(id) else {
                return .failure(request, String(localized: "Mac 上找不到这个附件了"))
            }
            guard found.info.size <= RemoteConsoleLimits.attachmentBytes, let data = try? Data(contentsOf: found.url) else {
                return .failure(request, String(localized: "附件太大，在 Mac 上看"))
            }
            return RemoteConsoleReply(requestID: request.requestID, data: data)
        }
    }
}

extension RemoteConsoleActor {
    /// App 里接控制台。
    @MainActor
    static func live(settings: RemoteControlSettings) -> RemoteConsoleActor {
        RemoteConsoleActor { [weak settings] request in
            await ConsoleRemote.perform(request, allowed: settings?.isLocalShellEnabled ?? false)
        }
    }
}
