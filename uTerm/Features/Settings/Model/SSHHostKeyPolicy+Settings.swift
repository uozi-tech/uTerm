import Foundation

extension SSHHostKeyPolicy {
    /// 设置页「主机密钥校验」随当前档位变化的说明（两端同一句）。
    var settingsHint: String {
        switch self {
        case .strict: return String(localized: "主机密钥未知或不匹配时拒绝连接。")
        case .ask:    return String(localized: "主机密钥未知或不匹配时询问。")
        case .none:   return String(localized: "不安全：不校验主机密钥，仅用于本地测试。")
        }
    }
}
