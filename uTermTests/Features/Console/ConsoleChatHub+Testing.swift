import Foundation
@testable import uTerm

extension ConsoleChatHub {
    /// 照会话那一侧取事件：`cursor` 及之前的算交过去了，返回还排着的。
    func poll(cursor: Int64, waitSeconds: Double) async -> (events: [ConsoleEvent], cursor: Int64) {
        complete(pendingEvents.filter { $0.seq <= cursor })
        return (pendingEvents, pendingEvents.last?.seq ?? cursor)
    }
}
