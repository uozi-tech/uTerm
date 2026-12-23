import Foundation

// MARK: - 远控进程

/// App 侧到远控进程的一条连接（`RemoteHostAgentBridge`）。
@MainActor
protocol RemoteHostAgentLink: AnyObject {
    /// 发一个操作，不等结果。
    func post(_ command: RemoteHostAgentCommand)
    /// 发一个操作，等它的结果。远控进程不在时回 nil。
    func send(_ command: RemoteHostAgentCommand) async -> RemoteHostAgentCommandReply?
    /// 跨屏键鼠逐事件注入的入口：直接走 XPC，不包成 `RemoteHostAgentCommand`。没连着返回 nil。
    func screenBridgeRelaySink() -> (any RemoteScreenBridgeRelaySink)?
    /// 拖着窗口进来时逐帧挪指针的入口，任何线程上都能调。没连着返回 nil。
    func screenBridgeCursorSink() -> (@Sendable (RemoteScreenBridgeCursorStateUpdate) -> Void)?
}

extension RemoteHostAgentLink {
    func screenBridgeRelaySink() -> (any RemoteScreenBridgeRelaySink)? { nil }
    func screenBridgeCursorSink() -> (@Sendable (RemoteScreenBridgeCursorStateUpdate) -> Void)? { nil }
}

extension RemoteHostServer {
    /// 远控进程里：把此刻的状态打包给 App。
    func agentState() -> RemoteHostAgentState {
        var state = RemoteHostAgentState()
        switch status {
        case .stopped: state.status = .stopped
        case .listening: state.status = .listening
        case .failed(let message): state.status = .failed(message)
        }
        state.port = port
        state.customStatus = customStatus
        state.connectedDevices = connectedDevices
        state.connectedPeerIDs = connectedPeerIDs.sorted { $0.uuidString < $1.uuidString }
        state.pairingRequests = pairingRequests.map {
            .init(id: $0.id, deviceName: $0.deviceName, code: $0.code, deviceSymbol: $0.deviceSymbol)
        }
        state.pairingInvitation = pairingInvitation?.url.absoluteString
        state.desktopViewer = desktopViewer.map {
            .init(connection: $0.connection, channel: $0.channel, deviceName: $0.deviceName, canControl: $0.canControl,
                  isControlling: $0.isControlling, hasAudio: $0.hasAudio, isWatching: $0.isWatching ? true : nil)
        }
        state.agentViewers = agentViewers.map {
            .init(connection: $0.connection, channel: $0.channel, deviceName: $0.deviceName, agentName: $0.agentName,
                  canControl: $0.canControl)
        }
        state.relayState = relayLink.map { link in
            switch link.state {
            case .connecting: .connecting
            case .registered: .registered
            case .failed(let message): .failed(message)
            case .superseded: .superseded
            case .stopped: .stopped
            }
        }
        state.relayRunningVersion = relayUpdates.runningVersion
        let controllers = connectedControllers()
        state.controllers = controllers.map {
            .init(deviceID: $0.deviceID, name: $0.name, platform: $0.platform, sharesFiles: $0.sharesFiles, sessions: $0.sessions)
        }
        for controller in controllers {
            for session in controller.sessions { state.sessionControllers[session] = controller.deviceID }
        }
        return state
    }

    /// App 侧：照远控进程报来的状态显示。
    func applyAgentState(_ state: RemoteHostAgentState) {
        switch state.status {
        case .stopped: status = .stopped
        case .listening: status = .listening
        case .failed(let message): status = .failed(message)
        }
        port = state.port
        customStatus = state.customStatus
        if connectedDevices != state.connectedDevices { connectedDevices = state.connectedDevices }
        let peers = Set(state.connectedPeerIDs)
        if connectedPeerIDs != peers { connectedPeerIDs = peers }
        let requests = state.pairingRequests.map {
            PairingRequest(id: $0.id, deviceName: $0.deviceName, code: $0.code, deviceSymbol: $0.deviceSymbol ?? "iphone")
        }
        if pairingRequests != requests { pairingRequests = requests }
        let invitation = state.pairingInvitation.flatMap(RemotePairingInvitation.init(scanned:))
        if pairingInvitation != invitation { pairingInvitation = invitation }
        let viewer = state.desktopViewer.map {
            DesktopViewer(connection: $0.connection, channel: $0.channel, deviceName: $0.deviceName, canControl: $0.canControl,
                          isControlling: $0.isControlling, hasAudio: $0.hasAudio, isWatching: $0.isWatching == true)
        }
        if desktopViewer != viewer { desktopViewer = viewer }
        // 老的远控进程不报这一项（nil）：当作没有程序会话。
        let agents = (state.agentViewers ?? []).map {
            AgentViewer(connection: $0.connection, channel: $0.channel, deviceName: $0.deviceName, agentName: $0.agentName,
                        canControl: $0.canControl)
        }
        if agentViewers != agents { agentViewers = agents }
        let relay: RemoteRelayHostLink.State? = state.relayState.map {
            switch $0 {
            case .connecting: .connecting
            case .registered: .registered
            case .failed(let message): .failed(message)
            case .superseded: .superseded
            case .stopped: .stopped
            }
        }
        if mirroredRelayState != relay { mirroredRelayState = relay }
        if relayUpdates.runningVersion != state.relayRunningVersion, let version = state.relayRunningVersion {
            relayUpdates.noteRunning(version)
        }
        mirroredControllers = state.controllers.map {
            Controller(deviceID: $0.deviceID, name: $0.name, platform: $0.platform, sharesFiles: $0.sharesFiles,
                       sessions: $0.sessions)
        }
        mirroredSessionControllers = state.sessionControllers
        // 配对、改名、撤销都由远控进程写回到 App 的钥匙串，这里跟着读一遍。
        let peersNow = identity.trustedPeers()
        if trustedPeers != peersNow { trustedPeers = peersNow }
    }

    /// App 侧：远控进程写回的一条身份存储（配对、改名、撤销、中继证书）。
    func agentPersistedIdentity() {
        let peersNow = identity.trustedPeers()
        if trustedPeers != peersNow { trustedPeers = peersNow }
        // 远控进程担保了一台设备：它写回的记录在这里比对出来，App 发通知。
        refreshVouches(notify: true)
    }

    /// App 侧：远控进程断开了（宽限期之外、或进程没了），状态回到未开启，等桥接重连或退回进程内服务。
    func agentDisconnected() {
        status = .stopped
        connectedDevices = []
        connectedPeerIDs = []
        pairingRequests = []
        pairingInvitation = nil
        activeDesktopChannels.removeAll()
        desktopViewer = nil
        agentViewers = []
        mirroredRelayState = nil
        mirroredControllers = []
        mirroredSessionControllers = [:]
    }
}
