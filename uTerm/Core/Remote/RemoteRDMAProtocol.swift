import CoreGraphics
import Foundation

// MARK: - 雷电 RDMA 零编码数据面（P2，消息 75–78）

/// 单个 UC Queue Pair 的本地端点参数。
nonisolated struct RemoteRDMAQPEndpoint: Codable, Equatable, Sendable {
    var qpn: UInt32
    var psn: UInt32
    /// 对应 `IBV_MTU_*` 字节数（Apple 雷电 RDMA 固定 4096）。
    var mtu: Int = 4096
}

/// 通道 0（`rdmaOffer` = 75）：双方交换本地 RDMA 端口与 2-QP（QP0 控制 + QP1 像素条带）参数。
nonisolated struct RemoteRDMAOffer: Codable, Equatable, Sendable {
    var sessionID: UUID
    /// 本地 RDMA 设备名（如 `rdma_en2` / `rdma_en4`）。
    var deviceName: String
    var portNum: UInt8 = 1
    /// 16 字节 Thunderbolt Domain UUID（必须取 `GID[0]`），32 位小写十六进制字符串。
    var gidHex: String
    var gidIndex: UInt8 = 0
    /// QP0：固定 256 B 帧头 / 信用 / ACK / 探活通道。
    var controlQP: RemoteRDMAQPEndpoint
    /// QP1：固定 `stripBytes`（默认 1 MiB）零拷贝像素条带通道。
    var pixelQP: RemoteRDMAQPEndpoint
    /// 每条像素条带的固定长度（字节）。Apple 驱动要求 RX/TX 严格等长。
    var stripBytes: Int = RemoteRDMAGeometry.defaultStripBytes
    /// 本机端口支持的单 MR 最大注册字节数（Apple Silicon 实测 `0xfa0000` ≈ 15.6 MiB）。
    var maxMRBytes: UInt64 = RemoteRDMAGeometry.maxMRBytesSafe
    /// 本地端口协商速率（Gbps），仅用于日志与诊断展示。
    var linkGbps: Int? = nil
    /// QP2：大文件直传专用双向 UC Queue Pair（可选，老对端省略）。
    var bulkQP: RemoteRDMAQPEndpoint? = nil
    /// QP2 单块传输固定长度（默认 1 MiB）。
    var bulkChunkBytes: Int? = nil
    /// QP2 两个方向各一条道、credit 走 QP0（C 层 `RDMA_CAP_BULK_LANES`）。老版本没有这一位，两边的 QP2 说不到一起。
    var bulkLanes: Bool? = nil
    /// 全双工复用（`rdma-duplex-v1`）：反方向连接复用正向连接已连通的 3-QP 会话主 ID（零新建硬件 QP）。
    var reuseSessionID: UUID? = nil

    /// 能和本版本用 QP2 传文件。
    var supportsBulk: Bool { bulkQP != nil && bulkLanes == true }
}

/// 通道 0（`rdmaReady` = 76）：RDMA 建链与 QP0 往返探活结果。
nonisolated struct RemoteRDMAReady: Codable, Equatable, Sendable {
    var sessionID: UUID
    var accepted: Bool
    var reason: String? = nil
}

/// 通道 0（`rdmaWake` = 77）：从空闲态恢复出帧时唤醒接收端 RDMA 轮询线程。
nonisolated struct RemoteRDMAWake: Codable, Equatable, Sendable {
    var sessionID: UUID
    var channel: UInt32
}

/// 通道 0（`rdmaTeardown` = 78）：RDMA 链路出错或主动拆除，立即热回退至 HEVC。
nonisolated struct RemoteRDMATeardown: Codable, Equatable, Sendable {
    var sessionID: UUID
    var reason: String
}

/// 通道 0（`rdmaBulkRequest` = 79）：经雷电 RDMA QP2 协调单次大文件直传（下载 / 上传）。
nonisolated struct RemoteRDMABulkRequest: Codable, Equatable, Sendable {
    enum Direction: String, Codable, Sendable {
        /// 被控端读文件发往主控端（`mac get` / GUI 下载）。主控端发请求前已预挂好 QP2 接收缓冲。
        case download
        /// 主控端读本地文件发往被控端（`mac put` / GUI 上传）。分两阶段：`prepare` 预挂被控端接收缓冲，随后发数据并 `finish` 校验 SHA-256。
        case uploadPrepare
        case uploadFinish
        /// 主控端不传了（用户取消）：被控端叫停 `transferToken` 那个接收，主控端正在发的那头随之停下。
        case uploadCancel
    }

    var requestID: UUID
    var sessionID: UUID
    var direction: Direction
    var path: String
    var offset: UInt64
    var length: UInt64
    /// `uploadFinish` 时携带客户端算出的 SHA-256 十六进制串，由被控端交叉校验。
    var sha256: String? = nil
    /// 接收端预挂时发的传输令牌：`uploadFinish` / `uploadCancel` 时是 `uploadPrepare` 返回的那个，`download` 时是主控端自己的。
    var transferToken: UInt64? = nil
}

