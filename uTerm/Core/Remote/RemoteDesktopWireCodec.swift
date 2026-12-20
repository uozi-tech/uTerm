import CoreGraphics
import CoreMedia
import Foundation

/// 一帧视频（`desktopFrame`）：
/// `[u8 标志][u8 编码][u32 序号][u64 Mac 采集时刻 ns][u16 宽][u16 高]`
/// + 带 `hasLTRToken` 时 `[u64 令牌]`，带 `hasRegion` 时 `[u16 x][u16 y][u16 宽][u16 高]`（各乘 65535）
/// + 关键帧时 `[u8 参数集个数]{[u16 长度][参数集]}`（H.264 = SPS/PPS，HEVC = VPS/SPS/PPS）
/// + AVCC 码流（每个 NAL 前 4 字节大端长度，即 VideoToolbox 直接吐出来的格式）。
nonisolated struct RemoteDesktopFrame: Equatable, Sendable {
    struct Flags: OptionSet, Sendable, Equatable {
        let rawValue: UInt8
        static let keyframe = Flags(rawValue: 1 << 0)
        /// 静止精修帧：画面没变，只是用更低的 QP 把同一画面重编一次。
        static let refine = Flags(rawValue: 1 << 1)
        /// 旁路精修帧（与 `refine`、`keyframe` 同时出现）：另一个编码会话编的高画质关键帧，不进主流的
        /// 参考链。手机用另一个解码器解、显示到下一帧主流画面为止；主流接着从自己的上一帧往下解。
        /// 只发给开流时声明了 `sidecarRefine` 的手机。
        static let sidecar = Flags(rawValue: 1 << 2)
        /// 只参考手机确认收到过的长期参考帧（LTR），前面丢了帧也解得开。不是关键帧，小得多。
        static let ltrRefresh = Flags(rawValue: 1 << 3)
        /// 带 `ltrToken`。
        static let hasLTRToken = Flags(rawValue: 1 << 4)
        /// 带 `region`：这一帧不是整块画面，只是其中一块（主控端放大后 Mac 按看得见的那块取的）。
        /// 只发给发过 `desktopRegion` 的主控端。
        static let hasRegion = Flags(rawValue: 1 << 5)
        /// 弱网降级主流帧：平均量化步长偏高（`QP >= 28`）或经 `RemoteStreamScale` 降过编码分辨率。
        /// 客户端据此跳过整帧锐化、并在放大视口下改走抗块效应柔和插值，避免把量化振铃与细小笔画二值化抹糊；
        /// 画面停稳后的 `.refine` 精修帧不带此标志，即刻恢复完整 `MetalFX + Vector-SDF` 矢量超分。
        static let lowQuality = Flags(rawValue: 1 << 6)
    }

    var flags: Flags
    var codec: RemoteVideoCodec
    var sequence: UInt32
    /// Mac 端的单调时钟（`DispatchTime.uptimeNanoseconds`），手机原样带回确认里，Mac 用自己的钟算往返。
    var captureNanos: UInt64
    var width: UInt16
    var height: UInt16
    var parameterSets: [Data]
    var data: Data
    /// 这一帧是长期参考帧：手机解出来后把它带回确认，Mac 才知道以后可以参考它。
    var ltrToken: UInt64? = nil
    /// 这一帧画的是哪一块（nil = 整块）。每帧各带各的，换区域的那一帧起就按新的摆，不会错位。
    var region: RemoteDesktopRegion? = nil

    var isKeyframe: Bool { flags.contains(.keyframe) }

    static let headerSize = 18

    func encoded() -> Data {
        var writer = RemoteByteWriter(capacity: Self.headerSize + data.count + parameterSets.reduce(1) { $0 + 2 + $1.count })
        writer.u8(flags.rawValue)
        writer.u8(codec.wireValue)
        writer.u32(sequence)
        writer.u64(captureNanos)
        writer.u16(width)
        writer.u16(height)
        if flags.contains(.hasLTRToken) { writer.u64(ltrToken ?? 0) }
        if flags.contains(.hasRegion), let region {
            for value in [region.x, region.y, region.width, region.height] {
                writer.u16(UInt16(clamping: Int((min(1, max(0, value)) * 65535).rounded())))
            }
        }
        if isKeyframe {
            writer.u8(UInt8(parameterSets.count))
            for set in parameterSets {
                writer.u16(UInt16(set.count))
                writer.bytes(set)
            }
        }
        writer.bytes(data)
        return writer.data
    }

    init(flags: Flags, codec: RemoteVideoCodec, sequence: UInt32, captureNanos: UInt64,
         width: UInt16, height: UInt16, parameterSets: [Data], data: Data, ltrToken: UInt64? = nil,
         region: RemoteDesktopRegion? = nil) {
        self.ltrToken = ltrToken
        self.region = region
        var flags = ltrToken == nil ? flags.subtracting(.hasLTRToken) : flags.union(.hasLTRToken)
        flags = region == nil ? flags.subtracting(.hasRegion) : flags.union(.hasRegion)
        self.flags = flags
        self.codec = codec
        self.sequence = sequence
        self.captureNanos = captureNanos
        self.width = width
        self.height = height
        self.parameterSets = parameterSets
        self.data = data
    }

    init(decoding payload: Data) throws {
        var reader = RemoteByteReader(payload)
        flags = Flags(rawValue: try reader.u8())
        guard let codec = RemoteVideoCodec(wireValue: try reader.u8()) else { throw RemoteProtocolError.malformedMessage }
        self.codec = codec
        sequence = try reader.u32()
        captureNanos = try reader.u64()
        width = try reader.u16()
        height = try reader.u16()
        if flags.contains(.hasLTRToken) { ltrToken = try reader.u64() }
        if flags.contains(.hasRegion) {
            let x = Double(try reader.u16()) / 65535, y = Double(try reader.u16()) / 65535
            let width = Double(try reader.u16()) / 65535, height = Double(try reader.u16()) / 65535
            region = RemoteDesktopRegion(x: x, y: y, width: width, height: height)
        }
        var sets: [Data] = []
        if flags.contains(.keyframe) {
            let count = Int(try reader.u8())
            for _ in 0..<count {
                sets.append(try reader.bytes(Int(try reader.u16())))
            }
            guard !sets.isEmpty else { throw RemoteProtocolError.malformedMessage }
        }
        parameterSets = sets
        data = reader.rest()
        guard !data.isEmpty else { throw RemoteProtocolError.malformedMessage }
    }
}

