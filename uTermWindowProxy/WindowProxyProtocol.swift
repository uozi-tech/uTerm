import Darwin
import Foundation

/// `uTerm` 主进程与阶段 3 独立 Dock / ⌘Tab 代理进程（`uTermWindowProxy.app`）之间的本地匿名 `socketpair`（fd 3）帧协议：
/// 帧格式：`[kind: UInt8][reserved: 3B][length: UInt32 LE][payload: length B]`。
/// - RDMA 零拷贝像素仅传 20 字节定长头（`IOSurfaceID` + 像素规格），代理进程通过 `IOSurfaceLookup` 零拷贝直扫；
/// - 键鼠 / 菜单栏 / 几何变更走紧凑 JSON，延迟 < 20 µs。
nonisolated enum WindowProxyWire {
    enum Kind: UInt8, Sendable {
        // uTerm -> Proxy
        case metadata = 0x01
        case frameSurface = 0x02
        case frameBGRA = 0x03
        case menuSnapshot = 0x04
        case cursorImage = 0x05
        case geometry = 0x06
        case close = 0x07

        // Proxy -> uTerm
        case input = 0x11
        case refit = 0x12
        case menuRequest = 0x13
        case menuInvoke = 0x14
        case windowClosed = 0x15
        case bringBackToUTerm = 0x16
        case pasteTrigger = 0x17
        case focusChanged = 0x18
    }

    static let headerBytes = 8
    static let maxPayloadBytes = 64 * 1024 * 1024

    struct Metadata: Codable, Equatable, Sendable {
        var appName: String
        var macName: String
        var windowTitle: String
        var displayWidth: Double
        var displayHeight: Double
        var iconPNG: Data?
        var isRDMA: Bool
        var rdmaLinkGbps: Int?
        var canControl: Bool
    }

    struct Geometry: Codable, Equatable, Sendable {
        var displayWidth: Double
        var displayHeight: Double
    }

    struct Cursor: Codable, Equatable, Sendable {
        var png: Data
        var width: Double
        var height: Double
        var hotX: Double
        var hotY: Double
    }

    struct MenuItemDTO: Codable, Equatable, Sendable {
        var title: String
        var path: [Int]
        var enabled: Bool = true
        var isSeparator: Bool = false
        var checked: Bool = false
        var keyEquivalent: String? = nil
        var modifiers: UInt32 = 0
        var hasSubmenu: Bool = false
        var children: [MenuItemDTO]? = nil
    }

    struct MenuSnapshotDTO: Codable, Equatable, Sendable {
        var appName: String
        var path: [Int]? = nil
        var items: [MenuItemDTO]
    }

    struct MenuRequestDTO: Codable, Equatable, Sendable {
        var path: [Int]? = nil
    }

    struct MenuInvokeDTO: Codable, Equatable, Sendable {
        var path: [Int]
        var expectedTitle: String
    }

    struct FocusDTO: Codable, Equatable, Sendable {
        var isKey: Bool
    }

    /// 跨进程零拷贝 `IOSurface` 通知（定长 20 字节小端二进制，零 JSON 开销）。
    struct SurfaceFrameHeader: Equatable, Sendable {
        var surfaceID: UInt32
        var width: UInt32
        var height: UInt32
        var pixelFormat: UInt32
        var generation: UInt32

        static let byteCount = 20

        func encode() -> Data {
            var data = Data(capacity: Self.byteCount)
            var s = surfaceID.littleEndian
            var w = width.littleEndian
            var h = height.littleEndian
            var f = pixelFormat.littleEndian
            var g = generation.littleEndian
            withUnsafeBytes(of: &s) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &w) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &h) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &f) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &g) { data.append(contentsOf: $0) }
            return data
        }

        static func decode(_ data: Data) -> SurfaceFrameHeader? {
            guard data.count >= Self.byteCount else { return nil }
            func u32(_ off: Int) -> UInt32 {
                data.withUnsafeBytes { raw in
                    var v: UInt32 = 0
                    memcpy(&v, raw.baseAddress!.advanced(by: off), 4)
                    return UInt32(littleEndian: v)
                }
            }
            return SurfaceFrameHeader(surfaceID: u32(0), width: u32(4), height: u32(8),
                                      pixelFormat: u32(12), generation: u32(16))
        }
    }

    /// 非全局 IOSurface（如 HEVC 软回退）时的 BGRA 原始像素兜底头（12 字节 + 紧跟 BGRA 像素）。
    struct BGRAFrameHeader: Equatable, Sendable {
        var width: UInt32
        var height: UInt32
        var bytesPerRow: UInt32
        static let byteCount = 12

        func encode(pixels: UnsafeRawBufferPointer) -> Data {
            var data = Data(capacity: Self.byteCount + pixels.count)
            var w = width.littleEndian
            var h = height.littleEndian
            var b = bytesPerRow.littleEndian
            withUnsafeBytes(of: &w) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &h) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &b) { data.append(contentsOf: $0) }
            if let base = pixels.baseAddress, pixels.count > 0 {
                data.append(base.assumingMemoryBound(to: UInt8.self), count: pixels.count)
            }
            return data
        }

        static func decode(_ data: Data) -> (BGRAFrameHeader, Data)? {
            guard data.count >= Self.byteCount else { return nil }
            func u32(_ off: Int) -> UInt32 {
                data.withUnsafeBytes { raw in
                    var v: UInt32 = 0
                    memcpy(&v, raw.baseAddress!.advanced(by: off), 4)
                    return UInt32(littleEndian: v)
                }
            }
            let hdr = BGRAFrameHeader(width: u32(0), height: u32(4), bytesPerRow: u32(8))
            return (hdr, data.subdata(in: Self.byteCount..<data.count))
        }
    }

    /// 跨进程键鼠输入轻量化事件（由代理进程发回主进程经 QP0 / TCP 投递给远端 Mac）。
    enum InputEvent: Codable, Equatable, Sendable {
        case move(x: Float, y: Float)
        case button(buttonRaw: UInt8, down: Bool, clickCount: UInt8, x: Float, y: Float, modifiersRaw: UInt16)
        case scroll(dx: Float, dy: Float, precise: Bool, phaseRaw: UInt8, momentumRaw: UInt8)
        case key(code: UInt16, down: Bool, modifiersRaw: UInt16)
    }

    /// 阻塞写满一帧（用于独立发送队列；写入失败返回 false）。
    @discardableResult
    static func writeFrame(fd: Int32, kind: Kind, payload: Data = Data()) -> Bool {
        guard payload.count <= maxPayloadBytes else { return false }
        var hdr = [UInt8](repeating: 0, count: headerBytes)
        hdr[0] = kind.rawValue
        var len = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &len) { raw in
            for i in 0..<4 { hdr[4 + i] = raw[i] }
        }
        guard writeAll(fd: fd, bytes: hdr) else { return false }
        if !payload.isEmpty {
            return payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return true }
                return writeAll(fd: fd, base: base, count: raw.count)
            }
        }
        return true
    }

    /// 阻塞读满一帧；EOF 或断开返回 nil。
    static func readFrame(fd: Int32) -> (Kind, Data)? {
        var hdr = [UInt8](repeating: 0, count: headerBytes)
        guard readAll(fd: fd, buffer: &hdr) else { return nil }
        guard let kind = Kind(rawValue: hdr[0]) else { return nil }
        var rawLen: UInt32 = 0
        memcpy(&rawLen, &hdr[4], 4)
        let len = Int(UInt32(littleEndian: rawLen))
        guard len >= 0, len <= maxPayloadBytes else { return nil }
        if len == 0 { return (kind, Data()) }
        var data = Data(count: len)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return readAll(fd: fd, base: base, count: len)
        }
        return ok ? (kind, data) : nil
    }

    private static func writeAll(fd: Int32, bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            return writeAll(fd: fd, base: base, count: raw.count)
        }
    }

    private static func writeAll(fd: Int32, base: UnsafeRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.write(fd, base.advanced(by: offset), count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            offset += n
        }
        return true
    }

    private static func readAll(fd: Int32, buffer: inout [UInt8]) -> Bool {
        buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            return readAll(fd: fd, base: base, count: raw.count)
        }
    }

    private static func readAll(fd: Int32, base: UnsafeMutableRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            offset += n
        }
        return true
    }
}
