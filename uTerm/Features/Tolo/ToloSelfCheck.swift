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
    static let isAsked = launches || ToloButtonCheck.isAsked || BotSelfCheck.isAsked || TerminalSelfCheck.isAsked || ToloSpeedCheck.isAsked || ProcessInfo.processInfo.arguments.contains("--check-tolo") && server?.count == 2

    /// 在所有屏幕外面。放在桌面底下不行：扩展的窗口照样会接住用户在那个位置的点击。
    final class HiddenWindow: NSWindow {
        override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
    }

    private final class Delegate: NSObject, NSApplicationDelegate {
        func applicationDidFinishLaunching(_ notification: Notification) { Task { await ToloSpeedCheck.isAsked ? ToloSpeedCheck.check() : ToloButtonCheck.isAsked ? ToloButtonCheck.check() : BotSelfCheck.isAsked ? BotSelfCheck.check() : TerminalSelfCheck.isAsked ? TerminalSelfCheck.check() : launches ? checkLaunch() : check() } }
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

    static func open(_ host: ToloHost) -> NSWindow {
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
        let host = ToloHost(environment: live)
        // 看得勤一些：加载的那一会儿也在看，误判了下面就会多出一次重连。
        (host.interface.watchInterval, host.interface.isShown) = (.seconds(2), { true })
        let window = open(host)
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
            answer = await host.interface.inspect(typing: "原生界面自检", sends: true)
            if answer?.didType == true { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        report(answer?.didType == true, "输入框收下了文字")
        try? await Task.sleep(for: .seconds(3))
        let shown = await host.interface.inspect(typing: nil)
        report((shown?.colors ?? 0) > 20, "画面画出来了（\(shown?.colors ?? 0) 种颜色）")
        if let picture = shown?.picture { print("PNG " + picture.base64EncodedString()) }
        report(host.interface.reconnections == 0, "加载时没有误判成空白")
        // 忙的时候发得慢：等它发出去、换到新会话，再动手，不然杀掉的是还没发完的那一次。
        for _ in 0..<40 {
            if await host.interface.inspect(typing: nil)?.typed.contains("自检") != true { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        try? await Task.sleep(for: .seconds(1))
        // 留一句没发的：回来之后要还在，也就说明回到了原来的会话。
        _ = await host.interface.inspect(typing: "没发完")
        try? await Task.sleep(for: .milliseconds(600))
        // 脚本看到这些行就动手。只跑一种时用 UTERM_CHECK_ONLY。
        let only = ProcessInfo.processInfo.environment["UTERM_CHECK_ONLY"].map { $0.split(separator: ",").map(String.init) }
        func runs(_ sign: String) -> Bool { only?.contains(sign) ?? true }
        /// 界面回来了，还在原来的会话。
        func isBack() async {
            await wait("自己重连") { host.interface.isStarted }
            var shown: ToloNativeView.Inspection?
            for _ in 0..<30 {
                shown = await host.interface.inspect(typing: nil)
                if shown?.typed.contains("没发完") == true { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            report(shown?.typed.contains("没发完") == true, "回到原来的会话，没发完的字还在（\(shown?.typed ?? "没有答复")，\(host.phase)）")
            report((shown?.colors ?? 0) > 20 && host.phase == .ready, "画面有内容，窗口里没有报错")
        }
        /// 一分钟里断三次就不再试，隔开。
        func rest() async { try? await Task.sleep(for: .seconds(31)) }

        // 强杀；好好地结束（系统更新、撤掉扩展时就是这样，不带错误）；一直卡住。
        for (sign, what) in [("KILL", "被强杀"), ("TERM", "被正常结束"), ("HANG", "一直没有答复")] where runs(sign) {
            let before = host.interface.reconnections
            print(sign)
            await wait("扩展\(what)，uTerm 发现了", seconds: 40) { host.interface.reconnections > before }
            await isBack()
            await rest()
        }
        if runs("PAUSE") {
            // 停住几秒（睡眠时也会）不算坏：两秒看一次、连着三次才算。
            let calm = host.interface.reconnections
            print("PAUSE")
            try? await Task.sleep(for: .seconds(12))
            report(host.interface.reconnections == calm && host.interface.isStarted, "停住几秒再继续，不误判")
        }
        if runs("KILL-ALWAYS") {
            print("KILL-ALWAYS")
            await wait("反复断开就停下，写着原因", seconds: 40) { if case .interfaceLost(let why) = host.phase { why == String(localized: "Tolo 的界面反复退出") } else { false } }
            print("STOP")
            try? await Task.sleep(for: .seconds(1))
            host.retry()
            await wait("点「重新加载」能回来") { host.phase == .ready && host.interface.isStarted }
            await isBack()
            await rest()
        }
        if runs("UNREGISTER") {
            // 登记撤了又回来。系统有时马上结束它，有时让它跑完；没结束的话再杀一次，要能重新找到。
            let before = host.interface.reconnections
            print("UNREGISTER")
            try? await Task.sleep(for: .seconds(8))
            print("登记撤了又回来，扩展\(host.interface.reconnections > before ? "被结束过" : "没有被结束")")
            await isBack()
            await rest()
            print("KILL")
            try? await Task.sleep(for: .seconds(2))
            await isBack()
        }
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
