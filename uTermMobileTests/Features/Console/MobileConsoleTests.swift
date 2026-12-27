import UserNotifications
import XCTest
@testable import uTermMobile

/// iOS 上配对的 Mac 的控制台：本地通知只发「新来的一件」、你看着那个控制台时不发；Code 标签页里选控制台与选记录互斥。
@MainActor
final class MobileConsoleTests: XCTestCase {
    private func client() -> RemoteMacClient {
        RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                        identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
    }

    private func info(_ id: UUID, seq: Int64, item: String, kind: String = "plan") -> RemoteConsoleInfo {
        RemoteConsoleInfo(id: id, name: "nginx-ui", directory: "/srv/nginx-ui", state: "running", connected: true,
                          revision: seq, waiting: 1, lastActivity: nil,
                          attention: .init(seq: seq, kind: kind, text: "2 项待批准", item: item))
    }

    /// 状态怎么说：开着自动运行的不写「待命」；旧版 Mac 没说的只写状态。
    func test_status_says_whether_it_runs_alone() {
        var info = RemoteConsoleInfo(id: UUID(), name: "b", directory: "/", state: "running", connected: true, revision: 1, waiting: 0)
        XCTAssertEqual(info.statusLines, ["待命"])
        info.runsAlone = false
        XCTAssertEqual(info.statusLines, ["待命 · 不会自动运行", "待命"])
        info.runsAlone = true
        XCTAssertEqual(info.statusLines, ["自动运行已开启 · 有事会接着做", "自动运行已开启"])
        info.nextRunAt = Date()
        XCTAssertTrue(info.statusLines[0].contains("下一个定时"))
        info.working = true
        XCTAssertEqual(info.statusLines, ["正在处理…"])
    }

