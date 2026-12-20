import Foundation
import Observation

/// 主控端 → Mac：开始 / 停止推系统指标（92 号消息）。
nonisolated struct RemoteSystemStatsSubscribe: Codable, Equatable, Sendable {
    var enabled: Bool
}

/// Mac → 主控端：这台 Mac 此刻的系统指标（93 号消息），订阅期间每 `interval` 一份。读不到的项为 nil。
nonisolated struct RemoteSystemStats: Codable, Equatable, Sendable {
    static let interval: Duration = .seconds(2)
    /// CPU 曲线留几个点：约 2 分钟。
    static let historyLimit = 60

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
    /// 最近两分钟的 CPU 占用（含这一份），旧的在前。只有订阅后的第一份、或曲线从头来过时才带。
    var cpuHistory: [Double]?

    var memoryFraction: Double? { memoryUsed.flatMap { Self.fraction($0, of: memoryTotal) } }

    var diskUsedFraction: Double? {
        guard let diskAvailable, let diskTotal else { return nil }
        return Self.fraction(diskTotal - min(diskAvailable, diskTotal), of: diskTotal)
    }

    private static func fraction(_ part: UInt64, of total: UInt64) -> Double? {
        total > 0 ? min(1, Double(part) / Double(total)) : nil
    }
}

/// 主控端收到的一台 Mac 的系统指标。跟着 `RemoteMacClient` 走：关掉详情再打开，先显示上次的，连上后马上换成新的。
@MainActor
@Observable
final class RemoteSystemStatsFeed {
    private(set) var latest: RemoteSystemStats?
    /// CPU 占用，0…1，旧的在前。
    private(set) var cpuHistory: [Double] = []

    func receive(_ stats: RemoteSystemStats) {
        latest = stats
        cpuHistory = Array((stats.cpuHistory ?? cpuHistory + [stats.cpu].compactMap(\.self)).suffix(RemoteSystemStats.historyLimit))
    }
}
