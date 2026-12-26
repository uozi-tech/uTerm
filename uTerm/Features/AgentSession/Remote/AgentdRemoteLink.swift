import Foundation
import Observation

/// 设备这头（iPhone、控制别的 Mac 的 Mac）：那台 Mac 上的 `agentd`，经远控链路用（`RemoteAgentLink.swift`）。一台 Mac 一份。
///
/// 给 `AgentdHost` 的是一对本机 socket 的一头，另一头在这里搬：它写的交给 Mac，Mac 回的还原了写进去。所以会话、审批、任务、
/// 断线重连在设备上走的和 Mac 上是同一套代码。
@MainActor
@Observable
final class AgentdRemoteLink {
    enum Availability: Equatable {
        /// 还没问过。
        case unknown
        case available
        /// 那台 Mac 的 uTerm 旧，不认得这样用。
        case outdated
        /// 没带执行程序、没放行（带给人看的原因）。会话照旧在终端里。
        case unavailable(String)
    }

    private(set) var availability = Availability.unknown
    /// 那台 Mac 上在 Code 里跑过的会话：历史列表照样列出来。
    private(set) var listedSessions: Set<String> = []
    @ObservationIgnored private(set) var host: AgentdHost!
    /// 那台 Mac 认不认得（握手时定）；没连上为 nil。
    @ObservationIgnored private let isSupported: @MainActor () -> Bool?
    /// Mac 上的 SSH 主机；nil = 那台 Mac 自己。
    @ObservationIgnored private let server: UUID?
    @ObservationIgnored private let perform: @MainActor (RemoteAgentRequest) async throws -> RemoteAgentReply

    init(server: UUID? = nil, isSupported: @escaping @MainActor () -> Bool?, perform: @escaping @MainActor (RemoteAgentRequest) async throws -> RemoteAgentReply) {
        self.server = server
        self.isSupported = isSupported
        self.perform = perform
        host = AgentdHost(writers: AgentSessionWriters(), connect: { [weak self] in
            guard let self else { throw AgentdWire.Failure.disconnected }
            return try await self.open()
        })
        host.onNativeSession = { [weak self] in self?.listedSessions.insert($0) }
    }

    var isAvailable: Bool { availability == .available }

    /// 连上那台 Mac 之后叫：接上它的 `agentd`。认不得、用不了的记下原因，不反复试。
    func start() async {
        switch isSupported() {
        case nil: return
        case false?: availability = .outdated
        case true?: await host.start()
        }
    }

    private func open() async throws -> AgentdSocket {
        let link = UUID()
        let reply = try await perform(RemoteAgentRequest(action: .open, link: link, server: server))
        if let error = reply.error {
            if reply.isUnavailable == true { availability = .unavailable(error) }
            throw AgentdWire.Failure.rejected(code: "open", message: error)
        }
        listedSessions.formUnion(reply.listedSessions ?? [])
        availability = .available
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw AgentdWire.Failure.disconnected }
        let mine = AgentdSocket(FileHandle(fileDescriptor: pair[1], closeOnDealloc: true))
        // 两头谁先断，另一头跟着断；`AgentdHost` 自己会再开一条。
        Task { [perform] in
            var splitter = AgentdLineSplitter()
            do {
                while let chunk = await mine.read() {
                    let lines = try splitter.append(chunk)
                    guard !lines.isEmpty else { continue }
                    let reply = try await perform(RemoteAgentRequest(action: .send, link: link, lines: lines))
                    if reply.error != nil || reply.isClosed == true { break }
                }
            } catch {}
            mine.close()
            _ = try? await perform(RemoteAgentRequest(action: .close, link: link))
        }
        Task { [perform] in
            var expander = AgentdRelayExpander()
            do {
                while !mine.isClosedLocally {
                    let reply = try await perform(RemoteAgentRequest(action: .poll, link: link))
                    if reply.error != nil || reply.isClosed == true { break }
                    guard let stream = reply.stream else { continue }
                    let bytes = try (stream as NSData).decompressed(using: .zlib) as Data
                    for line in try expander.append(bytes) { mine.send(line) }
                }
            } catch {}
            mine.close()
        }
        return AgentdSocket(FileHandle(fileDescriptor: pair[0], closeOnDealloc: true))
    }
}

extension RemoteMacClient {
    /// 那台 Mac 上的 `agentd`。
    static func makeAgentLink(for client: RemoteMacClient, server: UUID? = nil) -> AgentdRemoteLink {
        AgentdRemoteLink(server: server, isSupported: { [weak client] in
            guard let client, client.state == .connected else { return nil }
            return server == nil ? client.supportsAgentSessions : client.supportsAgentServers
        }, perform: { [weak client] request in
            guard let client else { throw RemoteProtocolError.closed }
            return try await client.performAgentRequest(request)
        })
    }
}

extension AgentHistoryAccess {
    /// 经一台配对的 Mac 读它的 SSH 主机上的记录：手机自己连不上那台主机时用。
    static func server(_ server: UUID, through client: RemoteMacClient) -> Connect {
        { _ in
            await client.connect()
            guard client.state == .connected else { throw Failure(message: client.connectionProblem) }
            guard client.supportsAgentServers else {
                throw Failure(message: String(localized: "这台 Mac 上的 uTerm 版本较旧，不能经它连接主机。更新后再试。", comment: "手机：经 Mac 用 SSH 主机上的 Code"))
            }
            let provider = RemoteMacFileProvider(send: { request, body, _ in
                let reply = try await client.performAgentRequest(RemoteAgentRequest(action: .file, link: UUID(), lines: [body], server: server,
                                                                                    file: try JSONEncoder().encode(request)))
                if let error = reply.error { throw RemoteFileError(.failed, error) }
                guard let data = reply.file, let result = try? JSONDecoder().decode(RemoteFileReply.self, from: data) else {
                    throw AgentdWire.Failure.malformed
                }
                if let error = result.error { throw error }
                return (result, reply.stream ?? Data())
            }, isServer: true)
            // 连得上那台主机才算开成。
            _ = try await provider.realPath(".")
            return provider
        }
    }
}
