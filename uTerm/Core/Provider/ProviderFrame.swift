import CoreGraphics
import Foundation

/// `framed-ws-v1` 的一条二进制消息（协议 6.2）：16 字节的头加负载，全部大端。
nonisolated struct ProviderFrameHeader: Equatable, Sendable {
    static let size = 16

    var type: UInt8
    var flags: UInt8
    /// 所属 `config` 的编号。
    var epoch: UInt16
    /// 画面帧的序号，从 1 起每帧加 1；非画面帧为 0。
    var seq: UInt32
    /// 这一帧取自什么时刻，服务端的墙上时钟，Unix 微秒。
    var captureMicros: UInt64

    var isKeyframe: Bool { flags & 1 != 0 }
}

nonisolated enum ProviderFrameError: Error, Equatable {
    case truncated
    case oversized
    case malformedPayload
    case unsupportedRecord
}

nonisolated struct ProviderStreamConfig: Decodable, Equatable, Sendable {
    struct Source: Decodable, Equatable, Sendable {
        var width: Double
        var height: Double
        var coordinateScale: Double?
    }

    var codec: String
    var codecString: String?
    /// base64 的 hvcC 或 avcC。参数集只在这里，码流里不带。
    var description: String?
    var codedWidth: Int
    var codedHeight: Int
    var source: Source?
    var maxFps: Double?
    var bitrateBps: Double?
    var window: Int?

    /// 目标自己的显示尺寸（点）。没有 `source` 时退回编码尺寸。
    var displaySize: CGSize {
        guard let source, source.width > 0, source.height > 0 else {
            return CGSize(width: codedWidth, height: codedHeight)
        }
        let scale = max(1, source.coordinateScale ?? 1)
        return CGSize(width: source.width / scale, height: source.height / scale)
    }
}

nonisolated struct ProviderStreamNotice: Decodable, Equatable, Sendable {
    var code: String?
    var message: String?
    var cause: String?
    var helperCode: String?
}

/// `framed-ws-v1` 的 5 号统计帧载荷：可选携带宿主/虚拟机系统指标，解析容错以兼容旧版 Provider。
nonisolated struct ProviderStreamStats: Decodable, Equatable, Sendable {
    var encodeMsP50: Double?
    var guestMsP50: Double?
    var system: RemoteSystemStats?

    private enum CodingKeys: String, CodingKey {
        case encodeMsP50, guestMsP50, system
    }

    init(encodeMsP50: Double? = nil, guestMsP50: Double? = nil, system: RemoteSystemStats? = nil) {
        self.encodeMsP50 = encodeMsP50
        self.guestMsP50 = guestMsP50
        self.system = system
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        encodeMsP50 = try? container.decodeIfPresent(Double.self, forKey: .encodeMsP50)
        guestMsP50 = try? container.decodeIfPresent(Double.self, forKey: .guestMsP50)
        system = (try? container.decodeIfPresent(RemoteSystemStats.self, forKey: .system)) ?? nil
    }
}

nonisolated enum ProviderFrame: Equatable, Sendable {
    /// 服务端认识的编码，`start.codecs` 的子集。
    case hello(codecs: [String])
    case config(epoch: UInt16, ProviderStreamConfig)
    case video(ProviderFrameHeader, Data)
    case jpeg(ProviderFrameHeader, Data)
    /// 每秒一次，诊断与系统指标用；旧版只带保活计数。
    case stats(ProviderStreamStats)
    case error(ProviderStreamNotice)
    case pong(id: Int, serverMicros: UInt64)
    /// 这个版本不认识的帧类型：忽略。
    case unknown(UInt8)

    private struct Hello: Decodable {
        var codecs: [String]?
    }

    private struct Pong: Decodable {
        var id: Int?
        var us: Double?
    }

    static func parse(_ data: Data) throws -> ProviderFrame {
        guard data.count >= ProviderFrameHeader.size else { throw ProviderFrameError.truncated }
        guard data.count <= ProviderProtocol.maxFrameBytes else { throw ProviderFrameError.oversized }
        var reader = RemoteByteReader(data)
        guard let type = try? reader.u8(), let flags = try? reader.u8(), let epoch = try? reader.u16(),
              let seq = try? reader.u32(), let capture = try? reader.u64() else { throw ProviderFrameError.truncated }
        let header = ProviderFrameHeader(type: type, flags: flags, epoch: epoch, seq: seq, captureMicros: capture)
        let payload = reader.rest()

        func json<T: Decodable>(_ type: T.Type) throws -> T {
            do {
                return try JSONDecoder().decode(type, from: payload)
            } catch {
                throw ProviderFrameError.malformedPayload
            }
        }

        switch type {
        case 1: return .hello(codecs: try json(Hello.self).codecs ?? [])
        case 2: return .config(epoch: epoch, try json(ProviderStreamConfig.self))
        case 3: return .video(header, payload)
        case 4: return .jpeg(header, payload)
        case 5: return .stats((try? JSONDecoder().decode(ProviderStreamStats.self, from: payload)) ?? ProviderStreamStats())
        case 6: return .error(try json(ProviderStreamNotice.self))
        case 7:
            let pong = try json(Pong.self)
            return .pong(id: pong.id ?? 0, serverMicros: UInt64(max(0, pong.us ?? 0)))
        default: return .unknown(type)
        }
    }
}