/// 通道 0（`rdmaBulkReply` = 80）：QP2 大文件直传就绪或完成回复。
nonisolated struct RemoteRDMABulkReply: Codable, Equatable, Sendable {
    var requestID: UUID
    var ok: Bool
    var bytesTransferred: UInt64 = 0
    var sha256: String? = nil
    var transferToken: UInt64? = nil
    var error: String? = nil
    /// true = 被控端的 QP2 坏了（或不支持），这条连接上别再试。没有这一位的失败只是这一次没走成（正忙、文件打不开），
    /// 主控端把这个文件改走 TCP，下一个照样先试 QP2。
    var laneBroken: Bool? = nil
}

/// XPC 与接收管线间传递的一帧 RDMA 零编码元数据。
nonisolated struct RemoteRDMAFrameMetadata: Codable, Equatable, Sendable {
    var channel: UInt32
    var slot: UInt32
    var sequence: UInt32
    var width: Int
    var height: Int
    var bytesPerRow: Int
    var pixelFormat: UInt32
    var totalBytes: Int
    var transferredBytes: Int
    var captureNanos: UInt64
    var rxMicros: UInt32
}

/// RDMA 像素条带切分、尾条带零拷贝回退与脏区掩码计算（发送端、接收端与单测共用真值）。
nonisolated enum RemoteRDMAGeometry {
    /// 单条像素条带固定 1 MiB：3 条并发流水线 = 3 MiB < Apple 驱动 4 MiB 硬件队列上限。
    static let defaultStripBytes = 1024 * 1024
    /// 安全单 MR 字节上限（15 MiB < Apple 驱动 `0xfa0000` = 16,384,000 B，留足行对齐余量）。
    static let maxMRBytesSafe: UInt64 = 15_728_640
    /// 多段分段 MR 零编码单帧字节上限（64 MiB = 64 条 1 MiB 条带，完整覆盖 4K/5K Retina 整屏 BGRA8）。
    static let maxFrameBytesMultiMR: UInt64 = 64 * 1024 * 1024
    /// 64-bit `dirtyStripMask` 最多表示 64 条条带（64 MiB）。
    static let maxStripCount = 64

    /// 给定宽高（BGRA8，每行按 64 B 对齐估）是否能放进多段 `IOSurface` MR 零编码直传（≤ 64 MiB，覆盖 5K 整屏）。
    static func supportsZeroCodec(width: Int, height: Int, bytesPerPixel: Int = 4,
                                  maxMRBytes: UInt64 = maxFrameBytesMultiMR) -> Bool {
        guard width > 0, height > 0, bytesPerPixel > 0 else { return false }
        let alignedRow = ((width * bytesPerPixel) + 63) & ~63
        let total = UInt64(alignedRow) * UInt64(height)
        return total > 0 && total <= maxMRBytes
    }

    /// 整帧需要多少条 `stripBytes` 条带覆盖（最小 1，上限 `maxStripCount`）。
    static func stripCount(totalBytes: Int, stripBytes: Int = defaultStripBytes) -> Int {
        guard totalBytes > 0, stripBytes > 0 else { return 0 }
        let raw = (totalBytes + stripBytes - 1) / stripBytes
        return min(maxStripCount, max(1, raw))
    }

    /// 第 `index` 条条带在 `IOSurface` 中的起始字节偏移。
    ///
    /// Apple 雷电 RDMA 驱动要求 `recv` 与 `send` 严格等长。当 `totalBytes >= stripBytes` 且不是整倍数时，
    /// 最后一条条带向前滑动至 `totalBytes - stripBytes`，从而所有条带均为严格 `stripBytes` 字节、零 staging 拷贝。
    /// 当 `totalBytes < stripBytes`（极小窗口）时，仅 1 条且偏移为 0，由底层自动使用 1 MiB staging 缓冲对齐。
    static func stripOffset(index: Int, totalBytes: Int, stripBytes: Int = defaultStripBytes) -> Int {
        guard index >= 0, totalBytes > 0, stripBytes > 0 else { return 0 }
        if totalBytes <= stripBytes { return 0 }
        return min(index * stripBytes, totalBytes - stripBytes)
    }

    /// 全选 `count` 条条带的位掩码。
    static func fullMask(stripCount: Int) -> UInt64 {
        let clamped = min(maxStripCount, max(0, stripCount))
        if clamped == 0 { return 0 }
        if clamped == maxStripCount { return UInt64.max }
        return (UInt64(1) << UInt64(clamped)) &- 1
    }

    /// 根据 ScreenCaptureKit 报出的 `dirtyRects`（像素坐标）计算涉及的条带位掩码。
    /// `dirtyRects == nil` 或包含整帧/不可信矩形时返回全量掩码。
    static func dirtyStripMask(dirtyRects: [CGRect]?, frameHeight: Int, bytesPerRow: Int,
                               totalBytes: Int, stripBytes: Int = defaultStripBytes) -> UInt64 {
        let count = stripCount(totalBytes: totalBytes, stripBytes: stripBytes)
        let full = fullMask(stripCount: count)
        guard count > 0 else { return 0 }
        guard let dirtyRects, !dirtyRects.isEmpty, frameHeight > 0, bytesPerRow > 0 else {
            return full
        }
        var mask: UInt64 = 0
        for rect in dirtyRects {
            guard rect.width > 0, rect.height > 0 else { continue }
            let minY = max(0, min(frameHeight - 1, Int(floor(rect.minY))))
            let maxY = max(minY, min(frameHeight - 1, Int(ceil(rect.maxY)) - 1))
            let startByte = minY * bytesPerRow
            let endByte = min(totalBytes - 1, (maxY + 1) * bytesPerRow - 1)
            guard startByte <= endByte else { continue }
            let firstStrip = min(count - 1, startByte / stripBytes)
            let lastStrip = min(count - 1, endByte / stripBytes)
            for strip in firstStrip...lastStrip {
                mask |= (UInt64(1) << UInt64(strip))
            }
            if mask == full { return full }
        }
        return mask == 0 ? full : mask
    }
}

