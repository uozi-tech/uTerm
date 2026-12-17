import Foundation

/// 终端、文件、命令通道交给上层的错误。上层（终端的失败页、文件浏览器、命令行）按 `SSHFailureClassifying`
/// 分「重试也不会好」与「连接断了」，和 SSH 的错误走同一套判断。
nonisolated enum ProviderChannelError: LocalizedError, Equatable, Sendable, SSHFailureClassifying {
    /// 按协议的规则停下了，不自动再试。`detail` 是 Provider 给的补充文字。
    case stopped(ProviderStopReason, detail: String?)
    /// 打开或续会话的请求失败了。
    case request(ProviderError)
    /// 这个终端已经结束（或者断开即结束的终端断开了）。
    case terminalGone
    /// 同一个终端在别处接上了。
    case superseded
    /// 命令（`.exec`）或终端（`.terminal`）没能起来。
    case startFailed(ProviderChannelKind, detail: String?)
    /// 连接断了（命令跑到一半、或者还没说上话）。
    case disconnected
    /// 命令已经发出去、还没等到「起来了」连接就断了：命令也许已经执行了，不能再发一遍。
    case outcomeUnknown
    /// 这个目标没有命令通道。
    case execUnavailable
    /// 命令超过了协议允许的长度（第 12 节，1 MiB）。
    case commandTooLong

    var errorDescription: String? {
        switch self {
        case .stopped(.busy, _):
            // 画面那句说的是「观看」；这几种通道满的是同时开的路数（6.6）。
            return String(localized: "同时打开的连接数已达上限。")
        case .stopped(let reason, let detail):
            return Self.joined(ProviderCopy.stopped(reason), detail)
        case .request(let error):
            return ProviderCopy.error(error)
        case .terminalGone:
            return String(localized: "这个终端已经结束。")
        case .superseded:
            return String(localized: "这个终端已在别处打开。")
        case .startFailed(.terminal, let detail):
            return Self.joined(String(localized: "终端没能启动。"), detail)
        case .startFailed(_, let detail):
            return Self.joined(String(localized: "命令没能启动。"), detail)
        case .disconnected:
            return String(localized: "与目标的连接已断开。")
        case .outcomeUnknown:
            return String(localized: "命令发出后连接断开了，不确定它有没有执行。")
        case .execUnavailable:
            return String(localized: "这个目标不能执行命令。")
        case .commandTooLong:
            return String(localized: "命令太长。")
        }
    }

    private static func joined(_ text: String, _ detail: String?) -> String {
        guard let detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty else { return text }
        return String(localized: "\(text)（\(detail)）", comment: "错误说明（Provider 给的补充）")
    }

    var isPermanentConnectFailure: Bool {
        switch self {
        case .disconnected, .outcomeUnknown: return false
        case .request(let error): return !error.isTransient
        default: return true
        }
    }

    var transportFailureVerdict: Bool? {
        switch self {
        case .disconnected, .outcomeUnknown: return true
        case .request(.unreachable): return true
        default: return false
        }
    }

    /// 打开、续会话的请求失败：认识的停下原因（授权没了、目标没了、路数满了……）用它的文案，其余原样带着。
    static func from(_ error: ProviderError) -> ProviderChannelError {
        if let reason = ProviderScreenStream.stopReason(for: error), reason != .failed { return .stopped(reason, detail: nil) }
        return .request(error)
    }
}
