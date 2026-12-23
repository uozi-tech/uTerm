import Foundation
@preconcurrency import Network

extension RemoteHostServer {
    // MARK: - 雷电 RDMA：本机只有一路，交给哪条连接

    /// 协商失败、通道被拆之后隔多久再试。次数用完就不再自己试，等端口重新连上（插线）或有新连接来。
    nonisolated static let rdmaRetryDelays: [Duration] = [.milliseconds(500), .seconds(2), .seconds(6), .seconds(15)]
    /// 网卡链路一变之后隔多久查端口：插上雷电线后端口要几秒才从 DOWN 变 ACTIVE。
    nonisolated static let rdmaPortCheckDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8)]
    /// 有连接等着用 RDMA、本机开着 RDMA 端口却没连上时的兜底复查（链路事件漏了也能恢复）：有人开着屏幕时勤一点。
    /// 没有这样的连接就不查。
    nonisolated static func rdmaSlowPortCheck(streaming: Bool) -> Duration { .seconds(streaming ? 10 : 60) }

    /// 一条连接想用 RDMA（刚认证通过，或要开桌面流）。规则：
    /// - 没人占着：给它；
    /// - 占着的是同一台设备的旧连接、且没在推流：让给新的（主控端重启后旧连接要等十几秒才判死，不等它）；
    /// - 要推流的连接可以接手空闲连接占着的；两条都在推流时谁也不抢，免得来回互踢。
    func requestRDMA(for connection: RemoteHostConnection, streaming: Bool) {
        guard isRunning, connection.canUseRDMA, !connection.holdsRDMA else { return }
        guard localRDMAPortActive != false else {
            ensureSlowRDMAPortCheck()
            return
        }
        if let holder = connections.values.first(where: { $0 !== connection && $0.holdsRDMA }) {
            let samePeer = holder.peerID != nil && holder.peerID == connection.peerID
            guard !holder.hasActiveDesktops, samePeer || streaming else { return }
            // 被动后台连接（如另一进程的系统监控 quiet 连接）不抢正在用的非 quiet 连接；若要推桌面流（streaming）则照常接手。
            if !streaming, connection.isQuiet, !holder.isQuiet { return }
            // 旧连接上有文件在传：现在让出就打断它。等传完（或旧连接断开）再交接。
            if holder.hasRDMABulkTransferInFlight {
                deferRDMAHandoff(to: connection, streaming: streaming, until: holder)
                return
            }
            holder.releaseRDMA(reason: samePeer ? "同一台设备的新连接接手" : "要推流的连接接手")
        }
        if pendingRDMAHandoff?.connection == connection.id { pendingRDMAHandoff = nil }
        connection.beginRDMANegotiation()
    }

    private func deferRDMAHandoff(to connection: RemoteHostConnection, streaming: Bool,
                                  until holder: RemoteHostConnection) {
        if let pending = pendingRDMAHandoff, pending.streaming, !streaming, connections[pending.connection] != nil {
            // 已经有要推流的连接在等：它优先。
        } else {
            pendingRDMAHandoff = (connection.id, streaming)
        }
        AppLogger.notice("雷电 RDMA：\(holder.peerName) 的连接上有文件在传，传完再交给 \(connection.peerName) 的新连接",
                         category: RemoteLog.category)
        guard rdmaBulkIdleWatch != holder.id else { return }
        rdmaBulkIdleWatch = holder.id
        let holderID = holder.id
        holder.notifyWhenRDMABulkIdle { [weak self] in
            guard let self, self.rdmaBulkIdleWatch == holderID else { return }
            self.rdmaBulkIdleWatch = nil
            self.resumePendingRDMAHandoff()
        }
    }

    /// 等着的传输结束了（或占着的连接断了）：按原来的请求再走一遍规则。
    func resumePendingRDMAHandoff() {
        guard let pending = pendingRDMAHandoff else { return }
        pendingRDMAHandoff = nil
        guard let connection = connections[pending.connection] else { return }
        requestRDMA(for: connection, streaming: pending.streaming || connection.hasActiveDesktops)
    }

    /// 没人占着本机那一路时挑一条合格的连接去协商：在推流的优先，其次最近认证的。
    /// 占着的连接断开、通道拆了要重试、端口刚连上时调。
    func rebalanceRDMA() {
        guard isRunning, localRDMAPortActive != false,
              !connections.values.contains(where: \.holdsRDMA) else { return }
        let pick = connections.values.filter(\.canUseRDMA).max { lower, higher in
            if lower.hasActiveDesktops != higher.hasActiveDesktops { return !lower.hasActiveDesktops }
            if lower.isQuiet != higher.isQuiet { return lower.isQuiet }
            return (lower.authorizedAt ?? .distantPast) < (higher.authorizedAt ?? .distantPast)
        }
        pick?.beginRDMANegotiation()
    }

    /// 连通够久才算稳定，之后再拆就重新给满重试次数。
    nonisolated static let rdmaStableDuration: Duration = .seconds(30)

    func rdmaDidActivate(_ connection: RemoteHostConnection) {
        rdmaRetryTask?.cancel()
        rdmaRetryTask = nil
        rdmaActivatedAt = .now
    }

    /// 某条连接的通道没了（拆除或协商失败）。可能是拔了线：先查一次端口；重试按退避排队，不当场重来。
    func rdmaDidEnd(_ connection: RemoteHostConnection) {
        if rdmaBulkIdleWatch == connection.id {
            // 等着传完的那条的通道没了（传输随之结束）：等着接手的那条现在就接。
            rdmaBulkIdleWatch = nil
            resumePendingRDMAHandoff()
        }
        if let activatedAt = rdmaActivatedAt, ContinuousClock.now - activatedAt >= Self.rdmaStableDuration {
            rdmaRetryAttempts = 0
        }
        rdmaActivatedAt = nil
        scheduleRDMAPortChecks(after: [.milliseconds(500)])
        // 让给了别的连接（或已经有连接在协商）：没什么可重试的，别白白用掉一次退避——不然之后真断时第一次就要等更久。
        guard !connections.values.contains(where: \.holdsRDMA) else { return }
        guard isRunning, rdmaRetryTask == nil, rdmaRetryAttempts < Self.rdmaRetryDelays.count else { return }
        let delay = Self.rdmaRetryDelays[rdmaRetryAttempts]
        rdmaRetryAttempts += 1
        rdmaRetryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.rdmaRetryTask = nil
            self.rebalanceRDMA()
        }
    }

    /// 桥接换到了另一个会话池（主程序交来端点）：在旧池里因为抢不到名额而攒下的失败不算数，马上重新协商。
    /// 正占着的那条在旧池里的会话随连接断开而没，它自己会报错、走 `rdmaDidEnd`。
    func rdmaSessionPoolChanged() {
        rdmaRetryTask?.cancel()
        rdmaRetryTask = nil
        rdmaRetryAttempts = 0
        rebalanceRDMA()
    }

    func startRDMAPortWatch() {
        stopRDMAPortWatch()
        guard rdmaBridge != nil else { return }
        // 在监视器自己的队列上调：标 @Sendable，别被推断成主线程隔离（运行时会断言崩溃）。
        rdmaLinkWatcher = makeRDMALinkWatcher { @Sendable [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.networkLinkChanged() }
            }
        }
        if rdmaLinkWatcher == nil {
            AppLogger.error("雷电 RDMA：听不到网卡链路变化，插拔线只能靠定时复查发现", category: RemoteLog.category)
        }
        scheduleRDMAPortChecks(after: [.zero])
    }

    private func networkLinkChanged() {
        rdmaLinkChanged = true
        scheduleRDMAPortChecks(after: Self.rdmaPortCheckDelays)
    }

    func stopRDMAPortWatch() {
        rdmaLinkWatcher = nil
        rdmaLinkChanged = false
        rdmaPortCheckGeneration &+= 1
        rdmaPortCheckTask?.cancel()
        rdmaPortCheckTask = nil
        rdmaRetryTask?.cancel()
        rdmaRetryTask = nil
        rdmaRetryAttempts = 0
        rdmaActivatedAt = nil
        pendingRDMAHandoff = nil
        rdmaBulkIdleWatch = nil
        localRDMAPortActive = nil
        localRDMAEnabled = false
        advertisedRDMAGbps = nil
    }

    /// 有连接等着用 RDMA、本机开着 RDMA 但端口没连上：按 `rdmaSlowPortCheck` 复查，直到连上或没人等。
    private var needsSlowRDMAPortCheck: Bool {
        isRunning && localRDMAEnabled && localRDMAPortActive != true && connections.values.contains(where: \.canUseRDMA)
    }

    private var slowRDMAPortCheckDelay: Duration {
        Self.rdmaSlowPortCheck(streaming: connections.values.contains { $0.canUseRDMA && $0.hasActiveDesktops })
    }

    private func ensureSlowRDMAPortCheck() {
        guard rdmaPortCheckTask == nil, needsSlowRDMAPortCheck else { return }
        scheduleRDMAPortChecks(after: [slowRDMAPortCheckDelay])
    }

    /// 按 `delays` 依次查本机 RDMA 端口；查完后只在 `needsSlowRDMAPortCheck` 时继续低频复查。新的一轮顶掉旧的。
    private func scheduleRDMAPortChecks(after delays: [Duration]) {
        guard isRunning, let bridge = rdmaBridge else { return }
        rdmaPortCheckTask?.cancel()
        rdmaPortCheckGeneration &+= 1
        let generation = rdmaPortCheckGeneration
        rdmaPortCheckTask = Task { [weak self] in
            var pending = delays
            while !Task.isCancelled {
                let delay: Duration
                if !pending.isEmpty {
                    delay = pending.removeFirst()
                } else if let self, self.needsSlowRDMAPortCheck {
                    delay = self.slowRDMAPortCheckDelay
                } else {
                    break
                }
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                let diagnostics = await bridge.rdmaDiagnostics()
                guard !Task.isCancelled, self?.rdmaPortCheckGeneration == generation else { return }
                self?.applyRDMADiagnostics(diagnostics)
            }
            guard let self, self.rdmaPortCheckGeneration == generation else { return }
            self.rdmaPortCheckTask = nil
        }
    }

    private func applyRDMADiagnostics(_ diagnostics: LocalRDMADiagnostics?) {
        // 查不到（辅助程序没起来）：维持原来的判断。
        guard isRunning, let diagnostics else { return }
        localRDMAEnabled = diagnostics.enabled
        let activePort = diagnostics.enabled ? diagnostics.activePorts.first : nil
        let wasActive = localRDMAPortActive
        localRDMAPortActive = activePort != nil
        let gbps = activePort.map { max(1, $0.linkGbps ?? 1) }
        if advertisedRDMAGbps != gbps {
            advertisedRDMAGbps = gbps
            if advertises, let listener {
                listener.service = NWListener.Service(name: localName, type: RemoteConstants.serviceType,
                                                      txtRecord: makeBonjourTXTRecord(rdmaGbps: gbps))
            }
        }
        if activePort != nil, wasActive != true || rdmaLinkChanged {
            rdmaLinkChanged = false
            // 端口刚连上（插线、第一次查到）：重试次数清零，空闲的连接也马上协商。
            AppLogger.notice("雷电 RDMA：本机端口已连上（\(gbps.map { String($0) } ?? "?") Gbps）", category: RemoteLog.category)
            rdmaRetryTask?.cancel()
            rdmaRetryTask = nil
            rdmaRetryAttempts = 0
            rebalanceRDMA()
        }
    }
}
