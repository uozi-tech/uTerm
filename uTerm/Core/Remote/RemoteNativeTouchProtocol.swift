import Foundation

/// 原生触摸：手机上的手指原样送进 Mac，由 Mac 当成真的触摸屏处理（按住红绿灯会放大、滚动带惯性）。
///
/// macOS 只收自家「屏幕共享」送来的触摸（27.3 起），所以由被控端在本机登录自己的屏幕共享、只借它送触摸，画面仍走
/// uTerm（`RemoteScreenSharingTouch`）。登录要这台 Mac 的登录密码，由主控端随请求送来，Mac 不存。

/// 主控端 → Mac（`desktopNativeTouch`，桌面通道）：打开原生触摸。
nonisolated struct RemoteNativeTouchRequest: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var requestID: UUID
    /// 登录密码。先不带：刚断开又接上时 Mac 那边还登录着，不用再要一次。
    var password: String?

    /// 不让密码经 `print` / 字符串插值意外进日志。
    var description: String { "RemoteNativeTouchRequest(\(requestID))" }
    var debugDescription: String { description }
}

/// Mac → 主控端（`desktopNativeTouchResult`，桌面通道）。
nonisolated struct RemoteNativeTouchResult: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable {
        /// 可以发触摸了。
        case ready
        /// 屏幕共享开着，还没登录：带上密码再请求一次。
        case needsPassword
        /// 登录没通过：密码不对，或这个账户不允许用屏幕共享。
        case rejected
        /// 这台 Mac 没开屏幕共享。
        case sharingOff
        /// 系统早于 macOS 27.3。
        case unsupported
        /// 只能看、看的是单个窗口，或密码错太多次。
        case notAllowed
        /// 登录途中断开，或用着用着断了。
        case failed

        init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .failed
        }
    }

    /// 回的是哪个请求；nil = Mac 主动说的（用着用着断了）。
    var requestID: UUID?
    var outcome: Outcome
}

/// 一根手指。坐标是在整块显示器上的比例，0…65535。
nonisolated struct RemoteTouchContact: Equatable, Sendable {
    /// 0…4，一根手指从按下到抬起不变。
    var id: UInt8
    var x: UInt16
    var y: UInt16
    /// 抬起的那一次还要列出来，是 false。
    var down = true
}

/// 主控端 → Mac（`desktopTouches`，桌面通道）：此刻屏上所有的手指。
nonisolated struct RemoteTouchFrame: Equatable, Sendable {
    static let maxContacts = 5
    /// 手指按着时至少这么久发一次，不动也发。Mac 超过 `silenceLimit` 没收到就当全抬起，断网时不会一直按着。
    static let heartbeat: TimeInterval = 0.5
    static let silenceLimit: TimeInterval = 2

    var contacts: [RemoteTouchContact]

    func encoded() -> Data {
        var data = Data(capacity: contacts.count * 5)
        for contact in contacts.prefix(Self.maxContacts) {
            data.append(contact.id | (contact.down ? 0x80 : 0))
            data.append(contentsOf: [UInt8(contact.x >> 8), UInt8(contact.x & 0xFF), UInt8(contact.y >> 8), UInt8(contact.y & 0xFF)])
        }
        return data
    }

    init(contacts: [RemoteTouchContact]) { self.contacts = contacts }

    init(decoding data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count % 5 == 0, bytes.count / 5 <= Self.maxContacts else { throw RemoteProtocolError.malformedMessage }
        func word(_ at: Int) -> UInt16 { UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1]) }
        contacts = stride(from: 0, to: bytes.count, by: 5).map { (at: Int) -> RemoteTouchContact in
            RemoteTouchContact(id: bytes[at] & 0x7F, x: word(at + 1), y: word(at + 3), down: bytes[at] & 0x80 != 0)
        }
        guard contacts.allSatisfy({ $0.id < Self.maxContacts }), Set(contacts.map(\.id)).count == contacts.count else {
            throw RemoteProtocolError.malformedMessage
        }
    }
}