/// 手机 → Mac：一帧处理完了（`desktopAck`）。`[u32 序号][u64 采集时刻（原样带回）][u32 解码耗时 µs][u8 标志]`。
///
/// 手机收到的**每一帧**都要回，包括解码失败、等关键帧时跳过的帧——Mac 的在途计数靠它归零，
/// 少回一帧 Mac 就会少一个在途名额，回少了会把流卡死。
nonisolated struct RemoteDesktopAck: Equatable, Sendable {
    var sequence: UInt32
    var captureNanos: UInt64
    var decodeMicros: UInt32
    /// 这一帧没能解出来（手机随后会单独请求关键帧）。
    var failed: Bool = false
    /// 这一帧解出来了，且它是长期参考帧。
    var ltrToken: UInt64? = nil

    func encoded() -> Data {
        var writer = RemoteByteWriter(capacity: 25)
        writer.u32(sequence)
        writer.u64(captureNanos)
        writer.u32(decodeMicros)
        writer.u8((failed ? 1 : 0) | (ltrToken != nil ? 2 : 0))
        if let ltrToken { writer.u64(ltrToken) }
        return writer.data
    }

    init(sequence: UInt32, captureNanos: UInt64, decodeMicros: UInt32, failed: Bool = false, ltrToken: UInt64? = nil) {
        self.sequence = sequence
        self.captureNanos = captureNanos
        self.decodeMicros = decodeMicros
        self.failed = failed
        self.ltrToken = ltrToken
    }

    init(decoding payload: Data) throws {
        var reader = RemoteByteReader(payload)
        sequence = try reader.u32()
        captureNanos = try reader.u64()
        decodeMicros = try reader.u32()
        let flags = try reader.u8()
        failed = flags & 1 == 1
        if flags & 2 != 0 { ltrToken = try reader.u64() }
    }
}

