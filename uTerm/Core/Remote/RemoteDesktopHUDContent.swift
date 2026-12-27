import Foundation

/// 远程桌面性能 HUD 上写什么（两端共用，Mac 的 `RemoteDesktopHUDView`、iOS 的 `RemoteDesktopHUD` 只管画）。
///
/// 读数取自 `RemoteDesktopStat.items`，这里分成三处：简单版的一行、完整版带曲线的三项、完整版下面的明细。
/// 同一个数只出现一次。
nonisolated struct RemoteDesktopHUDContent: Equatable, Sendable {
    /// 带 60 秒曲线的一项。
    struct Chart: Equatable, Identifiable, Sendable {
        var stat: RemoteDesktopStat
        /// 一秒一个点，长度总是 `RemoteDesktopPerformanceSample.maxHistoryCount`。
        var series: [Double]
        /// 陪衬的第二条线（延迟的 p95）。
        var secondary: [Double]?
        /// 纵轴的顶（底是 0）。
        var ceiling: Double

        var id: RemoteDesktopStat.Kind { stat.kind }
    }

    struct Row: Equatable, Identifiable, Sendable {
        var label: String
        var value: String
        var detail: String?
        var level = RemoteDesktopStat.Level.normal

        var id: String { label }
    }

    /// 简单版：延迟、帧率、码率。量不到画面延迟（老 Mac）时用网络往返顶上。
    var summary: [RemoteDesktopStat]
    /// 走的哪条路（「局域网 · UDP」「RDMA 无损 · 80G」；外部画面源是「局域网」「直连」「中继」「网关」）。
    var route: String?
    /// 画面规格（「2560×1440 · HEVC 4:4:4 · 60 Hz」）。
    var format: String
    var charts: [Chart]
    var rows: [Row]
    var spokenText: String

    init(items: [RemoteDesktopStat], video: RemoteDesktopReceiverStats.Snapshot,
         history: [RemoteDesktopPerformanceSample], info: RemoteDesktopInfo?,
         pathLabel: String?, isRDMA: Bool = false, rdmaLinkGbps: Int? = nil,
         systemStats: RemoteSystemStats? = nil) {
        func item(_ kind: RemoteDesktopStat.Kind) -> RemoteDesktopStat? { items.first { $0.kind == kind } }

        summary = [item(.latency) ?? item(.network), item(.frameRate), item(.bitrate)].compactMap(\.self)
        spokenText = RemoteDesktopStat.spokenText(items)
        route = if isRDMA {
            RemoteDesktopStat.rdmaBadgeText(linkGbps: rdmaLinkGbps)
        } else {
            pathLabel.map { info?.videoDatagrams == true ? "\($0) · UDP" : $0 }
        }
        format = Self.format(video: video, info: info, isRDMA: isRDMA)

        charts = []
        if let latency = item(.latency) {
            let p95 = history.map(\.latencyP95Millis)
            charts.append(Chart(stat: latency, series: Self.padded(history.map(\.latencyP50Millis)),
                                secondary: Self.padded(p95), ceiling: Self.ceiling(p95, atLeast: 50)))
        }
        if var frameRate = item(.frameRate) {
            let values = history.map(\.fps)
            if let peak = values.max() { frameRate.detail = Self.peakText(String(format: "%.0f", peak)) }
            charts.append(Chart(stat: frameRate, series: Self.padded(values),
                                ceiling: Self.ceiling(values, atLeast: Double(info?.frameRate ?? 60))))
        }
        if var bitrate = item(.bitrate) {
            let values = history.map(\.megabitsPerSecond)
            if let peak = values.max() {
                // 画面静止时当前值很小、最高值很大（16.8 Mbps 对 20.9 Gbps）：各选各的单位，所以最高值也带上单位。
                let text = RemoteDesktopStat.bitrateText(megabitsPerSecond: peak)
                bitrate.detail = Self.peakText("\(text.value) \(text.unit)")
            }
            charts.append(Chart(stat: bitrate, series: Self.padded(values), ceiling: Self.ceiling(values, atLeast: 10)))
        }

        rows = []
        if let network = item(.network) {
            rows.append(Row(label: network.label, value: "\(network.value) \(network.unit)", level: network.level))
        }
        if let decode = item(.decode) {
            rows.append(Row(label: isRDMA ? String(localized: "帧传输", comment: "远程桌面性能读数：经雷电直传一帧画面的耗时")
                                          : decode.label,
                            value: "\(decode.value) \(decode.unit)",
                            detail: String(format: "p95 %.1f", video.decodeP95Millis), level: decode.level))
        }
        if isRDMA, video.avgWireBytesPerFrame > 0 {
            let raw = video.avgRawBytesPerFrame
            rows.append(Row(label: String(localized: "每帧", comment: "远程桌面性能读数：平均一帧实际传了多少字节"),
                            value: Self.byteText(video.avgWireBytesPerFrame),
                            detail: raw > 0 ? String(localized: "原始 \(Self.byteText(raw))",
                                                     comment: "远程桌面性能读数：一帧压缩前的大小") : nil))
        }
        if let audio = item(.audio) {
            rows.append(Row(label: audio.label, value: "\(audio.value) \(audio.unit)", detail: audio.detail))
        }
        // 这几个是开流以来的累计数，不变色：丢过一帧就一直亮着黄，反而看不出现在有没有问题。
        rows.append(Row(label: String(localized: "丢帧"), value: String(video.lostFrames)))
        rows.append(Row(label: String(localized: "跳帧"), value: String(video.skippedFrames + video.presentSkippedFrames)))
        if video.decodeFailures > 0 {
            rows.append(Row(label: String(localized: "解码失败"), value: String(video.decodeFailures)))
        }
        if let sys = systemStats {
            if let cpu = sys.cpu {
                let pct = Int((min(1, max(0, cpu)) * 100).rounded())
                let detail = sys.load.map { String(format: "负载 %.2f", $0) }
                    ?? (sys.cores > 0 ? "\(sys.cores) 核" : nil)
                let level: RemoteDesktopStat.Level = cpu >= 0.9 ? .poor : (cpu >= 0.75 ? .warning : .normal)
                rows.append(Row(label: "CPU", value: "\(pct)%", detail: detail, level: level))
            }
            if let used = sys.memoryUsed, sys.memoryTotal > 0 {
                let frac = sys.memoryFraction ?? 0
                let level: RemoteDesktopStat.Level = frac >= 0.9 ? .poor : (frac >= 0.8 ? .warning : .normal)
                rows.append(Row(label: String(localized: "内存"),
                                value: Self.gigabyteText(used),
                                detail: "/ \(Self.gigabyteText(sys.memoryTotal))",
                                level: level))
            }
            if let avail = sys.diskAvailable, let total = sys.diskTotal, total > 0 {
                let used = total - min(avail, total)
                let frac = sys.diskUsedFraction ?? 0
                let level: RemoteDesktopStat.Level = frac >= 0.95 ? .poor : (frac >= 0.85 ? .warning : .normal)
                rows.append(Row(label: String(localized: "磁盘"),
                                value: Self.gigabyteText(used),
                                detail: "/ \(Self.gigabyteText(total))",
                                level: level))
            }
        }
    }

    private static func gigabyteText(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        if gb >= 100 { return String(format: "%.0f GB", gb) }
        return String(format: "%.1f GB", gb)
    }

    private static func format(video: RemoteDesktopReceiverStats.Snapshot, info: RemoteDesktopInfo?,
                               isRDMA: Bool) -> String {
        var parts: [String] = []
        let width = video.pixelWidth > 0 ? video.pixelWidth : info?.streamWidth ?? 0
        let height = video.pixelHeight > 0 ? video.pixelHeight : info?.streamHeight ?? 0
        if width > 0, height > 0 { parts.append("\(width)×\(height)") }
        if isRDMA {
            if let label = video.pixelFormatLabel { parts.append(label) }
        } else if let info {
            let codec = info.codec.rawValue.uppercased()
            parts.append(info.chroma444 == true ? "\(codec) 4:4:4" : codec)
        }
        if let frameRate = info?.frameRate, frameRate > 0 { parts.append("\(frameRate) Hz") }
        return parts.joined(separator: " · ")
    }

    private static func peakText(_ value: String) -> String {
        String(localized: "最高 \(value)", comment: "远程桌面性能读数：最近 60 秒里的最大值")
    }

    /// 时间轴总是 60 秒：刚连上时左边补 0，新的一秒从右边进来，曲线不拉伸。
    static func padded(_ values: [Double]) -> [Double] {
        let count = RemoteDesktopPerformanceSample.maxHistoryCount
        return Array(repeating: 0, count: max(0, count - values.count)) + values.suffix(count)
    }

    /// 纵轴的顶：至少 `floor`，读数很小时的抖动才不会被放大成满屏起伏。
    private static func ceiling(_ values: [Double], atLeast floor: Double) -> Double {
        max(floor, values.max() ?? 0)
    }

    static func byteText(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 { return String(format: "%.1f MB", Double(bytes) / (1024 * 1024)) }
        if bytes >= 1024 { return "\(bytes / 1024) KB" }
        return "\(bytes) B"
    }
}

