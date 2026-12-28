#if DEBUG
import AppKit
import SwiftUI
import UserNotifications
import WebKit

/// 打包签名后的这份 App，把 Tolo 界面上要 uTerm 配合的按钮逐个从界面按到结果：`uTerm --check-tolo-buttons`。
/// 2379 就是因为只在单元测试里试过它们，少登记了权限也没人发现。窗口在屏幕外面；访达、设置、欢迎窗口不真的打开，只记下要开什么；
/// 登录命令换成假的程序（`UTERM_CHECK_FAKE` 目录里），更新用假的 Homebrew。后端和要配合的动作（断开、弄坏连接程序…）由脚本做：它看到「@动作」就动手。
@MainActor
enum ToloButtonCheck {
    static let isAsked = ProcessInfo.processInfo.arguments.contains("--check-tolo-buttons")

    private static var host: ToloHost!
    private static var revealed: [URL] = [], opened: [String] = [], delivered: [String] = []
    private static var texts: [String] = [], buttons: [String] = []

    static func check() async {
        let environment = ProcessInfo.processInfo.environment
        guard let server = environment["UTERM_TOLO_CHECK"]?.split(separator: "\n").map(String.init), server.count == 2, let origin = URL(string: server[0]),
              let fake = environment["UTERM_CHECK_FAKE"], let session = environment["UTERM_CHECK_SESSION"], let directory = environment["UTERM_CHECK_DIRECTORY"] else { exit(2) }
        let only = environment["UTERM_CHECK_ONLY"].map { $0.split(separator: ",").map(String.init) }
        func runs(_ name: String) -> Bool { only?.contains(name) ?? true }

        ToloAppCall.reveal = { revealed.append($0) }
        ToloAppCall.openWelcome = { opened.append("欢迎窗口") }
        ToloAppCall.openSettings = { opened.append("设置") }
        ToloAppCall.prepare = { fake + "/" + $0 }
        let shells = LocalShellWindowModel(), shellWindow = UUID()
        LocalShellWindowRouter.shared.register(windowID: shellWindow, window: nil, model: shells)
        ToloAppCall.openShell = { LocalShellWindowRouter.shared.openShell { _ in } }

        var live = ToloHost.Environment.live
        live.connect = { .init(origin: origin, key: server[1]) }
        (live.presence, live.leave, live.stopBeforeQuit) = ({ .running }, {}, {})
        live.deliver = { delivered.append($0.content.userInfo[ToloHost.sessionKey] as? String ?? "") }
        (live.isNeededElsewhere, live.windowOpened) = ({ false }, {})
        host = ToloHost(environment: live)
        host.interface.isShown = { true }
        let window = ToloSelfCheck.HiddenWindow(contentRect: NSRect(x: 20000, y: 60, width: 1180, height: 760), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: ToloWindowView(host: host))
        window.orderFront(nil)
        await wait("界面起来，登录") { host.phase == .ready && host.interface.isStarted }
        await sees("我的设备", "主界面")
        // 新版介绍过一会儿才出来，盖着别的按钮。
        for _ in 0..<20 where !buttons.contains("知道了") { try? await Task.sleep(for: .milliseconds(500)); await look() }
        if buttons.contains("知道了") { await press("知道了") }

        if runs("notify") {
            print("@ask") // 脚本往那个会话里发一句。
            await wait("做完了会发通知", seconds: 40) { delivered.contains(session) }
            host.show(session: session)
            await sees("通知里的那句", "点通知打开那个会话")
        }
        if runs("directory") {
            host.show(directory: directory)
            await sees((directory as NSString).lastPathComponent, "从终端打开：新会话开在对应的项目里", in: { texts.contains("新建会话") })
        }
        if runs("permission") {
            host.show(session: session)
            try? await Task.sleep(for: .seconds(2))
            await press("审批模式")
            await sees("自动接受编辑", "权限菜单打开")
            await press("自动接受编辑")
            // 随下一条消息一起生效；脚本到后端看换成了没有。
            _ = await host.interface.inspect(typing: "换了权限的一句", sends: true)
            try? await Task.sleep(for: .seconds(4))
            print("@permission")
            try? await Task.sleep(for: .seconds(2))
        }
        for (name, agent, command) in [("signin-claude", "Claude Code", "claude /login"), ("signin-codex", "Codex", "codex login")] where runs(name) {
            print("@open-\(name)")
            guard let id = environment["UTERM_CHECK_" + (name == "signin-claude" ? "CLAUDE" : "CODEX")] else { report(false, "没有 \(agent) 的会话"); continue }
            host.show(session: id)
            await sees("\(agent) 在 ", "\(agent) 没登录：有「登录」", in: { buttons.contains("登录") })
            try? await Task.sleep(for: .seconds(1))
            await press("登录")
            await sees("在终端里打开", "登录窗口里有「在终端里打开」")
            let before = shells.panes.count
            await press("在终端里打开")
            await wait("\(agent)：终端里跑了「\(command)」（假的程序）", seconds: 30) {
                shells.panes.count > before && shells.panes.last?.session.shadow.viewportText().contains("FAKE \(command)") == true
            }
            report(!texts.contains { $0.contains("没能完成这个操作") }, "没有报错")
            await press("关闭")
        }
        if runs("update") {
            await press("我的设备")
            await press("Codex")
            await sees("更新", "Codex 有新版本，出现「更新」")
            await press("更新")
            await look()
            if buttons.contains("确认更新") { await press("确认更新") }
            await sees("0.180.0", "更新完，版本变了", seconds: 60, in: { !buttons.contains("更新") })
        }
        if runs("connection") {
            await press("会话")
            await press("新建会话")
            print("@disconnect")
            await sees("查看连接", "断开后输入框上说明，有「查看连接」", seconds: 120)
            await press("查看连接")
            await sees("重新连接", "有「重新连接」")
            await press("连接其他电脑")
            await wait("「连接其他电脑」打开主机或设置") { !opened.isEmpty }
            print("打开的是：\(opened)")
            await press("重新连接")
            await sees("已连接", "重新连上了", seconds: 60)
            print("@break")
            await sees("重新连接", "再断开", seconds: 120)
            await press("重新连接")
            await sees("查看日志", "连不上时有「查看日志」", seconds: 90)
            await press("查看日志")
            await wait("「查看日志」在访达里选中日志") { revealed.contains { $0.lastPathComponent == "tolo-connect.log" } }
            print("@fix")
            try? await Task.sleep(for: .seconds(2))
            await press("重试")
            await sees("已连接", "修好后「重试」连得上", seconds: 60)
            await press("关闭")
        }
        if runs("detect") {
            await press("新建会话")
            print("@hide-agents")
            await sees("没有识别到", "没有认出 Claude 或 Codex 时说明，有「重新检测」", seconds: 90, in: { buttons.contains("重新检测") })
            print("@show-agents")
            try? await Task.sleep(for: .seconds(2))
            await press("重新检测")
            await wait("重新检测后认出来了", seconds: 60) { !buttons.contains("重新检测") && !buttons.contains("查看连接") }
        }
        if runs("servers"), let address = environment["UTERM_CHECK_SERVER"].flatMap(URL.init(string:)) {
            // 头像菜单：登录、打开登录着的那台、退出它。窗口开在屏幕外面。
            var asked: [ToloServerWindowID] = [], windows: [NSWindow] = []
            ToloServerWindowID.open = { id in
                asked.append(id)
                let window = ToloSelfCheck.HiddenWindow(contentRect: NSRect(x: 20000, y: 60, width: 1180, height: 780), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                window.contentView = NSHostingView(rootView: ToloServerWindow(id: id))
                window.orderFront(nil)
                windows.append(window)
            }
            await press("Local")
            await sees("未登录", "头像菜单写着「未登录」", in: { buttons.contains("登录") })
            await press("登录")
            await wait("「登录」打开填地址的窗口") { asked.last == ToloServerWindowID() }
            let servers = ToloServers.shared, server = servers.add(address)
            servers.setSignedIn(server.id, true)
            await press("Local")
            await sees(server.name, "登录着的服务器列在菜单里")
            await press(server.name)
            await wait("打开那台服务器的网页", seconds: 40) { asked.last?.server == server.id && servers.pages[server.id].map { $0.web?.url?.path() == "/login" && !$0.isLoading && $0.problem == nil } == true }
            // 没有真的登录过，打开后就知道了：不再列着。
            await wait("实际没登录，标记跟着改") { servers.all.first?.isSignedIn == false }
            servers.setSignedIn(server.id, true)
            await press("Local")
            await press("退出 \(server.name)")
            await wait("退出后清掉这一台，网页也关了") { servers.all.isEmpty && servers.pages.isEmpty }
            await look()
            report(!texts.contains { $0.contains("没能完成这个操作") }, "没有报错")
            withExtendedLifetime(windows) {}
        }
        if runs("save") {
            if buttons.contains("关闭") { await press("关闭") }
            await press("新建会话")
            let typed = await host.interface.inspect(typing: "退出前没发的")
            report(typed?.didType == true && host.hasUnsaved, "打了一句没发的")
            let start = ContinuousClock.now
            await host.saveBeforeQuit()
            let took = ContinuousClock.now - start
            report(took < .milliseconds(1500), "退出前存好，界面回了话（\(took)）")
            print("@saved")
            try? await Task.sleep(for: .seconds(2))
        }
        for pane in shells.panes { await pane.session.close() }
        LocalShellWindowRouter.shared.unregister(windowID: shellWindow)
        host.interface.close()
        withExtendedLifetime(window) {}
        exit(0)
    }

    private static func look() async {
        guard let now = await host.interface.press(nil) else { return }
        (texts, buttons) = (now.texts, now.buttons)
    }

    private static func press(_ label: String) async {
        for attempt in 0..<20 {
            // 智能体更新的提示随时会出来，也先关掉。
            if attempt > 0, buttons.contains("立即更新"), label != "关闭" { _ = await host.interface.press("关闭") }
            if await host.interface.press(label)?.didPress == true {
                try? await Task.sleep(for: .milliseconds(700))
                return await look()
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        report(false, "按不到「\(label)」；看得到的按钮：\(buttons.joined(separator: "|"))")
    }

    private static func sees(_ text: String, _ what: String, seconds: Int = 20, in isRight: () -> Bool = { true }) async {
        for _ in 0..<seconds * 2 {
            await look()
            if texts.contains(where: { $0.contains(text) }), isRight() { return report(true, what) }
            try? await Task.sleep(for: .milliseconds(500))
        }
        report(false, what + "；看到的是：" + texts.joined(separator: "|").prefix(900))
    }

    private static func wait(_ what: String, seconds: Int = 20, until done: () -> Bool) async {
        for _ in 0..<seconds * 5 {
            if done() { return report(true, what) }
            await look()
            try? await Task.sleep(for: .milliseconds(200))
        }
        report(false, what)
    }

    private static func report(_ passed: Bool, _ what: String) { print(passed ? "ok   \(what)" : "FAIL \(what)") }
}
#endif
