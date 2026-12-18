import Foundation
import Observation

/// 聊天（Mac 侧栏的 Agent、终端窗口的 Agent、iOS 的 Agent、两端的控制台）一打开只把最近 `pageSize` 条消息交给文档，
/// 滚到离顶近时（或点「加载更早的消息」）经协调器已有的 `loadEarlier` / `reachedStart` 再往前接一页；接的时候核心把读者
/// 看着的字留在原处（同会话记录往前读一页）。整段拼成一份 Markdown、交给核心解析，挂载的主线程时间跟着条数涨
/// （2000 条控制台 258.9ms）；只交最近的一页就和条数无关了。
///
/// 窗口按第一条载入的消息的编号记：后面接上新消息、中间改了哪条都不动它；那一条没了（换了会话、手机上只同步最近一页、
/// 旧的从前面掉了）就回到最近的一页。跨消息选字在载入的范围里照旧。
@MainActor
@Observable
final class ChatTailWindow {
    /// 一页多少条消息（一打开、每往前接一次都是这么多）。
    nonisolated static let pageSize = 400

    /// 往前接过、换过窗口（变了 → 读它的用处重新拼条目）。
    private(set) var generation = 0
    @ObservationIgnored private var firstID: String?
    @ObservationIgnored private var lastStart = 0

    init() {}

    /// 这一组消息里从第几条起交给文档。读它的地方跟着窗口变。
    func start<Message>(of messages: [Message], id: (Message) -> String) -> Int {
        _ = generation
        guard !messages.isEmpty else {
            firstID = nil
            lastStart = 0
            return 0
        }
        if let firstID {
            if lastStart < messages.count, id(messages[lastStart]) == firstID { return lastStart }
            if let index = messages.firstIndex(where: { id($0) == firstID }) {
                lastStart = index
                return index
            }
        }
        let start = max(0, messages.count - Self.pageSize)
        firstID = id(messages[start])
        lastStart = start
        return start
    }

    /// 最近交给文档的窗口从第一条起（前面没有更早的了）。
    var reachedStart: Bool {
        _ = generation
        return lastStart == 0
    }

    /// 往前接一页。
    func loadEarlier<Message>(_ messages: [Message], id: (Message) -> String) {
        let start = self.start(of: messages, id: id)
        guard start > 0 else { return }
        let earlier = max(0, start - Self.pageSize)
        firstID = id(messages[earlier])
        lastStart = earlier
        generation += 1
    }

    /// 把第 `index` 条（和它之后的）载进来（控制台：「待你处理 ↑」跳到一张还没载进来的卡片）。
    func include<Message>(_ index: Int, of messages: [Message], id: (Message) -> String) {
        let start = self.start(of: messages, id: id)
        guard index < start, messages.indices.contains(index) else { return }
        firstID = id(messages[index])
        lastStart = index
        generation += 1
    }
}