extension RemoteDesktopSession {
    var hudContent: RemoteDesktopHUDContent {
        RemoteDesktopHUDContent(items: statItems, video: stats, history: performanceHistory, info: info,
                                pathLabel: isExternal ? externalPathLabel : client.path?.label,
                                isRDMA: isUsingRDMA, rdmaLinkGbps: client.rdmaLinkGbps,
                                systemStats: isExternal ? externalSystemStats : client.systemStats.latest)
    }
}

/// HUD 显示到什么程度（菜单里三选一）。
nonisolated enum RemoteDesktopHUDMode: CaseIterable, Identifiable, Sendable {
    case off, simple, full

    var id: Self { self }

    /// 开没开只管这一次（`shown`），简单还是完整记在偏好里（`expanded`）：关了再开还是上次那种。
    init(shown: Bool, expanded: Bool) { self = !shown ? .off : expanded ? .full : .simple }

    /// 换成这一种时两样各写什么；`expanded` 为 nil = 不动偏好。
    var stored: (shown: Bool, expanded: Bool?) { (self != .off, self == .off ? nil : self == .full) }

    var title: String {
        switch self {
        case .off: return String(localized: "不显示", comment: "远程桌面性能读数：不显示")
        case .simple: return String(localized: "简单", comment: "远程桌面性能读数：只显示一行")
        case .full: return String(localized: "完整", comment: "远程桌面性能读数：带曲线与明细")
        }
    }
}