/// 手机 → Mac（经伴随 / 直连 UDP `.desktopControl`）：低延迟回执与最新指针位置快道，避开内核 TCP 重传与延迟确认造成的 `p95` 长尾。
///
/// - `acks`：带最近 1–4 帧确认的滑动窗口，Wi-Fi 偶发丢 1–2 个 UDP 包也能在下一帧立即补齐；同时可靠通道仍保底发送，发送端按序号幂等去重。
/// - `pointerMove`：带单调输入序号与最近非移动屏障序号的最新指针位置；若可靠通道尚未落地前序按键/点击屏障则暂不抢跑以保拖拽因果顺序，屏障已满足时立即生效，迟到的旧 TCP `.move` 自动跳过不回跳。
nonisolated enum RemoteDesktopControlDatagram: Equatable, Sendable {
    static let maxAckBatch = 4
    static let maxDiscreteInputBatch = 3
    static let maxDiscreteInputPayloadBytes = 256
    static let maxDiscreteInputBatchBytes = 512

    /// 单条离散输入（按键 / 文本 / 点击 / 滚轮）：带单调输入序号与前序离散屏障序号，
    /// 保证经 UDP 快道送达时严格保序、绝不出现乱序打字（例如把 "ab" 打成 "ba"），同时由可靠通道兜底与幂等去重。
    struct FastDiscreteInput: Equatable, Sendable {
        var sequence: UInt32
        var barrierSequence: UInt32
        var payload: Data
    }

    case acks(channel: UInt32, [RemoteDesktopAck])
    case pointerMove(channel: UInt32, sequence: UInt32, barrierSequence: UInt32, x: Float, y: Float)
    case discreteInputs(channel: UInt32, [FastDiscreteInput])

    private enum Tag: UInt8 {
        case acks = 1
        case pointerMove = 2
        case discreteInputs = 3
    }

    func encoded() -> Data {
        switch self {
        case let .acks(channel, list):
            let clipped = Array(list.suffix(Self.maxAckBatch))
            var writer = RemoteByteWriter(capacity: 6 + clipped.count * 26)
            writer.u8(Tag.acks.rawValue)
            writer.u32(channel)
            writer.u8(UInt8(clipped.count))
            for ack in clipped {
                let bytes = ack.encoded()
                writer.u8(UInt8(bytes.count))
                writer.bytes(bytes)
            }
            return writer.data
        case let .pointerMove(channel, sequence, barrierSequence, x, y):
            var writer = RemoteByteWriter(capacity: 21)
            writer.u8(Tag.pointerMove.rawValue)
            writer.u32(channel)
            writer.u32(sequence)
            writer.u32(barrierSequence)
            writer.f32(x)
            writer.f32(y)
            return writer.data
        case let .discreteInputs(channel, list):
            let clipped = Array(list.suffix(Self.maxDiscreteInputBatch))
            var writer = RemoteByteWriter(capacity: 6 + clipped.count * 24)
            writer.u8(Tag.discreteInputs.rawValue)
            writer.u32(channel)
            writer.u8(UInt8(clipped.count))
            for item in clipped {
                writer.u32(item.sequence)
                writer.u32(item.barrierSequence)
                writer.u16(UInt16(clamping: item.payload.count))
                writer.bytes(item.payload)
            }
            return writer.data
        }
    }

    init(decoding payload: Data) throws {
        var reader = RemoteByteReader(payload)
        guard let tag = Tag(rawValue: try reader.u8()) else { throw RemoteProtocolError.malformedMessage }
        let channel = try reader.u32()
        switch tag {
        case .acks:
            let count = Int(try reader.u8())
            guard count > 0, count <= Self.maxAckBatch else { throw RemoteProtocolError.malformedMessage }
            var list: [RemoteDesktopAck] = []
            list.reserveCapacity(count)
            for _ in 0..<count {
                let len = Int(try reader.u8())
                let slice = try reader.bytes(len)
                list.append(try RemoteDesktopAck(decoding: slice))
            }
            self = .acks(channel: channel, list)
        case .pointerMove:
            let sequence = try reader.u32()
            let barrierSequence = try reader.u32()
            let x = try reader.f32()
            let y = try reader.f32()
            self = .pointerMove(channel: channel, sequence: sequence, barrierSequence: barrierSequence, x: x, y: y)
        case .discreteInputs:
            let count = Int(try reader.u8())
            guard count > 0, count <= Self.maxDiscreteInputBatch else { throw RemoteProtocolError.malformedMessage }
            var list: [FastDiscreteInput] = []
            list.reserveCapacity(count)
            var totalBytes = 0
            for _ in 0..<count {
                let sequence = try reader.u32()
                let barrierSequence = try reader.u32()
                let len = Int(try reader.u16())
                guard len > 0, len <= Self.maxDiscreteInputPayloadBytes else { throw RemoteProtocolError.malformedMessage }
                totalBytes += len
                guard totalBytes <= Self.maxDiscreteInputBatchBytes else { throw RemoteProtocolError.malformedMessage }
                let bytes = try reader.bytes(len)
                list.append(FastDiscreteInput(sequence: sequence, barrierSequence: barrierSequence, payload: bytes))
            }
            self = .discreteInputs(channel: channel, list)
        }
    }
}

