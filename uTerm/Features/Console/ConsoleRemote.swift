import Foundation

/// bot 经远控链路给设备用（`RemoteConsoles.swift`）在 App 里的这一半：报 bot 列表、办设备的请求。
///
/// 门禁同 Code 标签页：要打开「允许打开本机终端」（bot 就是在这台 Mac 上跑 Claude / Codex）。没打开时列表是空的、请求一律拒绝。
@MainActor
enum ConsoleRemote {
    /// 66 号消息的内容。
    static func catalog(store: BotStore = .shared, runtime: BotRuntime = .shared,
                        allowed: Bool) -> [RemoteConsoleInfo] {
        guard allowed else { return [] }
        return store.profiles.map { profile in
            let hub = runtime.hub(for: profile.id)
            let state = runtime.state(for: profile.id)
            let failure: String? = switch state {
            case .failed(let message): message
            case .occupied: BotCopy.occupied
            default: nil
            }
            return RemoteConsoleInfo(id: profile.id, name: profile.name, directory: profile.directory,
                                     state: stateName(state).rawValue, failure: failure,
                                     connected: hub?.isConnected ?? false, revision: hub?.revision ?? 0,
                                     waiting: hub?.waitingCount ?? 0, lastActivity: hub?.items.last?.date,
                                     attention: hub?.attention,
                                     sessionIDs: hub?.sessionIDs, agent: hub?.agentName,
                                     working: hub?.isWorking == true ? true : nil,
                                     nextRunAt: runtime.driver(for: profile.id)?.session?.auto?.nextRunAt,
                                     runsAlone: runtime.driver(for: profile.id)?.runsAlone,
                                     background: runtime.driver(for: profile.id)?.session?.auto?.background,
                                     runs: runs(of: runtime.driver(for: profile.id)?.session),
                                     tool: profile.tool.rawValue,
                                     options: .init(approvalMode: profile.approvalMode.rawValue, model: profile.model, effort: profile.effort),
                                     originalApproval: runtime.driver(for: profile.id)?.originalApproval?.rawValue,
                                     inUse: runtime.driver(for: profile.id)?.modelPlace.inUse)
        }
    }

    /// 还在后台的，同 Mac 上输入框上面那一块。
    static func runs(of session: AgentdSession?) -> [RemoteConsoleInfo.Run]? {
        let runs = session?.backgroundRuns ?? []
        return runs.isEmpty ? nil : runs.map(RemoteConsoleInfo.Run.init)
    }

    static func stateName(_ state: BotRuntime.State) -> RemoteConsoleState {
        switch state {
        case .stopped: .stopped
        case .starting: .starting
        case .running: .running
        case .occupied, .failed: .failed
        }
    }

    /// 办设备的一个请求。
    static func perform(_ request: RemoteConsoleRequest, store: BotStore = .shared,
                        runtime: BotRuntime = .shared, allowed: Bool) async -> RemoteConsoleReply {
        guard allowed else {
            return .failure(request, String(localized: "Mac 未开启「允许打开本机终端」。在 Mac 的「设置 › 远程控制 › 高级」中开启。"))
        }
        guard let action = request.knownAction else {
            return .failure(request, String(localized: "Mac 上的 uTerm 不认识这个操作。把 Mac 上的 uTerm 更新到最新版后再试"))
        }
        guard store.profile(request.console) != nil, let hub = runtime.hub(for: request.console) else {
            return .failure(request, String(localized: "Mac 上没有这个 bot 了"))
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
            hub.answerPermission(itemID: item, !allow ? .deny(feedback: request.text) : request.option == RemoteConsoleRequest.forSession ? .allowForSession : .allow)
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
            runtime.start(request.console)
            return .done(request)
        case .stop:
            runtime.stop(request.console)
            return .done(request)
        case .restart:
            runtime.restart(request.console)
            return .done(request)
        case .configure:
            guard let driver = runtime.driver(for: request.console), let tool = store.profile(request.console)?.tool, let wanted = request.options else {
                return .failure(request, String(localized: "这个按钮的信息不全"))
            }
            var options = driver.options
            if let raw = wanted.approvalMode {
                guard let mode = AgentdApprovalMode(rawValue: raw), tool.approvalModes.contains(mode) else {
                    return .failure(request, String(localized: "Mac 上的 uTerm 不认识这个操作。把 Mac 上的 uTerm 更新到最新版后再试"))
                }
                options.approvalMode = mode
            } else {
                (options.model, options.effort) = (wanted.model, wanted.effort)
            }
            driver.choose(options)
            if wanted.approvalMode != nil { driver.settledApproval() }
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
    /// App 里接 bot。
    @MainActor
    static func live(settings: RemoteControlSettings) -> RemoteConsoleActor {
        RemoteConsoleActor { [weak settings] request in
            await ConsoleRemote.perform(request, allowed: settings?.isLocalShellEnabled ?? false)
        }
    }
}
