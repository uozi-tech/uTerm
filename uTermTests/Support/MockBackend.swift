import Foundation
@testable import uTerm

/// 可控的 `TerminalBackend` 测试替身。测试可注入输出、触发退出，
/// 并检查收到的写入与 resize。
actor MockBackend: TerminalBackend {
    nonisolated let outputItems: AsyncStream<TerminalOutputItem>
    nonisolated let exitStream: AsyncStream<Void>
    private let outputContinuation: AsyncStream<TerminalOutputItem>.Continuation
    private let exitContinuation: AsyncStream<Void>.Continuation

    private(set) var didConnect = false
    private(set) var writtenData: [Data] = []
    private(set) var resizes: [(cols: UInt16, rows: UInt16)] = []
    private(set) var didClose = false
    /// 若设置，`connect()` 抛此错误。
    var connectError: Error?
    /// 若设置，`connect()` 会先 await 此 continuation，由测试调用
    /// `releaseConnect()` 放行 —— 用于构造 connect 挂起期间的重入场景。
    private var connectGate: CheckedContinuation<Void, Never>?
    private var connectGateArmed = false

    init() {
        (outputItems, outputContinuation) = AsyncStream<TerminalOutputItem>.makeStream()
        (exitStream, exitContinuation) = AsyncStream<Void>.makeStream()
    }

    func connect() async throws {
        if connectGateArmed {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                connectGate = cont
            }
        }
        if let connectError { throw connectError }
        didConnect = true
    }

    /// 武装 connect 闸门：下一次 `connect()` 将挂起直到 `releaseConnect()`。
    func armConnectGate() { connectGateArmed = true }

    /// 放行被 `armConnectGate()` 挂起的 `connect()`。
    func releaseConnect() {
        connectGateArmed = false
        connectGate?.resume()
        connectGate = nil
    }
    func write(_ data: Data) async { writtenData.append(data) }
    func resize(cols: UInt16, rows: UInt16) async { resizes.append((cols, rows)) }
    func close() async { didClose = true; outputContinuation.finish() }

    // 测试驱动入口
    func emitOutput(_ data: Data) { outputContinuation.yield(.bytes(data)) }
    func emitExit() { exitContinuation.yield(()); exitContinuation.finish() }
    func setConnectError(_ error: Error) { connectError = error }

    // MARK: - 前台探测（关标签确认路径）

    var foregroundActivityResult: TerminalActivity = .unknown
    /// `foregroundActivity` 被问了几次（每次对应远端的一趟 `ps`）。
    private(set) var foregroundActivityCalls = 0
    func setForegroundActivity(_ activity: TerminalActivity) { foregroundActivityResult = activity }
    func foregroundActivity() async -> TerminalActivity {
        foregroundActivityCalls += 1
        return foregroundActivityResult
    }

    // MARK: - 存活探测（ConnectionWatchdog 路径）

    /// 探测返回值（默认 true=活）。判死时模拟真实后端的行为：强制收尾并
    /// 在 exitStream 产出元素（真实 SSHConnection 判死会关通道触发同样级联）。
    var aliveOnProbe = true
    private(set) var probeCount = 0
    func setAliveOnProbe(_ v: Bool) { aliveOnProbe = v }
    func verifyConnectionAlive() async -> Bool {
        probeCount += 1
        if !aliveOnProbe {
            emitExit()
        }
        return aliveOnProbe
    }
}
