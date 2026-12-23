import Foundation
@preconcurrency import Network

/// `RemoteTransport` 的状态变化，含义与 `NWConnection.State` 中用得到的那几个一致。
nonisolated enum RemoteTransportEvent: Sendable {
    case ready
    /// 还没连上就走不通（对端不在、网络不可达）。连上之后的这个事件可以忽略。
    case waiting(Error)
    case failed(Error)
    case cancelled
}

/// `RemoteLink` 脚下的字节流：可靠、有序，局域网、中继、打洞各一个实现。
///
/// 所有方法都在 `start(queue:onEvent:)` 传入的队列上调用，回调也都在这条队列上发出。
///
/// `send` 的完成回调表示这段数据**已经被链路接走**，不能在进缓冲时就回调：`RemoteLink.canSendMore` 与
/// 终端输出的快照兜底都靠它感知链路跟不上。没有对端确认的传输（打洞）要等对端确认才回调。
nonisolated protocol RemoteTransport: AnyObject, Sendable {
    func start(queue: DispatchQueue, onEvent: @escaping @Sendable (RemoteTransportEvent) -> Void)
    func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void)
    /// 收下一段数据。`isComplete` = 对端已经发完，之后不会再有数据。
    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, _ isComplete: Bool, Error?) -> Void)
    /// 立刻关闭，丢弃还没发完的数据。之后不再发出事件。
    func cancel()
    /// 这条传输眼下走的网卡名（en0、pdp_ip0……）。不知道（打洞、测试替身）时为 nil。
    /// 网络变化时据此判断：它用的网卡没了，连接就不用再探，直接判死。
    var interfaceName: String? { get }
    /// 走的是有线（含雷电桥）。不知道时为 nil。
    var isWired: Bool? { get }
    /// 收到对端发来的、验过的东西（不经过 `receive` 的那些：直连的视频、纠错、链路报告数据报）时调用 `handler`。
    /// 开着屏幕时的存活判定靠它：拥塞时控制通道（KCP）按序交付会被一个要重传的分片堵上好几秒，数据报却一直在到，
    /// 不能因此把一条慢但活着的路判死。字节流传输没有这类数据，不用实现。
    ///
    /// `handler` 的参数是传输层量到的路径往返下限（秒；还没量到时为 nil）。它来自数据报的回执，不受控制通道排队影响，
    /// 比 ping 的往返更接近这条路本身。
    func onAuthenticatedActivity(_ handler: @escaping @Sendable (TimeInterval?) -> Void)
}

extension RemoteTransport {
    nonisolated var interfaceName: String? { nil }
    nonisolated var isWired: Bool? { nil }
    nonisolated func onAuthenticatedActivity(_ handler: @escaping @Sendable (TimeInterval?) -> Void) {}
}

/// 局域网路径：一条 `NWConnection`。
nonisolated final class RemoteNWTransport: RemoteTransport, @unchecked Sendable {
    private let connection: NWConnection

    init(connection: NWConnection) {
        self.connection = connection
    }

    func start(queue: DispatchQueue, onEvent: @escaping @Sendable (RemoteTransportEvent) -> Void) {
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: onEvent(.ready)
            case .waiting(let error): onEvent(.waiting(error))
            case .failed(let error): onEvent(.failed(error))
            case .cancelled: onEvent(.cancelled)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        connection.send(content: data, completion: .contentProcessed { completion($0) })
    }

    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, _ isComplete: Bool, Error?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, isComplete, error in
            completion(data, isComplete, error)
        }
    }

    func cancel() {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    var interfaceName: String? { connection.currentPath?.availableInterfaces.first?.name }
    var isWired: Bool? { connection.currentPath?.usesInterfaceType(.wiredEthernet) }

    /// 当前 TCP 连接的本机与对端 IP 地址（用于局域网伴随 UDP 绑定同一网卡与协议族）。
    var localAndRemoteEndpoints: (local: NWEndpoint, remote: NWEndpoint)? {
        guard let currentPath = connection.currentPath,
              let local = currentPath.localEndpoint,
              let remote = currentPath.remoteEndpoint else { return nil }
        return (local, remote)
    }
}
