import Foundation

/// 同一个窗口的调大小、放回原处排成一队，一个做完再做下一个。
///
/// 两者都是几十到几百毫秒的辅助功能调用，各在各的线程上跑。停流后的放回已经开始、新的流又来调大小时，以前谁后落地
/// 算谁的：放回落在后面，窗口就停在原来的大尺寸上，再没人去调（2026-12-28 user 反馈「经常没有自动重新设置」）。
/// 跨连接共用一份，不同窗口互不等待。
@MainActor
final class RemoteWindowMoveQueue {
    private var last: [UInt32: (ticket: UInt64, task: Task<Void, Never>)] = [:]
    private var tickets: UInt64 = 0

    func run<Value: Sendable>(_ id: UInt32, _ work: @escaping @MainActor () async -> Value) async -> Value {
        let previous = last[id]?.task
        let task = Task { @MainActor in
            await previous?.value
            return await work()
        }
        tickets += 1
        let ticket = tickets
        last[id] = (ticket, Task { _ = await task.value })
        let value = await task.value
        if last[id]?.ticket == ticket { last[id] = nil }
        return value
    }
}
