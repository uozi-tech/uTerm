import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import uTermMobile

/// 控制台输入框的粘贴（2026-12-05 用户报，Duo 录屏）：截了图，键盘上出了「照片 · 粘贴自截屏」，点了输入框里什么都没有——
/// SwiftUI 的输入框只收文字。现在图片、在「文件」里拷贝的文件粘进来变成待发的附件，文字照旧进输入框。
/// 这里在真窗口里挂真的 `MobileConsoleComposer`，往剪贴板放东西，对输入框底下那个 `UITextView` 走系统的粘贴，再按发送，
/// 看 Mac 收到的是什么。
@MainActor
final class MobileConsolePasteTests: XCTestCase {
    override func tearDown() async throws {
        MobileProbeWindow.closeAll()
        UIPasteboard.general.items = []
        try await super.tearDown()
    }

    @Observable
    final class Trigger {
        var sends = 0
    }

    private struct Harness: View {
        let chat: ConsoleRemoteChat
        let trigger: Trigger
        @FocusState private var focused: Bool
        var body: some View {
            VStack {
                Spacer()
                MobileConsoleComposer(chat: chat, focused: $focused, sendSignal: trigger.sends)
            }
        }
    }

    private final class FakeMac {
        var sent: [(text: String, files: [String])] = []
        func perform(_ request: RemoteConsoleRequest) -> RemoteConsoleReply {
            switch request.knownAction {
            case .send:
                sent.append((request.text ?? "", (request.files ?? []).map(\.name)))
                return .done(request)
            case .history:
                return RemoteConsoleReply(requestID: request.requestID, revision: 1, items: [], reset: true, hasEarlier: false)
            default:
                return .done(request)
            }
        }
    }

    private func mount() async throws -> (FakeMac, Trigger, UITextView) {
        let mac = FakeMac()
        let trigger = Trigger()
        let chat = ConsoleRemoteChat(consoleID: UUID()) { mac.perform($0) }
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 360),
                                                 placement: .visibleOnScreen, isolateHost: true,
                                                 rootView: AnyView(Harness(chat: chat, trigger: trigger)))
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()
        let textView = try XCTUnwrap(firstView(ofType: UITextView.self, in: window), "控制台输入框")
        XCTAssertTrue(textView.becomeFirstResponder(), "聚焦控制台输入框")
        try await Task.sleep(for: .milliseconds(250))
        return (mac, trigger, textView)
    }

    private func screenshot() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 300, height: 200)).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        }
    }

    private func sendAndWait(_ trigger: Trigger, _ mac: FakeMac) async throws {
        // 附件在后台读、缩、压，过一会儿才出现在输入区。
        try await Task.sleep(for: .milliseconds(800))
        trigger.sends += 1
        for _ in 0 ..< 100 where mac.sent.isEmpty {
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    private var pasteSelector: Selector { #selector(UIResponderStandardEditActions.paste(_:)) }

    func testPastingAScreenshotAddsItAsAnAttachment() async throws {
        let (mac, trigger, textView) = try await mount()
        UIPasteboard.general.image = screenshot()
        XCTAssertNotNil(textView.pasteDelegate, "输入框的粘贴已经接管")
        XCTAssertTrue(textView.canPerformAction(pasteSelector, withSender: nil), "剪贴板里只有图片时输入框也给「粘贴」")

        textView.paste(nil)
        textView.insertText("看这张")
        try await sendAndWait(trigger, mac)

        XCTAssertEqual(mac.sent.count, 1)
        XCTAssertEqual(mac.sent.first?.text, "看这张", "图片不进文字")
        XCTAssertEqual(mac.sent.first?.files.count, 1, "截图成了附件")
        XCTAssertTrue(mac.sent.first?.files.first?.hasSuffix(".jpg") == true, "转成 JPEG 发：\(mac.sent.first?.files ?? [])")
    }

    func testPastingTextStillGoesIntoTheField() async throws {
        let (mac, trigger, textView) = try await mount()
        UIPasteboard.general.string = "批准 #2192"

        textView.paste(nil)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(textView.text, "批准 #2192")
        try await sendAndWait(trigger, mac)

        XCTAssertEqual(mac.sent.first?.text, "批准 #2192")
        XCTAssertEqual(mac.sent.first?.files, [], "文字不变成附件")
    }

    /// 在「文件」里拷贝的 PDF：按文件附上，名字用剪贴板给的。
    func testPastingACopiedFileAddsItAsAnAttachment() async throws {
        let (mac, trigger, textView) = try await mount()
        let provider = NSItemProvider()
        provider.suggestedName = "季度报告"
        provider.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { done in
            done(Data("%PDF-1.4 fake".utf8), nil)
            return nil
        }
        UIPasteboard.general.setItemProviders([provider], localOnly: true, expirationDate: nil)
        XCTAssertTrue(textView.canPerformAction(pasteSelector, withSender: nil))

        textView.paste(nil)
        try await sendAndWait(trigger, mac)

        XCTAssertEqual(mac.sent.first?.files, ["季度报告.pdf"])
    }

    func testAttachmentTypeClassification() {
        XCTAssertTrue(MobileConsolePaste.isAttachment([UTType.png.identifier]))
        XCTAssertTrue(MobileConsolePaste.isAttachment([UTType.pdf.identifier]))
        XCTAssertFalse(MobileConsolePaste.isAttachment([UTType.utf8PlainText.identifier]))
        XCTAssertFalse(MobileConsolePaste.isAttachment([UTType.url.identifier, UTType.utf8PlainText.identifier]))
        XCTAssertFalse(MobileConsolePaste.isAttachment([UTType.html.identifier, UTType.rtf.identifier]))
        XCTAssertEqual(MobileConsolePaste.imageType(in: [UTType.tiff.identifier, UTType.png.identifier]), UTType.png.identifier)
    }

    private func firstView<T: UIView>(ofType _: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let found = firstView(ofType: T.self, in: subview) { return found }
        }
        return nil
    }
}