    /// 旧版 Mac 不发后台的事；发了的，等审批的带着是哪张卡。
    func test_background_runs_are_optional() throws {
        var info = RemoteConsoleInfo(id: UUID(), name: "b", directory: "/", state: "running", connected: true, revision: 1, waiting: 0)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(info)) as? [String: Any])
        XCTAssertNil(old["runs"])
        old["later"] = 1
        XCTAssertNil(try JSONDecoder().decode(RemoteConsoleInfo.self, from: JSONSerialization.data(withJSONObject: old)).runs)
        info.runs = [.init(id: "a", name: "查", step: "运行命令 ls", isWaiting: true, startedAt: nil, approval: "q")]
        let run = try XCTUnwrap(JSONDecoder().decode(RemoteConsoleInfo.self, from: JSONEncoder().encode(info)).runs?.first?.agentRun)
        XCTAssertEqual(run.status, .waiting)
        XCTAssertEqual(run.approvalSlot, "q")
    }

    func test_notifies_only_new_attention_while_not_looking() {
        let notifier = MobileConsoleNotifier()
        var posted: [UNNotificationRequest] = []
        notifier.deliver = { posted.append($0) }
        var active = true
        notifier.isAppActive = { active }
        let mac = client()
        let console = UUID()

        mac.receiveConsoles(.init(consoles: [info(console, seq: 10, item: "a")]))
        notifier.receive(mac)
        XCTAssertTrue(posted.isEmpty, "第一次见到：从现在算起，不补发旧的")

        mac.receiveConsoles(.init(consoles: [info(console, seq: 12, item: "b")]))
        notifier.receive(mac)
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(posted.last?.content.title, "nginx-ui")
        XCTAssertEqual(posted.last?.content.body, "2 项待批准")
        XCTAssertTrue(MobileConsoleNotifier.isConsoleNotification(posted.last?.content.userInfo ?? [:]))

        mac.receiveConsoles(.init(consoles: [info(console, seq: 900, item: "b")]))
        notifier.receive(mac)
        XCTAssertEqual(posted.count, 1, "同一条记录的版本号变大（Mac 重启后）：不算新的")

        notifier.setVisible(console, true)
        mac.receiveConsoles(.init(consoles: [info(console, seq: 901, item: "c")]))
        notifier.receive(mac)
        XCTAssertEqual(posted.count, 1, "看着这个控制台、App 在前台：不发")

        active = false
        mac.receiveConsoles(.init(consoles: [info(console, seq: 902, item: "d", kind: "permission")]))
        notifier.receive(mac)
        XCTAssertEqual(posted.count, 2, "App 在后台：照发")
    }

    func test_click_opens_the_console_of_that_mac() {
        let notifier = MobileConsoleNotifier()
        notifier.deliver = { _ in }
        notifier.isAppActive = { false }
        let mac = client()
        let console = UUID()
        mac.receiveConsoles(.init(consoles: [info(console, seq: 1, item: "a")]))
        notifier.receive(mac)
        mac.receiveConsoles(.init(consoles: [info(console, seq: 2, item: "b")]))
        var userInfo: [AnyHashable: Any] = [:]
        notifier.deliver = { userInfo = $0.content.userInfo }
        notifier.receive(mac)

        XCTAssertTrue(notifier.handleClick(userInfo))
        XCTAssertTrue(notifier.pendingOpen?.client === mac)
        XCTAssertEqual(notifier.pendingOpen?.target, .console(console))
        XCTAssertFalse(notifier.handleClick(["uterm.url": "uterm://terminal/x"]), "终端的通知不归这里")

        // App 被系统结束后从通知点开：新进程里没有那个客户端，照样交出去，由根视图按 Mac 去配对的 Mac 里找。
        let relaunched = MobileConsoleNotifier()
        XCTAssertTrue(relaunched.handleClick(userInfo))
        XCTAssertNil(relaunched.pendingOpen?.client)
        XCTAssertEqual(relaunched.pendingOpen?.mac, userInfo[MobileConsoleNotifier.macKey] as? String)
        XCTAssertEqual(relaunched.pendingOpen?.target, .console(console))
    }

    /// Code 里的会话：随同一条消息来，一样只说新来的一件，点了打开那个会话。
    func test_chat_attention_notifies_once_and_opens_the_session() {
        let notifier = MobileConsoleNotifier()
        var posted: [UNNotificationRequest] = []
        notifier.deliver = { posted.append($0) }
        var active = true
        notifier.isAppActive = { active }
        let mac = client()
        func attention(_ item: String, session: String = "s1") -> RemoteChatAttention {
            .init(session: session, item: item, kind: .permission, name: "修登录", agent: "Claude Code", text: "make test")
        }
        notifier.receive([attention("a")], from: mac)
        XCTAssertTrue(posted.isEmpty, "第一次见到：从现在算起")
        notifier.receive([attention("a"), attention("b", session: "s2")], from: mac)
        XCTAssertEqual(posted.map(\.content.body), ["make test"])
        XCTAssertTrue(MobileConsoleNotifier.isConsoleNotification(posted[0].content.userInfo))
        XCTAssertTrue(notifier.handleClick(posted[0].content.userInfo))
        XCTAssertEqual(notifier.pendingOpen?.target, .chat("s2"))

        notifier.setVisible(chat: "s1", true)
        notifier.receive([attention("c")], from: mac)
        XCTAssertEqual(posted.count, 1, "正看着它")
        active = false
        notifier.receive([attention("d")], from: mac)
        notifier.receive([attention("d")], from: mac)
        XCTAssertEqual(posted.count, 2, "App 在后台：照发，只发一次")
    }

    /// 直连的 SSH 主机上的会话：点了打开那台主机上的它。
    func test_server_chat_attention_opens_the_host() {
        let notifier = MobileConsoleNotifier()
        var posted: [UNNotificationRequest] = []
        notifier.deliver = { posted.append($0) }
        notifier.isAppActive = { true }
        let server = UUID()
        notifier.receive(.init(session: "s1", item: "a", kind: .finished, name: "修登录", agent: "Codex", text: "好了"), server: server)
        XCTAssertEqual(posted.map(\.content.body), ["好了"])
        XCTAssertTrue(notifier.handleClick(posted[0].content.userInfo))
        XCTAssertEqual(notifier.pendingOpen?.target, .serverChat("s1", server: server))
        notifier.setVisible(chat: "s1", true)
        notifier.receive(.init(session: "s1", item: "b", kind: .finished, name: "修登录", agent: "Codex", text: "好了"), server: server)
        XCTAssertEqual(posted.count, 1)
    }

    /// 控制台的终端：Mac 报了 shell 才开得出来，像接管普通终端一样接它；露着时键盘归它。换控制台、回到列表都收掉，
    /// Mac 换了 shell（重新启动）旧的不再露。
    func test_console_terminal_follows_the_selected_console() throws {
        let mac = client()
        mac.adoptFeaturesForTesting([RemoteFeature.consoles])
        let console = UUID()
        let other = UUID()
        var running = info(console, seq: 1, item: "a")
        mac.receiveConsoles(.init(consoles: [running, info(other, seq: 1, item: "b")]))
        let tab = ClaudeHistoryTab(pairedMac: mac)
        tab.selectConsole(console)
        XCTAssertNil(tab.openConsoleTerminal(), "Mac 没报 shell（没在跑、旧版本）")

        let shell = UUID()
        running.terminal = shell
        mac.receiveConsoles(.init(consoles: [running, info(other, seq: 1, item: "b")]))
        let term = try XCTUnwrap(tab.openConsoleTerminal())
        XCTAssertEqual(term.remote?.sessionID, shell)
        XCTAssertTrue(term.remote?.client === mac)
        XCTAssertTrue(tab.shownConsoleTerminal === term)
        XCTAssertTrue(tab.keyboardTerminal === term, "露着时键盘归它")
        XCTAssertNil(tab.openConsoleTerminal(), "已经开着同一个，不再开")

        tab.selectConsole(other)
        XCTAssertNil(tab.consoleTerminal, "换了控制台就收掉")
        XCTAssertNil(tab.keyboardTerminal)

        tab.selectConsole(console)
        XCTAssertNotNil(tab.openConsoleTerminal())
        tab.backToList()
        XCTAssertNil(tab.consoleTerminal, "回到列表也收掉")

        tab.selectConsole(console)
        XCTAssertNotNil(tab.openConsoleTerminal())
        running.terminal = UUID()
        mac.receiveConsoles(.init(consoles: [running, info(other, seq: 1, item: "b")]))
        XCTAssertNil(tab.shownConsoleTerminal, "Mac 换了 shell：旧的不再露")
        XCTAssertNotNil(tab.openConsoleTerminal(), "接新的那个")
    }

    /// 手机上点了「重新启动」（比如提示条上的更新桥接）：Mac 上新起的 Claude 要在终端里确认加载开发中的 channel，聊天这边
    /// 一直等不到它。这时自动打开终端（同 Mac 的控制台），确认完、Claude 连上聊天就回到聊天；用户自己开着的终端不收。
    /// 2026-11-29 用户报：点了更新没反应，其实终端在等输入。
    func test_console_terminal_opens_while_claude_waits_for_confirmation() throws {
        let mac = client()
        mac.adoptFeaturesForTesting([RemoteFeature.consoles])
        let console = UUID()
        var current = info(console, seq: 1, item: "a")
        current.terminal = UUID()
        current.bridgeOutdated = true
        mac.receiveConsoles(.init(consoles: [current]))
        let tab = ClaudeHistoryTab(pairedMac: mac)
        tab.selectConsole(console)
        XCTAssertNil(tab.followConsoleStartup(), "Claude 连着聊天：不开终端")
        XCTAssertNil(tab.consoleTerminal)

        // 重新启动：换了 shell，新的 Claude 还没连上（在终端里等确认）。
        let restarted = UUID()
        current.terminal = restarted
        current.connected = false
        current.bridgeOutdated = nil
        current.state = "starting"
        mac.receiveConsoles(.init(consoles: [current]))
        XCTAssertEqual(current.terminalAwaitingClaude, restarted)
        let term = try XCTUnwrap(tab.followConsoleStartup(), "等确认：自动打开终端")
        XCTAssertEqual(term.remote?.sessionID, restarted)
        XCTAssertTrue(tab.shownConsoleTerminal === term)
        current.state = "running"
        mac.receiveConsoles(.init(consoles: [current]))
        XCTAssertNil(tab.followConsoleStartup(), "已经开着，不再开")
        XCTAssertTrue(tab.shownConsoleTerminal === term)

        // 在终端里确认了，Claude 连上聊天：自动开的终端收掉，回到聊天。
        current.connected = true
        mac.receiveConsoles(.init(consoles: [current]))
        XCTAssertNil(current.terminalAwaitingClaude)
        XCTAssertNil(tab.followConsoleStartup())
        XCTAssertNil(tab.consoleTerminal, "连上了：回到聊天")

        // 用户自己开着终端时重新启动：连上之后不替用户收掉。
        XCTAssertNotNil(tab.openConsoleTerminal())
        current.terminal = UUID()
        current.connected = false
        mac.receiveConsoles(.init(consoles: [current]))
        XCTAssertNotNil(tab.followConsoleStartup(), "接新的 shell")
        current.connected = true
        mac.receiveConsoles(.init(consoles: [current]))
        XCTAssertNil(tab.followConsoleStartup())
        XCTAssertNotNil(tab.shownConsoleTerminal, "用户自己开的不收")

        // 没在跑、旧 Mac 不报 shell：不开。
        tab.closeConsoleTerminal()
        current.connected = false
        current.state = "ended"
        mac.receiveConsoles(.init(consoles: [current]))
        XCTAssertNil(current.terminalAwaitingClaude, "Claude 退出了不是在等确认")
        current.state = "running"
        current.terminal = nil
        mac.receiveConsoles(.init(consoles: [current]))
        XCTAssertNil(tab.followConsoleStartup())
    }

    /// 看控制台时不看记录、不看跑着的会话；点回记录、返回列表都把控制台放下。聊天模型留着（切回来不重取）。
    func test_console_selection_is_exclusive_with_records() {
        let tab = ClaudeHistoryTab(pairedMac: client())
        let console = UUID()
        tab.selectConsole(console)
        XCTAssertEqual(tab.selectedConsoleID, console)
        let chat = tab.consoleChat(console)
        XCTAssertNotNil(chat)
        XCTAssertTrue(tab.consoleChat(console) === chat)

        tab.backToList()
        XCTAssertNil(tab.selectedConsoleID)
        tab.selectConsole(console)
        tab.closeConsole()
        XCTAssertNil(tab.selectedConsoleID)
        XCTAssertTrue(tab.consoles.isEmpty, "Mac 没在握手里声明 consoles：不列")
    }

    func test_photos_are_sent_as_jpeg_within_the_limit() async throws {
        let size = CGSize(width: 4000, height: 3000)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let png = try XCTUnwrap(image.pngData())
        let encoded = await MobileConsoleImageEncoding.jpeg(from: png)
        let jpeg = try XCTUnwrap(encoded)
        let decoded = try XCTUnwrap(UIImage(data: jpeg))
        XCTAssertEqual(max(decoded.size.width * decoded.scale, decoded.size.height * decoded.scale), 2048, accuracy: 1)
        XCTAssertLessThanOrEqual(jpeg.count, RemoteConsoleLimits.attachmentBytes)
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8], "JPEG")
        let garbage = await MobileConsoleImageEncoding.jpeg(from: Data([1, 2, 3]))
        XCTAssertNil(garbage)
    }

    /// 挑了个超过上限的大文件：看大小就拒，不把它读进内存；小文件照常读；读不了的报读不出。
    func test_picked_files_are_size_checked_before_reading() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "console-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let small = directory.appending(path: "notes.txt")
        try Data("hello".utf8).write(to: small)
        let big = directory.appending(path: "video.mov")
        try Data(count: 64).write(to: big)

        let read = await MobileConsoleFileReading.read(small, limit: 32)
        XCTAssertEqual(try read.get(), Data("hello".utf8))
        let tooLarge = await MobileConsoleFileReading.read(big, limit: 32)
        XCTAssertEqual(tooLarge, .failure(.tooLarge))
        let missing = await MobileConsoleFileReading.read(directory.appending(path: "gone.bin"), limit: 32)
        XCTAssertEqual(missing, .failure(.unreadable))
    }
}
