#if os(macOS)
import CoreGraphics
import Foundation

/// 触控板和 Magic Mouse 的手势事件（切换桌面、调度中心、智能缩放、捏合、旋转……），跨屏键鼠把它们整条原样送到对端再投递。
///
/// 手势已经由源端的驱动认好了，事件里带着一段底层的 IOHID 数据，系统只认带着它的：只凭公开字段拼出来的，
/// 2026-12-23 在 macOS 27.3 上投递后程序坞没有反应，真事件序列化后换一台 Mac 投递就能打开调度中心。
///
/// ⚠️ `CGEvent(withDataAllocator:data:)` 遇到写坏的数据会直接崩（截断一份就崩），而它跑在远控进程里：对端来的数据
/// 必须先过 `isWellFormed`，逐段核对长度，再交给系统。
nonisolated enum RemoteScreenBridgeGesture {
    /// 手势 29、程序坞的手势 30，以及旧式的旋转 18、手势起止 19 / 20、扫动 31、智能缩放 32。
    static let types: Set<UInt32> = [18, 19, 20, 29, 30, 31, 32]
    static let maxBytes = 2048

    private static let subtypeField = CGEventField(rawValue: 110)!
    private static let phaseField = CGEventField(rawValue: 132)!
    private static let machTimeField = CGEventField(rawValue: 169)!

    /// 手势走到哪一步（`IOHIDEventPhaseBits`）。没有阶段的（轻点两下、原始触点）是 0。
    enum Phase {
        static let began: Int64 = 1
        static let ongoing: Int64 = 1 | 2
        static let over: Int64 = 4 | 8
        static let cancelled: UInt8 = 8
    }

    /// 同一个手势从开始到结束的那一串事件共用一个。
    struct Track: Hashable, Sendable {
        var type: UInt32
        var subtype: Int64
    }

    static func track(of event: CGEvent) -> Track {
        Track(type: event.type.rawValue, subtype: event.getIntegerValueField(subtypeField))
    }

    static func phase(of event: CGEvent) -> Int64 { event.getIntegerValueField(phaseField) }

    /// 换成在本机此刻、`point` 处发生的。数据不合格、不是手势都返回 nil。
    static func event(from data: Data, at point: CGPoint, flags: CGEventFlags) -> CGEvent? {
        guard isWellFormed(data), let event = CGEvent(withDataAllocator: nil, data: data as CFData),
              types.contains(event.type.rawValue) else { return nil }
        event.location = point
        event.flags = flags
        // 原来的时间是那台 Mac 开机后的时间，在本机可能是很久以前或还没到。
        event.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        event.setIntegerValueField(machTimeField, value: Int64(bitPattern: mach_absolute_time()))
        event.setIntegerValueField(.eventSourceUserData, value: RemoteInjectedEvent.screenBridgeUserDataTag)
        return event
    }

    /// 同一个手势的「取消」：做到一半键鼠被收走，不补这一下，程序坞会停在两个桌面之间。
    static func cancellation(of data: Data) -> Data? {
        var bytes = [UInt8](data)
        guard let layout = Layout(bytes) else { return nil }
        for offset in layout.phaseFields { bytes[offset + 3] = Phase.cancelled }
        for offset in layout.nestedPhases where bytes[offset] != 0 { bytes[offset] = Phase.cancelled }
        return Data(bytes)
    }

    static func isWellFormed(_ data: Data) -> Bool { Layout([UInt8](data)) != nil }

    /// `CGEventCreateData` 的格式：4 字节版本号 2，后面一段段 `[u16 个数][u16 类型 << 12 | 字段号][内容]`，全是大端。
    /// 109 号字段是 IOHID 数据（小端）：28 字节的头，后面若干个自带长度的子事件。
    private struct Layout {
        /// 阶段字段（132、134）内容的起点，各 4 字节。
        private(set) var phaseFields: [Int] = []
        /// IOHID 子事件里阶段那个字节。
        private(set) var nestedPhases: [Int] = []

        init?(_ bytes: [UInt8]) {
            guard (8...RemoteScreenBridgeGesture.maxBytes).contains(bytes.count), bytes.starts(with: [0, 0, 0, 2]) else { return nil }
            var offset = 4
            var seen = Set<Int>()
            while offset < bytes.count {
                guard offset + 4 <= bytes.count else { return nil }
                let count = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
                let tag = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
                let field = tag & 0xFFF
                offset += 4
                let size: Int
                switch tag >> 12 {
                case 0 where count == 1: size = 8
                case 4 where count == 1: size = 4
                // 56、57 是坐标，两个数；其余浮点字段都是一个。
                case 12 where count == (field == 56 || field == 57 ? 2 : 1): size = 4 * count
                case 1 where field == 109: size = count
                default: return nil
                }
                guard offset + size <= bytes.count, seen.insert(field).inserted else { return nil }
                if field == 109, !readNested(bytes, from: offset, to: offset + size) { return nil }
                if field == 132 || field == 134, size == 4 { phaseFields.append(offset) }
                offset += size
            }
            // 55 是事件类型，58 是时间。
            guard seen.isSuperset(of: [55, 58]) else { return nil }
        }

        private mutating func readNested(_ bytes: [UInt8], from start: Int, to end: Int) -> Bool {
            func word(_ at: Int) -> Int {
                Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
            }
            guard start + 28 <= end, word(start + 20) == 0, (1...16).contains(word(start + 24)) else { return false }
            var offset = start + 28
            for index in 0..<word(start + 24) {
                // `[u32 长度][u32 类型][u32 选项，最高字节是阶段][u8 层级]`
                guard offset + 16 <= end else { return false }
                let length = word(offset), depth = bytes[offset + 12]
                guard length >= 16, offset + length <= end, index == 0 ? depth == 0 : depth <= 4 else { return false }
                nestedPhases.append(offset + 11)
                offset += length
            }
            return true
        }
    }
}
#endif
