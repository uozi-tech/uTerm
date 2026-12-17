import Foundation

/// 正在替人干活时别让系统压低本进程的优先级（App Nap）。
///
/// uTerm 不在前台时，macOS 会把它和它带的 `uTermShellAgent` 全部线程压到后台档（`ps` 里是 `4T`，只上节能核、限 I/O）。
/// 命令行传文件、融合模式（窗口在代理进程里）时 uTerm 恰好总在后台：2026-12-17 实测雷电 RDMA 同一份 4 GB，
/// C 核心 0.47 s，被压着的 App 要 1.5–4.8 s。持有期间照样允许 Mac 闲置睡眠；放掉对象即结束。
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
