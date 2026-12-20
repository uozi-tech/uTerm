import Foundation
@preconcurrency import Network

extension RemoteHostServer {
    // MARK: - 自定义直连

    func setCustomAccess(_ id: UUID, publicKey: Data, allowed: Bool) async throws {
        if let agent {
            guard let reply = await agent.send(.customAccess(id, publicKey, allowed)), reply.ok else {
                throw RemoteProtocolError.closed
            }
            return
        }
        guard var peer = knownPeer(id: id), peer.publicKey == publicKey else { throw RemoteProtocolError.notPaired }
        peer.allowsCustomAccess = allowed ? true : nil
        try trust(peer)
    }

    /// 配对即授权（2026-12）：配对过的设备都能经固定端口连，不再逐台放行（`RemotePeer.allowsCustomAccess` 留着不读）。
    func allowsCustomAccess(_ id: UUID, publicKey: Data) -> Bool {
        guard isRunning, let peer = knownPeer(id: id) else { return false }
        return peer.publicKey == publicKey
    }

    /// 只在用户明确要求时交给系统分配，直接保留监听器，避免探测后再绑定的竞争。
    func chooseCustomPort() {
        if let agent { return agent.post(.chooseCustomPort) }
        guard case .failed = customStatus else { return }
        stopCustomListener()
        refreshCustomListener(choosePort: true)
    }

    func stopCustomListener() {
        customListener?.cancel()
        customListener = nil
        customStatus = .stopped
    }

    private func customListenerError(_ error: NWError) -> String {
        if case .posix(.EADDRINUSE) = error {
            return String(localized: "监听端口 \(String(customPort)) 已被占用")
        }
        return Self.describe(error)
    }

