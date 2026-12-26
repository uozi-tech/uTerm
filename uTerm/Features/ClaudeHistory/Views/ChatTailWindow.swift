import Foundation
import Observation

/// 聊天（Mac 侧栏的 Agent、终端窗口的 Agent、iOS 的 Agent、两端的控制台）一打开只把最近 `pageSize` 条消息交给文档，
/// 滚到离顶近时（或点「加载更早的消息」）经协调器已有的 `loadEarlier` 再往前接一页；接的时候核心把读者
/// 看着的字留在原处（同会话记录往前读一页）。整段拼成一份 Markdown、交给核心解析，挂载的主线程时间跟着条数涨
/// （2000 条控制台 258.9ms）；只交最近的一页就和条数无关了。
///
/// 一页按分量算，不按条数：卡片、附件是嵌进文档的 SwiftUI，打开时要逐个量高，一张抵几十条字（`weight`）。只按条数的话，
/// 最近四百条里一百多张卡片，每次点进去主线程都要卡零点几秒（2026-12-26 用户报）。
///
/// 窗口按第一条载入的消息的编号记：后面接上新消息、中间改了哪条都不动它；那一条没了（换了会话、手机上只同步最近一页、
/// 旧的从前面掉了）就回到最近的一页。跨消息选字在载入的范围里照旧。
@MainActor
@Observable
final class ChatTailWindow {
    /// 一页多大（一打开、每往前接一次都是这么多）：只有字的消息一条算 1。
    nonisolated static let pageSize = 400

    /// 往前接过、换过窗口（变了 → 读它的用处重新拼条目）。
    private(set) var generation = 0
    @ObservationIgnored private var firstID: String?
    @ObservationIgnored private var lastStart = 0

    init() {}

    /// 这一组消息里从第几条起交给文档。读它的地方跟着窗口变。
    func start<Message>(of messages: [Message], id: (Message) -> String, weight: (Message) -> Int = { _ in 1 }) -> Int {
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
        let start = Self.pageStart(before: messages.count, in: messages, weight: weight)
        firstID = id(messages[start])
        lastStart = start
        return start
    }

    /// 往前接一页。
    func loadEarlier<Message>(_ messages: [Message], id: (Message) -> String, weight: (Message) -> Int = { _ in 1 }) {
        let start = self.start(of: messages, id: id, weight: weight)
        guard start > 0 else { return }
        let earlier = Self.pageStart(before: start, in: messages, weight: weight)
        firstID = id(messages[earlier])
        lastStart = earlier
        generation += 1
    }

    /// `end` 之前的一页从哪条起。至少有一条。
    private static func pageStart<Message>(before end: Int, in messages: [Message], weight: (Message) -> Int) -> Int {
        var start = end, total = 0
        while start > 0 {
            total += weight(messages[start - 1])
            if total > pageSize, start < end { break }
            start -= 1
        }
        return start
    }

    /// 再往前接一页会接上哪些；到头了为空。
    func earlierPage<Message>(of messages: [Message], id: (Message) -> String, weight: (Message) -> Int = { _ in 1 }) -> Range<Int> {
        let start = self.start(of: messages, id: id, weight: weight)
        return Self.pageStart(before: start, in: messages, weight: weight)..<start
    }

    /// 把第 `index` 条（和它之后的）载进来（控制台：「待你处理 ↑」跳到一张还没载进来的卡片）。
    func include<Message>(_ index: Int, of messages: [Message], id: (Message) -> String, weight: (Message) -> Int = { _ in 1 }) {
        let start = self.start(of: messages, id: id, weight: weight)
        guard index < start, messages.indices.contains(index) else { return }
        firstID = id(messages[index])
        lastStart = index
        generation += 1
    }
}
