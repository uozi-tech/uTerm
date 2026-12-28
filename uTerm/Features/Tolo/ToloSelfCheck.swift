#if DEBUG
import AppKit
import SwiftUI

/// 打包签名后的这份 App 自己走一遍原生界面：看得到扩展、起进程、登录、画出来、能输入（scripts/tolo-native-check.sh）。
/// 只开一扇在屏幕外面的窗口，不进 `uTermApp`：不登记后台、不碰用户的数据和正开着的 App。后端由脚本给。
@MainActor
enum ToloSelfCheck {
    /// 两行：地址、密钥。
    private static let server = ProcessInfo.processInfo.environment["UTERM_TOLO_CHECK"]?.split(separator: "\n").map(String.init)
    /// 后端由 App 自己登记、拉起（scripts/tolo-launch-check.sh）。会登记后台项目，做完注销。
    private static let launches = ProcessInfo.processInfo.arguments.contains("--check-tolo-launch")
    static let isAsked = launches || BotSelfCheck.isAsked || TerminalSelfCheck.isAsked || ProcessInfo.processInfo.arguments.contains("--check-tolo") && server?.count == 2

    /// 在所有屏幕外面。放在桌面底下不行：扩展的窗口照样会接住用户在那个位置的点击。
    final class HiddenWindow: NSWindow {
        override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
    }

    private final class Delegate: NSObject, NSApplicationDelegate {
        func applicationDidFinishLaunching(_ notification: Notification) { Task { await BotSelfCheck.isAsked ? BotSelfCheck.check() : TerminalSelfCheck.isAsked ? TerminalSelfCheck.check() : launches ? checkLaunch() : check() } }
    }

    static func run() {
        setvbuf(stdout, nil, _IONBF, 0)
        let delegate = Delegate(), app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.prohibited)
        withExtendedLifetime(delegate) { app.run() }
    }

    /// 不打字、不发消息：这里的后端是真的，会用到用户的 Claude。
    private static func checkLaunch() async {
        let client = LocalShellService.shared.client
        // 已经登记过的是用户在用的，不碰。
        guard let before = try? await client.toloStatus(), !before.isInstalled, before.pid == nil else {
            print("FAIL 这个标识已经登记过，或者问不到状态")
            exit(1)
        }
        var live = ToloHost.Environment.live
        (live.deliver, live.isNeededElsewhere, live.windowOpened) = ({ _ in }, { false }, {})
        let host = ToloHost(environment: live), window = open(host)
        await wait("App 自己拉起后台，登录", seconds: 70) { host.phase == .ready }
        if case .failed(let reason) = host.phase { print("没有启动：\(reason)") }
        let running = try? await client.toloStatus()
        report(running?.pid != nil && running?.isInstalled == true && running?.isDetached == true, "登记成了后台项目，由系统拉起")
        report(running?.isOutdated == false, "后台和 App 是同一版")
        await wait("原生界面起来") { host.interface.isStarted }
        for _ in 0..<20 where (await host.interface.inspect(typing: nil))?.colors ?? 0 <= 20 { try? await Task.sleep(for: .milliseconds(500)) }
        report((await host.interface.inspect(typing: nil))?.colors ?? 0 > 20, "画面画出来了")
        host.willStop()
        try? await client.stopTolo(uninstalls: true)
        let after = try? await client.toloStatus()
        report(after?.pid == nil && after?.isInstalled == false, "停干净，也注销了")
        withExtendedLifetime(window) {}
        exit(0)
    }

    private static func open(_ host: ToloHost) -> NSWindow {
        let window = HiddenWindow(contentRect: NSRect(x: 20000, y: 60, width: 1180, height: 760), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: ToloWindowView(host: host))
        window.orderFront(nil)
        return window
    }

    private static func check() async {
        guard let server, let origin = URL(string: server[0]) else { exit(2) }
        report(ToloHost.isBundled, "看得到包里的后台和扩展，入口都会在")
        var live = ToloHost.Environment.live
        live.connect = { .init(origin: origin, key: server[1]) }
        (live.presence, live.leave, live.stopBeforeQuit, live.deliver) = ({ .running }, {}, {}, { _ in })
        (live.isNeededElsewhere, live.windowOpened) = ({ false }, {})
        let host = ToloHost(environment: live), window = open(host)
        await wait("扩展的进程起来，是这份 App 里的") { host.interface.isStarted }
        guard host.interface.isStarted else {
            print("没有起来：\(host.phase)")
            exit(1)
        }
        await wait("登录") { host.phase == .ready }
        let covering = ToloNativeView.layersCovering(host.interface)
        report(covering.isEmpty, "扩展的画面上面没有盖着东西，鼠标进得去 \(covering.map { "\(type(of: $0)) \($0.frame)" })")
        // 输入一句，按回车发出去；到没到后端由脚本看。
        var answer: ToloNativeView.Inspection?
        for _ in 0..<40 {
            answer = await host.interface.inspect(typing: "原生界面自检")
            if answer?.didType == true { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        report(answer?.didType == true, "输入框收下了文字")
        try? await Task.sleep(for: .seconds(3))
        let shown = await host.interface.inspect(typing: nil)
        report((shown?.colors ?? 0) > 20, "画面画出来了（\(shown?.colors ?? 0) 种颜色）")
        if let picture = shown?.picture { print("PNG " + picture.base64EncodedString()) }
        // 脚本看到这一行就强杀扩展。
        print("KILL")
        await wait("扩展被强杀后 uTerm 还在") { !host.interface.isStarted }
        await wait("扩展自己回来") { host.interface.isStarted }
        report(host.phase == .ready, "窗口里没有报错")
        host.interface.close()
        withExtendedLifetime(window) {}
        exit(0)
    }

    private static func wait(_ what: String, seconds: Int = 30, until done: () -> Bool) async {
        for _ in 0..<seconds * 10 where !done() { try? await Task.sleep(for: .milliseconds(100)) }
        report(done(), what)
    }

    private static func report(_ passed: Bool, _ what: String) { print(passed ? "ok   \(what)" : "FAIL \(what)") }
}
#endif
