import Foundation

/// 列表顶上的「＋」：叫出选目录、选工具的地方（Mac 的起始页、手机的面板）。
struct AgentHistoryNewSession {
    let present: () -> Void
}

/// 要列表定位到哪个目录（展开那一组并滚过去）。每次请求换一个 `generation`，同一个目录再要一次也会再滚。
nonisolated struct AgentHistoryReveal: Equatable, Sendable {
    let directory: String
    let generation: Int
}
