import Foundation

/// Provider 相关的界面文字，两端共用。Provider 自己给的 `message` / `reason` 只作补充：
/// 认识的错误码用这里的翻译，文字跟着界面语言走，不跟着 Provider 的语言走。
nonisolated enum ProviderCopy {
    /// 添加时必须说清的一句（协议开头）：这条路不是端到端加密的。
    static var trustNotice: String {
        String(localized: "画面与输入对 Provider 的运营者可见。仅添加信任的 Provider。")
    }

    /// 协议文档（公开仓库里的那一份）：自己实现 Provider 的人照它写。
    static let protocolDocURL = URL(string: "https://github.com/uozi-tech/uTerm/blob/main/docs/provider-protocol-v1.md")!

    static func availability(_ availability: ProviderTarget.Availability) -> String {
        if availability.isReady { return String(localized: "可用", comment: "远程目标的状态") }
        switch availability.code {
        case "offline": return String(localized: "离线", comment: "远程目标的状态")
        case "not_ready": return String(localized: "未就绪", comment: "远程目标的状态")
        case "needs_attention": return String(localized: "需要管理员处理", comment: "远程目标的状态")
        default: return String(localized: "暂不可用", comment: "远程目标的状态")
        }
    }

    /// 列表里目标名下面那一行：状态，不可用时带上 Provider 给的原因。
    static func status(of entry: ProviderCatalogSnapshot.Entry, in snapshot: ProviderCatalogSnapshot) -> String {
        if entry.target.knownKind == nil { return needsNewerApp }
        let availability = snapshot.availability(of: entry)
        let text = Self.availability(availability)
        if availability.isReady {
            return entry.target.canControl ? text : String(localized: "只能观看", comment: "远程目标的权限")
        }
        guard let reason = availability.reason, !reason.isEmpty else { return text }
        return String(localized: "\(text)：\(reason)", comment: "状态：原因")
    }

    static var needsNewerApp: String { String(localized: "需要更新的 uTerm") }

    static func stopped(_ reason: ProviderStopReason) -> String {
        switch reason {
        case .needsAuthorization: return String(localized: "这台设备的授权已失效，请重新授权。")
        case .needsNewerApp: return String(localized: "这个目标需要更新的 uTerm。")
        case .targetGone: return String(localized: "目标已不存在，或你无权访问。")
        case .busy: return String(localized: "同时观看此目标的数量已达上限。")
        case .needsAdmin: return String(localized: "需要 Provider 管理员处理。")
        case .captureUnavailable: return String(localized: "暂时无法采集此目标的画面。")
        case .noCodec: return String(localized: "Provider 不支持这台设备可解码的视频格式。")
        case .credentialRejected: return String(localized: "连接凭据被拒绝。")
        case .failed: return String(localized: "连接失败。")
        }
    }

    static func error(_ error: Error) -> String {
        guard let error = error as? ProviderError else { return error.localizedDescription }
        switch error {
        case .unreachable(let detail): return String(localized: "无法连接 Provider：\(detail)")
        case .needsNewerApp: return needsNewerApp
        case .needsAuthorization: return stopped(.needsAuthorization)
        case .malformed: return String(localized: "Provider 的响应无效。")
        case .canceled: return String(localized: "已取消", comment: "操作被取消")
        case .rejected(let status, let code, let message, _):
            switch code {
            case "AUTHORIZATION_DENIED": return String(localized: "授权被拒绝。")
            case "AUTHORIZATION_EXPIRED": return String(localized: "授权码已过期，请重新发起。")
            case "RATE_LIMITED": return String(localized: "请求太频繁，请稍后再试。")
            case "SESSION_LIMIT_REACHED": return stopped(.busy)
            case "TARGET_UNAVAILABLE":
                return message.isEmpty ? String(localized: "目标暂不可用。") : String(localized: "目标暂不可用：\(message)")
            default:
                let detail = message.isEmpty ? code : message
                return detail.isEmpty
                    ? String(localized: "Provider 拒绝了请求（\(String(status))）。")
                    : String(localized: "Provider 拒绝了请求（\(String(status))）：\(detail)")
            }
        }
    }

    static func unlock(_ result: ProviderUnlockResult) -> String? {
        switch result.outcome {
        case "ok", "skipped": return nil
        case "no_account": return String(localized: "Provider 没有此目标的登录凭据，请手动输入密码。")
        default: return String(localized: "自动解锁失败，请手动输入密码。")
        }
    }

    /// 系统验证框上的说明：一句动宾短语。
    static func localConfirm(target: String) -> String {
        String(localized: "控制「\(target)」")
    }
}