/// 手机 → Mac：这些视频帧放弃了（`desktopVideoLost`）。`[u16 个数]{[u32 视频序号]}`。
nonisolated struct RemoteDesktopVideoLost: Equatable, Sendable {
    var videoSequences: [UInt32]

    func encoded() -> Data {
        let limited = videoSequences.prefix(1024)
        var writer = RemoteByteWriter(capacity: 2 + limited.count * 4)
        writer.u16(UInt16(limited.count))
        for sequence in limited { writer.u32(sequence) }
        return writer.data
    }

    init(videoSequences: [UInt32]) {
        self.videoSequences = videoSequences
    }

    init(decoding payload: Data) throws {
        var reader = RemoteByteReader(payload)
        let count = try reader.u16()
        var list: [UInt32] = []
        for _ in 0..<count { list.append(try reader.u32()) }
        videoSequences = list
    }
}

/// Mac → 手机：光标位置（`desktopCursor`）。`[f32 x][f32 y][u8 可见]`，显示器归一化坐标。
nonisolated struct RemoteDesktopCursor: Equatable, Sendable {
    var x: Float
    var y: Float
    var visible: Bool = true

    func encoded() -> Data {
        var writer = RemoteByteWriter(capacity: 9)
        writer.f32(x)
        writer.f32(y)
        writer.u8(visible ? 1 : 0)
        return writer.data
    }

    init(x: Float, y: Float, visible: Bool = true) {
        self.x = x
        self.y = y
        self.visible = visible
    }

    init(decoding payload: Data) throws {
        var reader = RemoteByteReader(payload)
        x = try reader.f32()
        y = try reader.f32()
        visible = try reader.u8() == 1
    }
}

/// 修饰键（自定义位，与平台无关；Mac 端翻成 `CGEventFlags`）。
nonisolated struct RemoteKeyModifiers: OptionSet, Sendable, Hashable {
    let rawValue: UInt32
    static let shift = RemoteKeyModifiers(rawValue: 1 << 0)
    static let control = RemoteKeyModifiers(rawValue: 1 << 1)
    static let option = RemoteKeyModifiers(rawValue: 1 << 2)
    static let command = RemoteKeyModifiers(rawValue: 1 << 3)
    static let capsLock = RemoteKeyModifiers(rawValue: 1 << 4)
    static let function = RemoteKeyModifiers(rawValue: 1 << 5)
}

nonisolated enum RemoteMouseButton: UInt8, Sendable {
    case left = 0
    case right = 1
    case other = 2
}

/// 滚动阶段，对应 macOS 触控板滚动的两段：手指在板上（`gesture`）与松手后的惯性（`momentum`）。
/// 带阶段的像素滚动在 Safari / Xcode 里才有「跟手 + 惯性」的手感。
nonisolated enum RemoteScrollPhase: UInt8, Sendable {
    /// 不带阶段的离散滚动（鼠标滚轮式）。
    case none = 0
    case began = 1
    case changed = 2
    case ended = 3
    case momentumBegan = 4
    case momentum = 5
    case momentumEnded = 6
}

