import AgentKit
import SwiftData
import XCTest
@testable import uTerm

/// 跨主机总结还在等模型时点「信任并重试」：这次运行照样进执行日志，且只记一条。
/// 改前首轮那次收尾被 generation 作废、补跑那次又因「已收尾」不记，整次运行从日志里消失。
@MainActor
final class ParallelRunRecordingTests: XCTestCase {
    func testTrustAndRetryWhileSynthesisPendingStillRecordsOnce() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: QuickCommand.self, QuickCommandRun.self, configurations: config)
        let store = QuickCommandStore(context: container.mainContext)
        let cmd = store.create(name: "uptime", serverIDs: [], command: "uptime", aiAssisted: true)

        let host = ServerProfile()
        host.name = "a"; host.host = "a.example"; host.username = "root"; host.port = 22
        let challenge = HostKeyChallenge(host: "a.example", port: 22, kind: .unknown,
                                         newFingerprint: "SHA256:test", oldFingerprint: nil)
        let executor = RecordingFakeExecutor { pin in
            pin?.matches(challenge) == true ? RecordingFakeSession() : RecordingFakeSession(hostKey: challenge)
        }
        // 第一次模型请求（首轮收尾的跨主机总结）卡住，之后的请求立即给结论。
        let llm = GatedFirstCallLLMClient(reply: #"{"status":"ok","summary":"正常。"}"#)
        var doctor = ParallelAIDoctor(client: llm, model: "test",
                                      baseURL: URL(string: "https://example.invalid")!, apiKey: "k")
        doctor.retryDelay = { _ in .zero }

        let model = ParallelRunModel(commandID: cmd.id, commandName: "uptime", command: "uptime", intent: "",
                                     aiAssisted: true, targets: [host], doctor: doctor,
                                     approval: .safety(.readAuto), hostLabel: "macOS 原生 SSH 终端",
                                     store: store, container: container, executor: executor)
        model.start()
        try await waitUntil { model.states[0].hostKeyUntrusted && model.allDone }
        XCTAssertTrue(store.runs(for: cmd.id).isEmpty, "总结还没回来，还没记")

        model.trustAndRetry(serverID: host.id)
        try await waitUntil { !store.runs(for: cmd.id).isEmpty }

        // 放开首轮那次总结：它已作废，不能再记第二条。
        await llm.gate.open()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(store.runs(for: cmd.id).count, 1)
        XCTAssertEqual(store.runs(for: cmd.id).first?.results.map(\.ok), [true])
    }

    private func waitUntil(timeout: Duration = .seconds(4), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("等待超时") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

// MARK: - 假件

private struct RecordingFakeExecutor: ParallelCommandExecuting {
    let make: @MainActor (HostKeyApprovalPin?) -> RecordingFakeSession

    init(_ make: @escaping @MainActor (HostKeyApprovalPin?) -> RecordingFakeSession) { self.make = make }

    func makeSession(for profile: ServerProfile, approving pin: HostKeyApprovalPin?) async -> ParallelExecutionSession {
        make(pin)
    }
}

private nonisolated final class RecordingFakeSession: ParallelExecutionSession, @unchecked Sendable {
    private let lock = NSLock()
    private var challenge: HostKeyChallenge?

    init(hostKey: HostKeyChallenge? = nil) { self.challenge = hostKey }

    var setupErrorText: String? { nil }

    func run(_ command: String,
             onLines: @escaping @Sendable ([ParallelTermLine]) -> Void) async throws -> CommandResult {
        if lock.withLock({ challenge != nil }) { throw URLError(.secureConnectionFailed) }
        return CommandResult(output: "up 3 days", exitCode: 0)
    }

    func takeHostKeyChallenge() -> HostKeyChallenge? {
        lock.withLock {
            defer { challenge = nil }
            return challenge
        }
    }

    func close() async {}
}

/// 第一次 `stream` 等闸门放开才出结果，之后的每次立即回 `reply`。
private nonisolated final class GatedFirstCallLLMClient: LLMClient, @unchecked Sendable {
    let gate = RecordingGate()
    private let reply: String
    private let lock = NSLock()
    private var calls = 0

    init(reply: String) { self.reply = reply }

    func stream(messages: [ChatMessage], system: String,
                config: LLMRequestConfig) -> AsyncThrowingStream<LLMEvent, Error> {
        let isFirst = lock.withLock { () -> Bool in
            defer { calls += 1 }
            return calls == 0
        }
        let reply = reply
        let gate = gate
        return AsyncThrowingStream { continuation in
            let task = Task {
                if isFirst { await gate.wait() }
                continuation.yield(.text(reply))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private actor RecordingGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}
