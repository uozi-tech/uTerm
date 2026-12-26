import Foundation
@testable import uTerm

extension BotRuntime.Environment {
    /// 什么都不连的（缺省），或者接着假的 `agentd`。
    static func fake(host: AgentdHost? = nil, isAvailable: Bool = true, attachments: URL = FileManager.default.temporaryDirectory,
                     isOpenElsewhere: @escaping @MainActor () -> Bool = { false },
                     readFile: @escaping @MainActor (String) throws -> Data = { _ in throw CocoaError(.fileNoSuchFile) }) -> Self {
        .init(host: host ?? AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { throw AgentdWire.Failure.notReady }),
              isAvailable: { isAvailable }, use: { _ in isOpenElsewhere() ? .open(.init(pid: 1)) : .suspected(.init(pid: 1)) }, readFile: { try readFile($0) },
              attachments: { attachments.appending(path: $0.uuidString.lowercased(), directoryHint: .isDirectory) },
              occupiedPoll: .milliseconds(20))
    }
}