/// 手机 → Mac：一次输入（`desktopInput`）。`[u8 类型]` + 各自的定长字段。
nonisolated enum RemoteDesktopInput: Equatable, Sendable {
    /// 老被控端只收像素滚动时，离散滚轮 1 行按多少像素写进前 10 字节兼容头。
    static let legacyLineScrollPixels: Float = 10

    /// 指针移到（归一化）位置。按着键时 Mac 端自动发成拖拽事件。
    case move(x: Float, y: Float)
    case button(RemoteMouseButton, down: Bool, clickCount: UInt8, x: Float, y: Float, modifiers: RemoteKeyModifiers)
    /// 滚动输入：
    /// - `precise == true`（触控板 / Magic Mouse / 平滑像素滚轮）：`dx`、`dy` 为像素（Mac 的点），与手指移动同向。
    /// - `precise == false`（传统离散滚轮鼠标）：`dx`、`dy` 为系统加速后的行数（含 `0.1` 等 16.16 定点小数刻度），
    ///   被控端按原生 `isContinuous = 0`（线单位）注入，保留 WebKit / Chromium 的 40px 行高与平滑惯性、AppKit 的 `verticalLineScroll` 与离散平滑动画、终端的多行步进。
    /// - `timestampNanos`：主控端源事件单调时间戳（纳秒）。被控端据此还原相邻事件真实时间差，避免跨进程 / 网络批处理冲掉 `NSScrollingAnimator` 脱手初速度与惯性。
    case scroll(dx: Float, dy: Float, phase: RemoteScrollPhase, precise: Bool = true, timestampNanos: UInt64? = nil)
    /// 一个物理键（macOS 虚拟键码）。
    case key(code: UInt16, down: Bool, modifiers: RemoteKeyModifiers)
    /// 一段已经上屏的文字（软键盘 / 输入法的结果），Mac 端按 Unicode 直接注入，绕开 Mac 的输入法。
    case text(String)

    private enum Tag: UInt8 {
        case move = 1, button = 2, scroll = 3, key = 4, text = 5
    }

    private enum ScrollFlags {
        static let lineUnits: UInt8 = 1 << 0
        static let hasTimestamp: UInt8 = 1 << 1
        static let hasExactLineDeltas: UInt8 = 1 << 2
    }

    func encoded() -> Data {
        var writer = RemoteByteWriter(capacity: 28)
        switch self {
        case .move(let x, let y):
            writer.u8(Tag.move.rawValue)
            writer.f32(x)
            writer.f32(y)
        case .button(let button, let down, let clicks, let x, let y, let modifiers):
            writer.u8(Tag.button.rawValue)
            writer.u8(button.rawValue)
            writer.u8(down ? 1 : 0)
            writer.u8(clicks)
            writer.f32(x)
            writer.f32(y)
            writer.u32(modifiers.rawValue)
        case .scroll(let dx, let dy, let phase, let precise, let timestampNanos):
            writer.u8(Tag.scroll.rawValue)
            // 前 10 字节保持旧版兼容：离散滚轮写 `行数 × 10` 像素供老被控端兜底，新被控端读尾部扩展还原精确行数与时间戳。
            let wireScale: Float = precise ? 1 : Self.legacyLineScrollPixels
            writer.f32(dx * wireScale)
            writer.f32(dy * wireScale)
            writer.u8(phase.rawValue)
            if !precise || timestampNanos != nil {
                var flags: UInt8 = 0
                if !precise {
                    flags |= ScrollFlags.lineUnits | ScrollFlags.hasExactLineDeltas
                }
                if timestampNanos != nil {
                    flags |= ScrollFlags.hasTimestamp
                }
                writer.u8(flags)
                if !precise {
                    writer.f32(dx)
                    writer.f32(dy)
                }
                if let timestampNanos {
                    writer.u64(timestampNanos)
                }
            }
        case .key(let code, let down, let modifiers):
            writer.u8(Tag.key.rawValue)
            writer.u16(code)
            writer.u8(down ? 1 : 0)
            writer.u32(modifiers.rawValue)
        case .text(let text):
            writer.u8(Tag.text.rawValue)
            writer.bytes(Data(text.utf8))
        }
        return writer.data
    }

    init(decoding payload: Data) throws {
        var reader = RemoteByteReader(payload)
        guard let tag = Tag(rawValue: try reader.u8()) else { throw RemoteProtocolError.malformedMessage }
        switch tag {
        case .move:
            self = .move(x: try reader.f32(), y: try reader.f32())
        case .button:
            guard let button = RemoteMouseButton(rawValue: try reader.u8()) else { throw RemoteProtocolError.malformedMessage }
            let down = try reader.u8() == 1
            let clicks = try reader.u8()
            self = .button(button, down: down, clickCount: clicks, x: try reader.f32(), y: try reader.f32(),
                           modifiers: RemoteKeyModifiers(rawValue: try reader.u32()))
        case .scroll:
            var dx = try reader.f32()
            var dy = try reader.f32()
            guard let phase = RemoteScrollPhase(rawValue: try reader.u8()) else { throw RemoteProtocolError.malformedMessage }
            var precise = true
            var timestampNanos: UInt64? = nil
            if reader.hasMore {
                let flags = try reader.u8()
                if flags & ScrollFlags.lineUnits != 0 {
                    precise = false
                    if flags & ScrollFlags.hasExactLineDeltas != 0 {
                        dx = try reader.f32()
                        dy = try reader.f32()
                    } else {
                        dx /= Self.legacyLineScrollPixels
                        dy /= Self.legacyLineScrollPixels
                    }
                }
                if flags & ScrollFlags.hasTimestamp != 0 {
                    timestampNanos = try reader.u64()
                }
            }
            self = .scroll(dx: dx, dy: dy, phase: phase, precise: precise, timestampNanos: timestampNanos)
        case .key:
            let code = try reader.u16()
            let down = try reader.u8() == 1
            self = .key(code: code, down: down, modifiers: RemoteKeyModifiers(rawValue: try reader.u32()))
        case .text:
            guard let text = String(data: reader.rest(), encoding: .utf8), !text.isEmpty else {
                throw RemoteProtocolError.malformedMessage
            }
            self = .text(text)
        }
    }
}

