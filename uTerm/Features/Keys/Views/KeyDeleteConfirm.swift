import Foundation

/// 删除密钥的确认说明，提示受影响主机数。
enum KeyDeleteCopy {
    static func message(hostCount: Int) -> String {
        if hostCount > 0 {
            return String(localized: "使用此密钥的 \(hostCount) 台主机将无法连接。此操作无法撤销。")
        }
        return String(localized: "此密钥未被任何主机使用。此操作无法撤销。")
    }
}