/// HUD 拖到了画面的哪里：左上角在可移动范围里的比例（0 贴左 / 上边，1 贴右 / 下边）。
///
/// 存比例不存点数：窗口缩放、手机转屏、面板在一行与整块之间变大小时，贴着边的仍然贴着边，也不会跑到画面外。
/// 坐标是屏幕上的左右，不随界面方向翻转。
nonisolated struct RemoteDesktopHUDPosition: Equatable, Sendable, RawRepresentable {
    /// 离画面边缘至少这么远。
    static let margin: CGFloat = 6

    var x: Double
    var y: Double

    init(x: Double, y: Double) {
        self.x = min(1, max(0, x))
        self.y = min(1, max(0, y))
    }

    /// HUD 左上角放在 `origin` 对应的位置；超出画面的收回边上。
    init(origin: CGPoint, hud: CGSize, container: CGSize) {
        func fraction(_ value: CGFloat, _ length: CGFloat, _ room: CGFloat) -> Double {
            let range = room - length - 2 * Self.margin
            return range > 0 ? (value - Self.margin) / range : 0
        }
        self.init(x: fraction(origin.x, hud.width, container.width), y: fraction(origin.y, hud.height, container.height))
    }

    func origin(hud: CGSize, container: CGSize) -> CGPoint {
        func offset(_ fraction: Double, _ length: CGFloat, _ room: CGFloat) -> CGFloat {
            Self.margin + max(0, room - length - 2 * Self.margin) * fraction
        }
        return CGPoint(x: offset(x, hud.width, container.width), y: offset(y, hud.height, container.height))
    }

    init?(rawValue: String) {
        let parts = rawValue.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2, parts.allSatisfy(\.isFinite) else { return nil }
        self.init(x: parts[0], y: parts[1])
    }

    var rawValue: String { "\(x),\(y)" }
}
