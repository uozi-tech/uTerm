import Foundation

/// 正在替人干活时别让系统压低本进程的优先级（App Nap）。
///
/// uTerm 不在前台时，macOS 会把它和它带的 `uTermShellAgent` 全部线程压到后台档（`ps` 里是 `4T`，只上节能核、限 I/O）。
/// 命令行传文件、融合模式（窗口在代理进程里）时 uTerm 恰好总在后台。2026-12-17 真机：持有期间辅助程序的优先级从 4 回到 37。
/// 它不是 QP2 在 App 里比 C 核心慢的主因（见 `docs/remote-thunderbolt-rdma-plan.md` §5.4）。
/// 持有期间照样允许 Mac 闲置睡眠；放掉对象即结束。
nonisolated final class WorkActivity: @unchecked Sendable {
    #if os(macOS)
    private let token: any NSObjectProtocol
    #endif

    init(_ reason: String) {
        #if os(macOS)
        token = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: reason)
        #endif
    }

    deinit {
        #if os(macOS)
        ProcessInfo.processInfo.endActivity(token)
        #endif
    }
}
