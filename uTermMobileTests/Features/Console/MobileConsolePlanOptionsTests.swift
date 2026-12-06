import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 计划卡片上的选项按钮（手机）：要选的项一个选项一个按钮，按下去把选项交给 Mac；选过的只留选中的那个。
///
/// 进程内的 SwiftUI 不建无障碍树（要有 VoiceOver 之类的辅助客户端才建），所以按「看见什么、点哪里」来测：截图 → OCR 找到
/// 选项的字 → 合成的手指点在那里（`SyntheticFinger`）。OCR 只认拉丁字母，选项标题用英文。
@MainActor
final class MobileConsolePlanOptionsTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_795_000_000)

    override func tearDown() async throws {
        MobileProbeWindow.closeAll()
        try await super.tearDown()
    }

    private func card(states: [String: ConsoleItemState] = [:]) -> ConsoleChatItem {
        let plan = ConsolePlanCard(planID: "P1", title: "nginx-ui", items: [
            ConsolePlanItem(key: "probe_config", summary: "probe_config", options: [
                ConsolePlanOption(id: "hide", label: "Hide from readers", detail: "Panels need a write token",
                                  recommended: true),
                ConsolePlanOption(id: "keep", label: "Keep as it is", detail: "Document it"),
            ]),
        ])
        return ConsoleChatItem(id: "card", date: date, role: .claude, kind: .plan, text: plan.title, plan: plan,
                               itemStates: states)
    }

    private func mount(_ items: [ConsoleChatItem], requests: @escaping (RemoteConsoleRequest) -> Void)
        -> (UIWindow, UIView, ConsoleRemoteChat) {
        let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
            requests(request)
            return RemoteConsoleReply(requestID: request.requestID, revision: 1, items: items, reset: true)
        }
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760), placement: .visibleOnScreen,
                                                    rootView: AnyView(MobileConsoleTranscript(chat: chat)))
        return (window, host.view, chat)
    }

    /// 截图里认出来的字，带它在 view 里的中心点。
    private func read(_ view: UIView, name: String) async throws -> [(text: String, center: CGPoint)] {
        let png = UIGraphicsImageRenderer(bounds: view.bounds).pngData { _ in
            _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let directory = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"] {
            try? png.write(to: URL(fileURLWithPath: directory).appending(path: "\(name).png"))
        }
        let recognized = await VisionTextProbe.lines(png, languageCorrection: false)
        let lines = try XCTUnwrap(recognized, "OCR 没跑完")
        return lines.map { line in
            (line.text, CGPoint(x: line.box.midX * view.bounds.width, y: (1 - line.box.midY) * view.bounds.height))
        }
    }

    /// 选项画成一个个按钮（标题 + 下面一行后果），按钮里不带「批准」；按下去交给 Mac 的那一步在 `ConsoleRemoteChatTests`
    /// （带选项的请求）与 Mac 的 `ConsoleChatHubTests` / `RemoteConsoleTests`（收下、记下、交给 Claude）。
    /// 进程内合成的手指点不动 ScrollView 里的 SwiftUI 按钮（触摸到了窗口，按钮不认），真机上手点。
    func testChoiceShowsOneButtonPerOption() async throws {
        let (_, view, chat) = mount([card()]) { _ in }
        await chat.sync()
        try await Task.sleep(for: .milliseconds(800))

        let lines = try await read(view, name: "console-plan-options-pending")
        let hide = try XCTUnwrap(lines.first { $0.text.contains("Hide from readers") }, "选项画出来了：\(lines.map(\.text))")
        let keep = try XCTUnwrap(lines.first { $0.text.contains("Keep as it is") })
        let consequence = try XCTUnwrap(lines.first { $0.text.contains("write token") }, "选项下面一行写着后果")
        XCTAssertLessThan(hide.center.y, keep.center.y, "竖着排，按给的顺序")
        XCTAssertGreaterThan(consequence.center.y, hide.center.y)
        XCTAssertLessThan(consequence.center.y, keep.center.y, "后果写在自己那个选项里")
    }

    func testChosenOptionReplacesTheButtons() async throws {
        let decided = card(states: ["probe_config": ConsoleItemState(status: ConsoleWire.ItemStatus.approved, option: "hide")])
        let (_, view, chat) = mount([decided]) { _ in }
        await chat.sync()
        try await Task.sleep(for: .milliseconds(800))
        let lines = try await read(view, name: "console-plan-options-chosen")
        XCTAssertTrue(lines.contains { $0.text.contains("Hide from readers") }, "选中的那个写在卡片上：\(lines.map(\.text))")
        XCTAssertFalse(lines.contains { $0.text.contains("Keep as it is") }, "选过之后别的选项收起")
    }

    /// 没按选项、自己写了答复（「其他」）：答复写在卡片上，选项收起。
    func testOwnAnswerReplacesTheButtons() async throws {
        let answered = card(states: ["probe_config": ConsoleItemState(status: ConsoleWire.ItemStatus.approved,
                                                                      answer: "Hide it for anonymous only")])
        let (_, view, chat) = mount([answered]) { _ in }
        await chat.sync()
        try await Task.sleep(for: .milliseconds(800))
        let lines = try await read(view, name: "console-plan-options-answered")
        XCTAssertTrue(lines.contains { $0.text.contains("anonymous only") }, "答复写在卡片上：\(lines.map(\.text))")
        XCTAssertFalse(lines.contains { $0.text.contains("Hide from readers") }, "答复过之后选项收起")
        XCTAssertFalse(lines.contains { $0.text.contains("Keep as it is") })
    }
}