/// 发送端的增量记账：画面在接收端几块表面（槽位）之间轮着写，每个槽位攒着自己没收到的脏条带，轮到它时一起发。
/// 接收端认的槽位号最大到 `RDMA_MAX_SLOT`（3），所以最多四个。
nonisolated struct RemoteRDMASlotTracker: Sendable {
    /// 独立窗口直接显示收画面的表面：一块正显示、一块等着上屏、一块在收。两块不够，每帧都会撞上正显示的那块，
    /// 接收端只好换备用表面、把没变的部分拷过去。
    static let defaultSlotCount = 3

    /// 每个槽位还没收到的脏条带。
    private var pending: [UInt64]
    private var nextSlot = 0
    private var lastShape: (width: Int, height: Int, bytesPerRow: Int, totalBytes: Int)?

    init(slotCount: Int = defaultSlotCount) {
        pending = Array(repeating: 0, count: max(1, slotCount))
    }

    mutating func reset() { self = Self(slotCount: pending.count) }

    /// 登记一帧的尺寸与本帧脏掩码，返回本次应写入的目标槽位及该槽位实际必须传输的条带掩码。
    mutating func nextSend(width: Int, height: Int, bytesPerRow: Int, totalBytes: Int,
                           dirtyMask: UInt64, stripBytes: Int = RemoteRDMAGeometry.defaultStripBytes) -> (slot: UInt32, mask: UInt64) {
        let full = RemoteRDMAGeometry.fullMask(stripCount: RemoteRDMAGeometry.stripCount(totalBytes: totalBytes, stripBytes: stripBytes))
        let shape = (width: width, height: height, bytesPerRow: bytesPerRow, totalBytes: totalBytes)
        let isNewShape = lastShape.map { $0 != shape } ?? true
        lastShape = shape
        let dirty = isNewShape || dirtyMask & full == 0 ? full : dirtyMask & full
        for index in pending.indices { pending[index] |= dirty }
        // 换了尺寸：旧尺寸留下的位可能超出新的条带数。
        if isNewShape { pending = pending.map { _ in full } }
        let slot = nextSlot
        nextSlot = (nextSlot + 1) % pending.count
        defer { pending[slot] = 0 }
        return (UInt32(slot), pending[slot])
    }
}
