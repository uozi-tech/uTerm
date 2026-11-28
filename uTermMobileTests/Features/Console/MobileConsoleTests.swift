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
        XCTAssertEqual(notifier.pendingOpen?.console, console)
        XCTAssertFalse(notifier.handleClick(["uterm.url": "uterm://terminal/x"]), "终端的通知不归这里")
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

    func test_photos_are_sent_as_jpeg_within_the_limit() throws {
        let size = CGSize(width: 4000, height: 3000)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let png = try XCTUnwrap(image.pngData())
        let jpeg = try XCTUnwrap(MobileConsoleImageEncoding.jpeg(from: png))
        let decoded = try XCTUnwrap(UIImage(data: jpeg))
        XCTAssertEqual(max(decoded.size.width * decoded.scale, decoded.size.height * decoded.scale), 2048, accuracy: 1)
        XCTAssertLessThanOrEqual(jpeg.count, RemoteConsoleLimits.attachmentBytes)
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8], "JPEG")
        XCTAssertNil(MobileConsoleImageEncoding.jpeg(from: Data([1, 2, 3])))
    }
}
