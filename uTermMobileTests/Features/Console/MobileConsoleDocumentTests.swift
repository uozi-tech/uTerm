import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 控制台里 Claude 发来的 Markdown 附件在手机上也在 uTerm 里打开（2026-11-29 用户报：Mac 上点开交给了别的 App，
/// 要求两端都在 uTerm 里开）。手机上文件不在本机：点开时从 Mac 取（`ConsoleRemoteChat.attachment`），整屏画成 Markdown。
///
/// 进程内合成的手指点不动 SwiftUI 按钮（见 `MobileConsolePlanOptionsTests`），所以直接挂查看页，截图 OCR 看画出来没有；
/// 点卡片开查看页那一下要在真机上手点。OCR 只认拉丁字母，文档用英文。
@MainActor
final class MobileConsoleDocumentTests: XCTestCase {
    override func tearDown() async throws {
        MobileProbeWindow.closeAll()
        try await super.tearDown()
    }

    func testOnlyMarkdownOpensInsideUTerm() {
        XCTAssertTrue(ConsoleFileOpening.isMarkdown("ghsa-7r99-plan.md"))
        XCTAssertTrue(ConsoleFileOpening.isMarkdown("README.MD"), "扩展名不分大小写")
        XCTAssertFalse(ConsoleFileOpening.isMarkdown("server.log"))
        XCTAssertFalse(ConsoleFileOpening.isMarkdown("shot.png"), "图片另有缩略图与大图")
    }

    func testDocumentIsFetchedFromTheMacAndRenderedAsMarkdown() async throws {
        let info = ConsoleAttachmentInfo(id: "plan", name: "ghsa-7r99-plan.md", mime: "text/markdown", size: 64,
                                         kind: ConsoleWire.AttachmentKind.file)
        var asked: [RemoteConsoleRequest] = []
        let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
            asked.append(request)
            return RemoteConsoleReply(requestID: request.requestID,
                                      data: Data("# Fix plan\n\nOnly allow modules inside the nginx module directory.\n".utf8))
        }
        let (_, host) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760), placement: .visibleOnScreen,
                                               rootView: AnyView(MobileConsoleDocumentViewer(info: info, chat: chat)))
        try await Task.sleep(for: .milliseconds(1200))

        XCTAssertEqual(asked.map(\.action), [RemoteConsoleRequest.Action.attachment.rawValue], "从 Mac 取这个附件")
        XCTAssertEqual(asked.first?.attachment, "plan")

        let view: UIView = host.view
        let png = UIGraphicsImageRenderer(bounds: view.bounds).pngData { _ in
            _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "console-markdown-viewer"
        attachment.lifetime = .keepAlways
        add(attachment)
        let recognized = await VisionTextProbe.lines(png, languageCorrection: false)
        let lines = try XCTUnwrap(recognized, "OCR 没跑完").map(\.text)
        XCTAssertTrue(lines.contains { $0.contains("Fix plan") }, "标题画出来了：\(lines)")
        // 正文在窄屏（模拟器 iPhone 18 Pro）上会折成两行，OCR 也按行给：拼起来再找。
        XCTAssertTrue(lines.joined(separator: " ").contains("nginx module directory"), "正文画出来了：\(lines)")
        XCTAssertFalse(lines.contains { $0.contains("# Fix") }, "是排好的 Markdown，不是原文：\(lines)")
    }
}
