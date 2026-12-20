import Foundation

// MARK: - 文件

extension RemoteMacClient {
    /// 这台 Mac 认得文件请求（老 Mac 收到 `fileRequest` 会断开整条连接）。
    var supportsFiles: Bool { macFeatures.contains(RemoteFeature.files) }

    /// 发一条文件请求，等应答。打包、压缩、解包都不在主线程上做。被控端回了错误就抛 `RemoteFileError`。
    nonisolated func performFile(_ request: RemoteFileRequest, body: Data = Data(),
                                 timeout: Duration? = nil) async throws -> (reply: RemoteFileReply, body: Data) {
        var request = request
        request.acceptsCompression = true
        let payload = RemoteFileCodec.packRequest(request, body: body, compress: true)
        let raw = try await sendFile(payload, id: request.id, timeout: timeout ?? RemoteFileTimeouts.limit(for: request))
        let (reply, data) = try RemoteFileCodec.unpackReply(raw)
        if let error = reply.error { throw error }
        return (reply, data)
    }

    private func sendFile(_ payload: Data, id: UUID, timeout: Duration) async throws -> Data {
        await connect()
        guard state == .connected, let link else {
            let reason: String
            if case .failed(let message) = state { reason = message } else { reason = String(localized: "没有连上 Mac") }
            throw RemoteFileError(.unreachable, reason)
        }
        guard supportsFiles else {
            throw RemoteFileError(.unsupported, String(localized: "Mac 上的 uTerm 版本太旧，不支持远程访问文件。请先更新。"))
        }
        return try await fileWaiters.exchange(payload, id: id, timeout: timeout, peer: "Mac") { payload in
            link.send(RemoteMessage(.fileRequest, channel: RemoteConstants.fileChannel, payload: payload))
        }
    }

    /// 被控的 Mac 反过来要读写本机的文件：只在用户给它共享了文件夹时放行，而且只放行那些文件夹里的。
    /// 主程序不解释内容，只为了过门禁和记日志看一眼头。
    func handleSharedFileRequest(_ payload: Data, link: RemoteLink) {
        let send: @Sendable (Data) -> Void = { reply in
            link.queue.async {
                link.sendOnQueue(RemoteMessage(.fileReply, channel: RemoteConstants.fileChannel, payload: reply),
                                 countsTowardBackpressure: false)
            }
        }
        func refuse(_ error: RemoteFileError) {
            send(RemoteFileCodec.packReply(.failure(RemoteFileCodec.requestID(of: payload) ?? UUID(), error), compress: false))
        }
        guard let access = fileSharing else {
            refuse(RemoteFileError(.unsupported, String(localized: "那台设备不提供文件")))
            return
        }
        guard let (request, _) = try? RemoteFileCodec.decode(RemoteFileRequest.self, from: payload) else {
            refuse(RemoteFileError(.invalid, String(localized: "请求解不开")))
            return
        }
        let scope = access.scope() ?? RemoteFileScope(roots: [])
        // 什么都没共享时，只有「问共享了什么」照常回（回一个空列表）。
        if scope.roots.isEmpty, request.op != .roots {
            refuse(RemoteFileError(.disabled, String(localized: "那台 Mac 未向这台 Mac 共享文件夹。请用户在那台 Mac 的「我的 Mac」页选中这台 Mac，添加共享文件夹。")))
            return
        }
        if request.op.isMutation, request.op != .write {
            AppLogger.info("远控：\(self.macName) 改共享文件夹里的东西 \(request.op.rawValue) \(request.path ?? "")",
                           category: RemoteLog.category)
        }
        Task.detached {
            send(await access.perform(payload, scope))
        }
    }
}
