#if DEBUG
import AppKit
import SwiftUI
import WebKit

/// 打包签名后的这份 App 自己走一遍原生界面：看得到扩展、起进程、登录、画出来、能输入（scripts/tolo-native-check.sh）。
/// 只开一扇在桌面底下的窗口，不进 `uTermApp`：不登记后台、不碰用户的数据和正开着的 App。后端由脚本给。
@MainActor
enum ToloSelfCheck {
    /// 两行：地址、密钥。
    private static let server = ProcessInfo.processInfo.environment["UTERM_TOLO_CHECK"]?.split(separator: "\n").map(String.init)
    static let isAsked = ProcessInfo.processInfo.arguments.contains("--check-tolo") && server?.count == 2

    private final class HiddenWindow: NSWindow {
        override func order(_ place: NSWindow.OrderingMode, relativeTo other: Int) {
            super.level = .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 10)
            super.order(place, relativeTo: other)
        }
    }

    private final class Delegate: NSObject, NSApplicationDelegate {
        func applicationDidFinishLaunching(_ notification: Notification) { Task { await check() } }
    }

    static func run() {
        setvbuf(stdout, nil, _IONBF, 0)
        let delegate = Delegate(), app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.prohibited)
        withExtendedLifetime(delegate) { app.run() }
    }

    private static func check() async {
        guard let server, let origin = URL(string: server[0]) else { exit(2) }
        report(ToloNativeView.isBundled, "看得到包里的扩展，设置里会有「界面」这一项")
        report(ToloNativeView.isPreferred, "默认用原生界面")
        var live = ToloHost.Environment.live
        var prefersNative = true
        live.prefersNative = { ToloNativeView.isPreferred && prefersNative }
        live.connect = { .init(origin: origin, key: server[1]) }
        (live.presence, live.leave, live.stopBeforeQuit, live.deliver) = ({ .running }, {}, {}, { _ in })
        (live.store, live.isNeededElsewhere, live.windowOpened) = (.nonPersistent(), { false }, {})
        let host = ToloHost(environment: live)
        let window = HiddenWindow(contentRect: NSRect(x: 60, y: 60, width: 1180, height: 760), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: ToloWindowView(host: host))
        window.orderFront(nil)
        await wait("扩展的进程起来，是这份 App 里的") { host.native.isStarted }
        guard host.isNative, host.native.isStarted else {
            print("改用了网页：\(host.nativeProblem ?? "没有原因")")
            exit(1)
        }
        await wait("登录") { host.phase == .ready }
        // 输入一句，按回车发出去；到没到后端由脚本看。
        var answer: ToloNativeView.Inspection?
        for _ in 0..<40 {
            answer = await host.native.inspect(typing: "原生界面自检")
            if answer?.didType == true { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        report(answer?.didType == true, "输入框收下了文字")
        try? await Task.sleep(for: .seconds(3))
        let shown = await host.native.inspect(typing: nil)
        report((shown?.colors ?? 0) > 20, "画面画出来了（\(shown?.colors ?? 0) 种颜色）")
        if let picture = shown?.picture { print("PNG " + picture.base64EncodedString()) }
        // 换成网页再换回来：同一个扩展还在。
        prefersNative = false
        host.interfaceChosen()
        host.page.setShown(true) // 桌面底下的窗口算没露出来。
        await wait("换成网页") { !host.isNative && host.page.isSettled && host.phase == .ready }
        prefersNative = true
        host.interfaceChosen()
        await wait("换回原生") { host.isNative && host.native.isStarted && host.phase == .ready }
        // 脚本看到这一行就强杀扩展。
        print("KILL")
        await wait("扩展被强杀后 uTerm 还在") { !host.native.isStarted }
        await wait("扩展自己回来") { host.native.isStarted }
        report(host.isNative && host.nativeProblem == nil, "一直是原生界面")
        host.native.close()
        exit(0)
    }

    private static func wait(_ what: String, until done: () -> Bool) async {
        for _ in 0..<300 where !done() { try? await Task.sleep(for: .milliseconds(100)) }
        report(done(), what)
    }

    private static func report(_ passed: Bool, _ what: String) { print(passed ? "ok   \(what)" : "FAIL \(what)") }
}
#endif
