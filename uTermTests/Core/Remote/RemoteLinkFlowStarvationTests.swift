import XCTest
@testable import uTerm

/// 普通消息会不会被紧急消息「饿死」在发方的闸门前（2026-12-11 真机：18 Pro Max 经中继看 Mac，往返一度 1.9 秒，
/// 解锁后关帘幕的请求 Mac 一条都没收到，重连才好）。帘幕、解锁这类请求是普通消息，要过闸门；手机一直在发的
/// 画面确认、指针移动不过闸门，却同样算进在途。
///
/// 这里用虚拟时钟把两个 `RemoteLinkFlow`（手机发、Mac 收）接起来，按往返、紧急消息的频率与大小组合，看一条
/// 帘幕请求排进来之后多久被闸门放行。不变式：最多排两个往返（加 100 ms 余量）。
final class RemoteLinkFlowStarvationTests: XCTestCase {
    func test_normal_request_is_released_within_two_round_trips_under_steady_urgent_traffic() {
        var failures: [String] = []
        for oneWayMillis in [25, 250, 950] {
            for urgentHz in [0, 60, 120, 240] {
                for urgentPayload in [40, 200] {
                    for enqueueAtMillis in [500, 6_000] {
                        let waited = Self.simulate(oneWayMillis: oneWayMillis, urgentHz: urgentHz,
                                                   urgentPayload: urgentPayload, enqueueAtMillis: enqueueAtMillis)
                        let allowed = 2 * 2 * oneWayMillis + 100
                        if waited.map({ $0 > allowed }) ?? true {
                            failures.append("单程 \(oneWayMillis) ms、紧急 \(urgentHz) 条/秒 × \(urgentPayload) B、"
                                            + "第 \(enqueueAtMillis) ms 排进来：\(waited.map { "等了 \($0) ms" } ?? "一直没放行")")
                        }
                    }
                }
            }
        }
        XCTAssertEqual(failures, [], "帘幕请求被闸门拦太久：\n" + failures.joined(separator: "\n"))
    }

    /// 返回帘幕请求排进来到被放行的毫秒数；20 秒内没放行为 nil。
    private static func simulate(oneWayMillis: Int, urgentHz: Int, urgentPayload: Int, enqueueAtMillis: Int) -> Int? {
        var phone = RemoteLinkFlow()
        var mac = RemoteLinkFlow()
        var toMac: [(arrive: Int, bytes: Int)] = []
        var toPhone: [(arrive: Int, total: UInt64)] = []
        var ackDue: Int?
        var releasedAt: Int?
        let desktopChannel: UInt32 = 5
        func nanos(_ millis: Int) -> UInt64 { UInt64(millis) * 1_000_000 }
        // 封装后的帧长：4 字节长度前缀 + 密文（比明文多 16 字节校验）。
        func frameBytes(_ message: RemoteMessage) -> Int { 4 + message.encoded().count + 16 }

        for now in 0..<20_000 {
            // 手机一直在发的紧急消息（画面确认、指针移动）。
            if urgentHz > 0, now % max(1, 1000 / urgentHz) == 0 {
                phone.enqueue(RemoteMessage(.desktopAck, channel: desktopChannel, payload: Data(count: urgentPayload)), token: nil)
            }
            if now == enqueueAtMillis {
                phone.enqueue(RemoteMessage(.desktopCurtain, channel: desktopChannel, payload: Data(count: 16)), token: nil)
            }
            while let record = phone.next() {
                let bytes = frameBytes(record.message)
                phone.recordSent(bytes: bytes, now: nanos(now))
                toMac.append((now + oneWayMillis, bytes))
                if record.message.kind == .desktopCurtain { releasedAt = now }
            }
            if let releasedAt { return releasedAt - enqueueAtMillis }
            // Mac 收到：按规则回 linkAck。
            while let first = toMac.first, first.arrive <= now {
                toMac.removeFirst()
                switch mac.recordReceived(bytes: first.bytes, now: nanos(now)) {
                case .none: break
                case .now:
                    if let total = mac.takeAck() { toPhone.append((now + oneWayMillis, total)) }
                    ackDue = nil
                case .at(let due):
                    if ackDue == nil { ackDue = Int(due / 1_000_000) }
                }
            }
            if let due = ackDue, due <= now {
                ackDue = nil
                if let total = mac.takeAck() { toPhone.append((now + oneWayMillis, total)) }
            }
            while let first = toPhone.first, first.arrive <= now {
                toPhone.removeFirst()
                phone.receiveAck(first.total, now: nanos(now))
            }
        }
        return nil
    }
}
