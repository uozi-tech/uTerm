import Foundation

/// 一次会话里能开的通道（协议 5.1 的 `want`、13.4 的 `channel`，取值一字不差）。
nonisolated enum ProviderChannelKind: String, Codable, CaseIterable, Sendable {
    case screen, input, terminal, files, exec
}

/// 通道此刻走哪条路（协议 13.6）。`gateway` 是 Provider 自己的 WebSocket 地址，其余是加密的链路。
nonisolated enum ProviderRoute: String, Sendable {
    case lan, direct, relay, gateway
}

/// 开通道的唯一入口。走链路还是网关、要不要先续凭据，都在实现里；怎么说通道里的话、断了要不要重连归调用方。
///
/// 通道的样子就是一条 WebSocket（`ProviderSocket`）：消息有边界、分文本与二进制、以关闭码结束。所以各通道的代码
/// 不知道、也不该知道自己走的是哪条路。
nonisolated protocol ProviderChannelOpener: Sendable {
    /// 被拒绝时抛 `ProviderSocketError.handshake(status:)`，打开 / 续会话失败抛 `ProviderError`。
    func open(_ kind: ProviderChannelKind) async throws -> any ProviderSocket
    /// 不管还剩多久都换一份凭据：连接到了最长寿命、或凭据被拒绝之后，重连之前调。
    func renewCredential() async throws
    /// 最近一次开出来的通道走的是哪条路；还没开过为 nil。
    func currentRoute() async -> ProviderRoute?
}
