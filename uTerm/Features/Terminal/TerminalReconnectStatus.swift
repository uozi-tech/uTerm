import Foundation
import Observation

/// 自己重连的后端（`ReconnectingTerminalBackend`）现在怎样：断了正在重连、上一次为什么没连上、停下来等用户处理。
/// Mac 的终端窗格顶上那条提示读它（iOS 的 `MobileTerminalController` 自己记着同样的三样）。
@MainActor
@Observable
final class TerminalReconnectStatus {
    private(set) var isReconnecting = false
    /// 自动重连上一次没连上的原因（还会接着试）。
    private(set) var failure: String?
    /// 停下来等用户处理的原因（重试也不会自己好的那类）。nil = 没在等。
    private(set) var attention: String?

    @ObservationIgnored private var backend: (any ReconnectingTerminalBackend)?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    /// 跟着这个后端。不是自己重连的后端就什么都不显示。
    func observe(_ backend: any TerminalBackend) {
        stop()
        guard let backend = backend as? any ReconnectingTerminalBackend else { return }
        self.backend = backend
        tasks = [
            Task { [weak self] in
                for await value in backend.reconnecting { self?.isReconnecting = value }
                self?.isReconnecting = false
            },
            Task { [weak self] in
                for await value in backend.reconnectFailure { self?.failure = value }
                self?.failure = nil
            },
            Task { [weak self] in
                for await value in backend.attention { self?.attention = value }
                self?.attention = nil
            },
        ]
    }

    /// 用户处理完了：接着接回同一个终端。
    func retry() {
        guard let backend else { return }
        attention = nil
        Task { await backend.retryAfterAttention() }
    }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        backend = nil
        isReconnecting = false
        failure = nil
        attention = nil
    }
}