    /// 与 Bonjour 的随机端口隔离。一台配对过的设备都没有时不监听；撤销配对也要切断它已有的连接。
    func refreshCustomListener(choosePort: Bool = false) {
        for connection in connections.values where connection.isAuthorized {
            if case .customAddress = connection.origin, let id = connection.peerID, let key = connection.peerKey,
               !allowsCustomAccess(id, publicKey: key) { connection.close() }
        }
        guard isRunning, !trustedPeers.isEmpty else {
            stopCustomListener()
            return
        }
        guard customListener == nil, let port = NWEndpoint.Port(rawValue: customPort) else { return }
        do {
            let listener = try NWListener(using: RemoteLink.parameters(), on: choosePort ? .any : port)
            customListener = listener
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                DispatchQueue.main.async {
                    guard let self, let listener, self.customListener === listener else { return }
                    switch state {
                    case .ready:
                        self.customStatus = .listening
                        if choosePort, let selected = listener.port?.rawValue, selected != 0, selected != self.customPort {
                            let previous = self.customPort
                            self.customPort = selected
                            self.onCustomPortSelected?(previous, selected)
                        }
                    case .waiting(let error): self.customStatus = .failed(self.customListenerError(error))
                    case .failed(let error):
                        self.customStatus = .failed(self.customListenerError(error))
                        listener.cancel()
                        self.customListener = nil
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                DispatchQueue.main.async {
                    guard let self, let listener, self.customListener === listener else { return connection.cancel() }
                    self.accept(transport: RemoteNWTransport(connection: connection), origin: .customAddress)
                }
            }
            listener.start(queue: DispatchQueue(label: "com.uozi.uTerm.remote.custom"))
        } catch {
            customStatus = .failed((error as? NWError).map(customListenerError) ?? error.localizedDescription)
        }
    }

    // MARK: - 公网接入

    func allowsInternetAccess(_ id: UUID) -> Bool {
        internetAccessPolicy(id) && !identity.isBlocked(id)
    }

    /// 这个设备 ID 是谁：本机配对过的设备。信令用它决定回不回应。
    func knownPeer(id: UUID) -> RemotePeer? {
        if identity.isBlocked(id) { return nil }
        return identity.peer(id: id)
    }

    /// 能在设置里勾选公网接入的设备：配对过的设备（手机、Mac 都算）。
    var internetAccessCandidates: [RemotePeer] {
        trustedPeers.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// 按设置起停中继注册。配置变了就换一条。
    func updateInternetAccess(enabled: Bool, keepAwake: Bool) {
        keepsAwakeForInternet = keepAwake
        relayConfig = relayStore?.load() ?? relayConfig
        guard agent == nil else { return }
        if enabled, let relayConfig, relayRegistrationBlock == nil {
            if relayLink?.config != relayConfig {
                relayLink?.stop()
                let link = RemoteRelayHostLink(config: relayConfig, server: self, supersededBackoff: relaySupersededBackoff)
                relayLink = link
                link.start()
            }
        } else {
            relayLink?.stop()
            relayLink = nil
        }
        updateInternetActivity(active: relayLink != nil, keepAwake: keepAwake)
        internetAccessChanged()
    }

    /// 设置里的「重新连接」：被顶替后不等退避，立刻再注册。
    func reconnectRelay() {
        if let agent { return agent.post(.reconnectRelay) }
        relayLink?.reconnect()
    }

    /// 钥匙串里当前的中继配置（没有存储的测试里用内存里那份）。
    func loadRelayConfig() -> RemoteRelayConfig? {
        relayStore?.load() ?? relayConfig
    }

    /// 导入中继配置。文件不对、或是别的 Mac 发的成员证书（注册不了主机）时返回 false。
    @discardableResult
    func importRelayConfig(_ config: RemoteRelayConfig) -> Bool {
        guard !config.isCertificate else {
            AppLogger.info("没有导入中继配置：这是别的 Mac 发的成员证书，只能用来连那台 Mac", category: RemoteLog.category)
            return false
        }
        do {
            try relayStore?.save(config)
        } catch {
            AppLogger.info("保存中继配置失败：\(error.localizedDescription)", category: RemoteLog.category)
            return false
        }
        if relayConfig?.relayID != config.relayID { relayUpdates.reset() }
        relayConfig = config
        if let agent {
            agent.post(.relayConfigChanged(RemoteHostAgentJSON.encode(config)))
            return true
        }
        // 开着公网接入时立刻换到新中继上（设置页之外的入口——命令行——不会再去调 updateInternetAccess）。
        if relayLink != nil { updateInternetAccess(enabled: true, keepAwake: keepsAwakeForInternet) }
        return true
    }

    func clearRelayConfig() {
        relayStore?.clear()
        relayConfig = nil
        relayUpdates.reset()
        agent?.post(.relayConfigChanged(nil))
    }

    /// 远控进程写回来的中继配置（App 侧落盘，不再转回去）。
    func persistRelayConfigFromAgent(_ data: Data?) {
        if let data, let config = RemoteHostAgentJSON.decode(RemoteRelayConfig.self, from: data) {
            try? relayStore?.save(config)
            relayConfig = config
        } else {
            relayStore?.clear()
            relayConfig = nil
        }
    }

    /// App Nap 会把心跳拖到几分钟一次，中继就把这台 Mac 摘掉了。只有用户选了「保持唤醒」才阻止闲置睡眠。
    func updateInternetActivity(active: Bool, keepAwake: Bool) {
        if let internetActivity { ProcessInfo.processInfo.endActivity(internetActivity) }
        internetActivity = nil
        guard active else { return }
        let options: ProcessInfo.ActivityOptions = keepAwake ? .userInitiated : .userInitiatedAllowingIdleSystemSleep
        internetActivity = ProcessInfo.processInfo.beginActivity(options: options, reason: "uTerm 公网接入")
    }

    /// 公网接入的设置变了：断开不再允许的连接，把配置交给新勾选的设备。
    func internetAccessChanged() {
        for connection in connections.values {
            connection.enforceInternetPolicy()
            connection.sendRelayConfigIfAllowed()
        }
    }
}

/// 这个进程不注册中继的原因。
nonisolated enum RemoteRelayRegistrationBlock: String, Equatable, Sendable {
    /// 不在 /Applications 或 ~/Applications 里的开发构建（启动参数 `-RemoteRelayAllowDevBuild YES` 可放开）。
    case developmentBuild
    /// 跑测试的宿主进程。
    case testHost

    static func current(isTestHost: Bool, isInstalled: Bool, arguments: [String]) -> Self? {
        if isTestHost { return .testHost }
        if isInstalled || AppInstallLocation.allowsDevBuildRelay(arguments: arguments) { return nil }
        return .developmentBuild
    }
}
