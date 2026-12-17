import CryptoKit
import Foundation

/// Provider 目标在 uTerm 里的主机编号：命令行的 `-H <UUID>`、终端标签、连接池都按它认。
///
/// 目标的 `id` 是不透明的字符串（协议第 4 节，同一个目标不变），这里把它和 Provider 的地址一起散列成一个 UUID：
/// - 用地址（`ProviderAccount.baseURL`）而不是账户的 UUID：账户移除后再添加会换一个新的 UUID，地址不变；
///   同一个地址同时只有一个账户（`ProviderDirectory.account(for:)`），所以地址足以区分账户。
///   不用账户名：那是 Provider 给的显示名，可能会改。
/// - 取 SHA-256 的前 16 字节，按 RFC 9562 的 UUIDv8 写版本位与变体位（附录 B.2 就是这种基于 SHA-256 的写法）。
///   版本位让它和 `ServerProfile` 的随机 UUID（v4）永远不会相同。
nonisolated enum ProviderHostID {
    /// 域分隔：换算法时换这一串，旧编号就不会和新编号混在一起。
    private static let domain = "uterm.provider-host.v1"

    static func make(base: String, targetID: String) -> UUID {
        var input = Data(domain.utf8)
        // 两段之间放一个 0 字节：地址与目标编号里都不会有，拼接不会有歧义。
        input.append(0)
        input.append(Data(base.utf8))
        input.append(0)
        input.append(Data(targetID.utf8))
        var bytes = Array(SHA256.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80   // 版本 8
        bytes[8] = (bytes[8] & 0x3F) | 0x80   // 变体 10xx
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
