import Foundation

/// 内嵌的 Tolo 现在怎么样。
nonisolated struct ToloReport: Codable, Equatable, Sendable {
    /// nil = 没在跑。
    var pid: Int32?
    /// 作为后台项目单独起的；登记不成退回来的不是，强制退出 uTerm 会连它一起结束。
    var isDetached = false
    /// uTerm 更新过，它还是旧的那一份，手上没有会话在做时自己换。
    var isOutdated = false
    /// 网页地址、这一次运行的登录密钥、哪一份：可用之后才有。
    var address: String?
    var key: String?
    var version: String?
    /// 「登录项与扩展」里有它。
    var isInstalled = false
    /// 没在跑，但有定时任务或聊天渠道开着，用户也没有停过它。
    var startsByItself = false
    /// 用户在设置里停过，之后没再打开。
    var isStopped = false
}
