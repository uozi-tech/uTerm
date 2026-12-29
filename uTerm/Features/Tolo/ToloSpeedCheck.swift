#if DEBUG
import AppKit
import SwiftUI

/// 打开 Tolo 窗口要多久（scripts/tolo-speed-check.py）：开窗、关窗、后台退出后再开，每次都记到画面上出现什么。
/// 窗口在屏幕外面；后台由脚本按 `ToloLauncher` 的办法起停，不登记任何东西。
@MainActor
enum ToloSpeedCheck {
    /// 脚本的地址。
    private static let driver = ProcessInfo.processInfo.environment["UTERM_TOLO_SPEED"].flatMap(URL.init(string:))
    static var isAsked: Bool { ProcessInfo.processInfo.arguments.contains("--check-tolo-speed") && driver != nil }

    static func check() async {
        var live = ToloHost.Environment.live
        live.connect = {
            let text = try await ask("open").split(separator: "\n").map(String.init)
            guard text.count == 2, let origin = URL(string: text[0]) else { throw ToloFailure(what: "后台没有起来") }
            return .init(origin: origin, key: text[1])
        }
        live.presence = { (try? await ask("status")) == "running" ? .running : .absent }
        (live.leave, live.stopBeforeQuit, live.deliver) = ({}, {}, { _ in })
        (live.isNeededElsewhere, live.windowOpened, live.warmsUp) = ({ false }, {}, { true })
        let host = ToloHost(environment: live)
        host.interface.isShown = { true }
        // 从某个会话开始。
        if let session = ProcessInfo.processInfo.environment["UTERM_TOLO_SESSION"] { host.interface.open(session: session) }
        // 每一步：要先做的事（脚本认得的），名字。
        for step in (ProcessInfo.processInfo.environment["UTERM_TOLO_STEPS"] ?? "cold,reopen,stop").split(separator: ",").map(String.init) {
            switch step {
            // 平时是闲了十分钟自己退出的，那时界面已经断开一阵子了。
            case "stop": _ = try? await ask("stop"); try? await Task.sleep(for: .seconds(40))
            case "wait": try? await Task.sleep(for: .seconds(12))
            // uTerm 启动后先准备好了；warmstop：准备好之后后台又闲置退出了。
            case "warm", "warmstop":
                await host.warmUp()
                try? await Task.sleep(for: .seconds(6))
                if step == "warmstop" { _ = try? await ask("stop"); try? await Task.sleep(for: .seconds(15)) }
            default: break
            }
            await measure(step, host)
            try? await Task.sleep(for: .seconds(2))
        }
        exit(0)
    }

    private static func measure(_ name: String, _ host: ToloHost) async {
        let start = ContinuousClock.now
        func log(_ what: String) {
            let spent = (ContinuousClock.now - start).components
            print("\(name)\t\(spent.seconds * 1000 + spent.attoseconds / 1_000_000_000_000_000)\t\(what)")
        }
        let window = ToloSelfCheck.open(host)
        log("window")
        var isPainted = false, sent = false, unpainted = -1
        var phase = "", isStarted = false, shown: Set<String> = [], isEditable = false, quiet = ContinuousClock.now
        while ContinuousClock.now - start < .seconds(30), ContinuousClock.now - quiet < .seconds(name == "stop" ? 12 : 5) {
            if "\(host.phase)" != phase { phase = "\(host.phase)"; log("phase \(phase)") }
            if host.interface.isStarted != isStarted { isStarted = host.interface.isStarted; log("started \(isStarted)") }
            if !isPainted { let found = colors(of: window); if found > 20 { isPainted = true; log("painted") } else if found != unpainted { unpainted = found; log("colors \(found)") } }
            if !sent, name == ProcessInfo.processInfo.environment["UTERM_TOLO_SEND_IN"], await host.interface.inspect(typing: "还没好就发", sends: true)?.didType == true { sent = true; log("sent") }
            if let seen = await host.interface.press(nil) {
                let texts = Set(seen.texts)
                if texts != shown {
                    log("texts +\(texts.subtracting(shown).sorted()) -\(shown.subtracting(texts).sorted())")
                    (shown, quiet) = (texts, .now)
                }
                if !isEditable, await host.interface.inspect(typing: "")?.didType == true { isEditable = true; log("editable") }
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        window.contentView = nil
        window.orderOut(nil)
        log("closed")
    }

    /// 屏幕上真正合成出来的画面（自己的窗口，含扩展画的那块）缩小后有几种颜色。
    private static func colors(of window: NSWindow) -> Int {
        typealias Capture = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImageFromArray") else { return 0 }
        var id = UnsafeRawPointer(bitPattern: UInt(window.windowNumber))
        guard let ids = CFArrayCreate(nil, &id, 1, nil), let image = unsafeBitCast(symbol, to: Capture.self)(.null, ids, 1)?.takeRetainedValue(), image.width > 1,
              let context = CGContext(data: nil, width: 236, height: 152, bitsPerComponent: 8, bytesPerRow: 236 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let pixels = context.data else { return 0 }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: 236, height: 152))
        // 只看中间：四边是 uTerm 自己画的标题栏和边框。
        let all = pixels.assumingMemoryBound(to: UInt32.self)
        return Set((20..<140).flatMap { y in (10..<226).map { all[y * 236 + $0] } }).count
    }

    private static func ask(_ what: String) async throws -> String {
        guard let driver else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: driver.appending(path: what), timeoutInterval: 90))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return String(decoding: data, as: UTF8.self)
    }
}
#endif
