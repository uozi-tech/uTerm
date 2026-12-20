import Foundation

/// 主控端 → Mac：开始 / 停止推系统指标（92 号消息）。
nonisolated struct RemoteSystemStatsSubscribe: Codable, Equatable, Sendable {
    var enabled: Bool
}

/// Mac → 主控端：这台 Mac 此刻的系统指标（93 号消息），订阅期间每 `interval` 一份。读不到的项为 nil。
nonisolated struct RemoteSystemStats: Codable, Equatable, Sendable {
    static let interval: Duration = .seconds(2)

    /// 全部核心合计的占用，0…1。
    var cpu: Double?
    var cores: Int
    /// 一分钟平均负载。
    var load: Double?
    /// 字节，口径同「活动监视器」的「已使用内存」。
    var memoryUsed: UInt64?
    var memoryTotal: UInt64
    /// 启动卷，字节。可用空间的口径同访达（含可清除的）。
    var diskAvailable: UInt64?
    var diskTotal: UInt64?
    /// 各物理网卡合计，字节每秒。
    var received: Double?
    var sent: Double?
    /// 开机到现在的秒数（含睡眠）。
    var uptime: Double

    var memoryFraction: Double? { memoryUsed.flatMap { Self.fraction($0, of: memoryTotal) } }

    var diskUsedFraction: Double? {
        guard let diskAvailable, let diskTotal else { return nil }
        return Self.fraction(diskTotal - min(diskAvailable, diskTotal), of: diskTotal)
    }

    private static func fraction(_ part: UInt64, of total: UInt64) -> Double? {
        total > 0 ? min(1, Double(part) / Double(total)) : nil
    }
}