// MARK: - 字节读写

/// 大端定长字段的拼装。
nonisolated struct RemoteByteWriter {
    private(set) var data: Data

    init(capacity: Int) {
        data = Data(capacity: capacity)
    }

    mutating func u8(_ value: UInt8) { data.append(value) }

    mutating func u16(_ value: UInt16) {
        data.append(UInt8(value >> 8))
        data.append(UInt8(value & 0xFF))
    }

    mutating func u32(_ value: UInt32) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    mutating func u64(_ value: UInt64) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    mutating func f32(_ value: Float) { u32(value.bitPattern) }

    mutating func bytes(_ bytes: Data) { data.append(bytes) }
}

/// 大端定长字段的读取；越界抛 `malformedMessage`（对端发来的就是坏消息）。
nonisolated struct RemoteByteReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }

    private mutating func take(_ count: Int) throws -> Data.SubSequence {
        guard count >= 0, data.endIndex - offset >= count else { throw RemoteProtocolError.malformedMessage }
        defer { offset += count }
        return data[offset..<(offset + count)]
    }

    mutating func u8() throws -> UInt8 { try take(1).first! }

    mutating func u16() throws -> UInt16 {
        try take(2).reduce(0) { $0 << 8 | UInt16($1) }
    }

    mutating func u32() throws -> UInt32 {
        try take(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func u64() throws -> UInt64 {
        try take(8).reduce(0) { $0 << 8 | UInt64($1) }
    }

    mutating func f32() throws -> Float { Float(bitPattern: try u32()) }

    mutating func bytes(_ count: Int) throws -> Data { Data(try take(count)) }

    var hasMore: Bool { offset < data.endIndex }

    mutating func rest() -> Data {
        defer { offset = data.endIndex }
        return Data(data[offset...])
    }
}
