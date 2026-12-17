import Foundation

/// `macs` / `mac …` 里的 Provider 目标：`kind` 为 `mac` 的目标也列在 `macs` 里（`role` 为 `provider`），能用 `--mac`
/// 指定。文件与命令经 `ControlProviderFiles`，输出与配对过的 Mac 一样；屏幕动作（`mac screen` / `click` / `type` …）
/// 这次不做，回一句清楚的「不支持」。
extension ControlHandler {

    /// Provider 列出的 Mac（有文件或命令通道的）。
    func providerMacs(_ deps: Dependencies) -> [ControlProviderHost] {
        providerHosts(deps).filter { $0.target.knownKind == .mac && ($0.has(.files) || $0.has(.exec)) }
    }

    func providerMacSnapshots(_ deps: Dependencies) async -> [ControlMacSnapshot] {
        let targets = providerMacs(deps)
        guard !targets.isEmpty else { return [] }
        let held = Set(await deps.pool.heldHostIDs())
        return targets.map { target in
            var snapshot = ControlMacSnapshot(id: target.id.uuidString, name: target.name, role: ControlMacRole.provider,
                                              onLocalNetwork: false, connected: held.contains(target.id),
                                              supportsFiles: target.has(.files))
            snapshot.provider = target.account.name
            return snapshot
        }
    }

    /// `--mac` 指的是不是 Provider 列出的一台 Mac。和配对过的 Mac、正连着本机的设备放在一起按名字解析
    /// （`HostResolver` 的三级匹配），所以混着两种时照样报歧义；指的是别的那两种时回 nil，交给原来那条路。
    func providerMac(_ needle: String?, session: UUID?, _ macs: any ControlRemoteMacs,
                     _ deps: Dependencies) throws(ControlFailure) -> ControlProviderHost? {
        let trimmed = (needle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ControlMacRole.currentController,
              !trimmed.hasPrefix(ControlMacRole.controllerPrefix) else { return nil }
        let targets = providerMacs(deps)
        guard !targets.isEmpty else { return nil }
        // 配对过的 Mac 与主控设备用只在这次解析里有效的编号（它们的 id 不一定是 UUID）。
        var labels: [UUID: String] = [:]
        var candidates: [HostResolver.Candidate] = []
        for other in macs.snapshots(session: session) where other.role != ControlMacRole.provider {
            let id = UUID(uuidString: other.id) ?? UUID()
            labels[id] = String(localized: "\(other.name)（\(other.id)）", comment: "设备名（设备 id），id 原样给命令行用")
            candidates.append(HostResolver.Candidate(id: id, name: other.name))
        }
        for target in targets {
            labels[target.id] = String(localized: "\(target.name)（\(target.id.uuidString)，Provider「\(target.account.name)」）",
                                       comment: "目标名（id，经哪个 Provider），id 原样给命令行用")
            candidates.append(HostResolver.Candidate(id: target.id, name: target.name))
        }
        switch HostResolver.resolve(trimmed, in: candidates) {
        case .matched(let id):
            return targets.first { $0.id == id }
        case .ambiguous(let matches):
            guard matches.contains(where: { match in targets.contains { $0.id == match.id } }) else { return nil }
            let list = matches.map { labels[$0.id] ?? $0.name }
                .joined(separator: String(localized: "；", comment: "并列的长条目之间的分隔符"))
            throw ControlFailure(code: .host_ambiguous,
                                 message: String(localized: "「\(trimmed)」匹配到 \(matches.count) 个：\(list)。改用括号里的 id 重试。"))
        case .notFound:
            return nil
        }
    }

    /// 一台 Provider 的 Mac 的文件通道。先过授权、可用与本机验证（同 `run` / `sftp`）。
    func providerMacSession(_ target: ControlProviderHost, _ deps: Dependencies) async throws(ControlFailure) -> ControlMacSession {
        let spec: HostConnectionSpec
        do {
            spec = try await connectionSpec(for: .provider(target), entry: .files, deps)
        } catch let error as ControlConnectError {
            throw ControlFailure(code: error.code, message: error.message(host: target.name))
        } catch {
            throw ControlFailure(code: .connect_failed, message: String(localized: "连接「\(target.name)」失败：\(FriendlyError.describe(error))"))
        }
        let files = ControlProviderFiles(spec: spec, pool: deps.pool, hasExec: target.has(.exec))
        let provider = RemoteMacFileProvider(send: { request, body, _ in try await files.perform(request, body: body) })
        return ControlMacSession(id: target.id.uuidString, name: target.name, role: ControlMacRole.provider, provider: provider)
    }

    /// Provider 的 Mac 上的屏幕动作：这次不做。
    func providerScreenUnsupported(_ target: ControlProviderHost) -> ControlFailure {
        ControlFailure(code: .invalid_request,
                       message: String(localized: "「\(target.name)」是 Provider「\(target.account.name)」列出的 Mac，命令行暂不支持对它截屏、点按、打字（mac screen / click / type …），只支持文件与命令。"))
    }
}