/// 从解码器配置记录（avcC / hvcC）里取出参数集，交给 `CMVideoFormatDescriptionCreateFrom…ParameterSets`。
nonisolated enum ProviderCodecRecord {
    static func parameterSets(codec: RemoteVideoCodec, record: Data) throws -> [Data] {
        var reader = RemoteByteReader(record)
        do {
            switch codec {
            case .h264: return try avc(&reader)
            case .hevc: return try hevc(&reader)
            }
        } catch let error as ProviderFrameError {
            throw error
        } catch {
            throw ProviderFrameError.truncated
        }
    }

    /// ISO/IEC 14496-15 的 `AVCDecoderConfigurationRecord`：版本、profile、兼容位、level、长度字节数，
    /// 然后是 SPS 与 PPS 两组。
    private static func avc(_ reader: inout RemoteByteReader) throws -> [Data] {
        guard try reader.u8() == 1 else { throw ProviderFrameError.unsupportedRecord }
        _ = try reader.bytes(3)
        try requireFourByteLengths(try reader.u8())
        var sets: [Data] = []
        let spsCount = Int(try reader.u8() & 0x1F)
        for _ in 0..<spsCount { sets.append(try reader.bytes(Int(try reader.u16()))) }
        let ppsCount = Int(try reader.u8())
        for _ in 0..<ppsCount { sets.append(try reader.bytes(Int(try reader.u16()))) }
        guard spsCount > 0, ppsCount > 0 else { throw ProviderFrameError.unsupportedRecord }
        return sets
    }

    /// `HEVCDecoderConfigurationRecord`：22 字节的定长部分，然后按 NAL 类型分组。只取 VPS(32) / SPS(33) / PPS(34)，
    /// 并按这个顺序排好；记录里可能还有 SEI 的组，格式描述不收。
    private static func hevc(_ reader: inout RemoteByteReader) throws -> [Data] {
        guard try reader.u8() == 1 else { throw ProviderFrameError.unsupportedRecord }
        _ = try reader.bytes(20)
        try requireFourByteLengths(try reader.u8())
        var byType: [UInt8: [Data]] = [:]
        for _ in 0..<Int(try reader.u8()) {
            let nalType = try reader.u8() & 0x3F
            for _ in 0..<Int(try reader.u16()) {
                byType[nalType, default: []].append(try reader.bytes(Int(try reader.u16())))
            }
        }
        let sets = [32, 33, 34].flatMap { byType[$0] ?? [] }
        guard byType[32] != nil, byType[33] != nil, byType[34] != nil else { throw ProviderFrameError.unsupportedRecord }
        return sets
    }

    /// 协议规定 NAL 前是 4 字节长度，解码器的格式描述也按 4 建。记录里写的不是 4 就别解：解出来只会是花屏。
    private static func requireFourByteLengths(_ byte: UInt8) throws {
        guard byte & 0x03 == 3 else { throw ProviderFrameError.unsupportedRecord }
    }
}

/// 一帧待解的画面，已经带上了所属 `config` 的参数集。
nonisolated struct ProviderVideoFrame: Equatable, Sendable {
    var codec: RemoteVideoCodec
    var epoch: UInt16
    var seq: UInt32
    var captureMicros: UInt64
    var isKeyframe: Bool
    var codedWidth: Int
    var codedHeight: Int
    var parameterSets: [Data]
    var data: Data

    /// 交给现有硬解器（`RemoteVideoDecoder`）的样子。
    var decodable: RemoteDesktopFrame {
        RemoteDesktopFrame(flags: isKeyframe ? [.keyframe] : [], codec: codec, sequence: seq,
                           captureNanos: captureMicros &* 1000, width: UInt16(clamping: codedWidth),
                           height: UInt16(clamping: codedHeight), parameterSets: isKeyframe ? parameterSets : [],
                           data: data)
    }
}
