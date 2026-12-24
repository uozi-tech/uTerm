import GhosttyTerminal
import XCTest
@testable import uTermMobile

/// 远程桌面的键盘里用听写：同终端（`GhosttyDictationTests`），文档要留着上一版识别结果，改写时退格再补字。
@MainActor
final class RemoteKeyDictationTests: XCTestCase {
    /// 「接下来是听写」的标记是全进程的：每个用例都从没有标记开始，免得前一个用例的听写漏到普通打字里。
    override func setUp() async throws {
        DictationSimulator.reset()
    }

    override func tearDown() async throws {
        DictationSimulator.reset()
    }

    private func input(language: String) -> (view: RemoteKeyInputView, sent: () -> [RemoteDesktopInput], clear: () -> Void) {
        let view = RemoteKeyInputView()
        view.languageOverride = language
        view.keys = RemoteDesktopKeyState()
        var sent: [RemoteDesktopInput] = []
        view.send = { sent.append($0) }
        return (view, { sent }, { sent = [] })
    }

    private var delete: [RemoteDesktopInput] {
        [.key(code: RemoteKeyMap.Key.delete, down: true, modifiers: []),
         .key(code: RemoteKeyMap.Key.delete, down: false, modifiers: [])]
    }

    private func documentText(_ view: UITextInput) -> String? {
        view.textRange(from: view.beginningOfDocument, to: view.endOfDocument).flatMap { view.text(in: $0) }
    }

    func testChineseDictationRewritesTheHypothesisOnTheMac() {
        let (view, sent, clear) = input(language: "zh-Hans")
        var dictation = DictationSimulator(view)

        XCTAssertTrue(dictation.hypothesis("你好"))
        XCTAssertEqual(sent(), [.text("你好")])
        clear()

        XCTAssertTrue(dictation.hypothesis("你好世界"), "第二版要能找到第一版")
        XCTAssertEqual(sent(), [.text("世界")])
        clear()

        XCTAssertTrue(dictation.hypothesis("你好，世界。"))
        XCTAssertEqual(sent(), delete + delete + [.text("，世界。")])
        XCTAssertEqual(documentText(view), "你好，世界。")
    }

    func testEnglishDictationIsTypedAsKeys() {
        let (view, sent, clear) = input(language: "en-US")
        var dictation = DictationSimulator(view)
        dictation.hypothesis("hi")
        clear()
        XCTAssertTrue(dictation.hypothesis("hi there"))
        XCTAssertEqual(sent(), RemoteKeyboardRouting.inputs(for: " there", armed: [], asKeys: true))
    }

    func testBackspaceAfterDictationKeepsTheDocumentInStep() {
        let (view, sent, clear) = input(language: "zh-Hans")
        var dictation = DictationSimulator(view)
        dictation.hypothesis("你好")
        clear()
        view.deleteBackward()
        XCTAssertEqual(sent(), delete)
        XCTAssertEqual(documentText(view), "你")
    }

    /// 同终端（`GhosttyDictationTests.testFirstHypothesisThroughInsertTextIsKept`）：第一版走 `insertText` 也要记下。
    func testFirstHypothesisThroughInsertTextIsKept() {
        let (view, sent, clear) = input(language: "zh-Hans")
        DictationSimulator.announceHypothesis()
        view.insertText("我")
        XCTAssertEqual(sent(), [.text("我")])
        XCTAssertEqual(documentText(view), "我")
        clear()
        guard let selection = view.selectedTextRange,
              let start = view.position(from: selection.end, offset: -1),
              let previous = view.textRange(from: start, to: selection.end)
        else { return XCTFail("第二版从光标往前找第一版") }
        XCTAssertEqual(view.text(in: previous), "我")
        view.replace(previous, withText: "我们")
        XCTAssertEqual(sent(), [.text("们")])
        XCTAssertEqual(documentText(view), "我们")
    }

    func testTypingWithoutDictationKeepsTheDocumentEmpty() {
        let (view, _, _) = input(language: "zh-Hans")
        view.insertText("好")
        XCTAssertEqual(documentText(view), "", "普通打字照旧不留")
    }

    func testCompositionFollowsTheDictatedText() throws {
        let (view, sent, clear) = input(language: "zh-Hans")
        var dictation = DictationSimulator(view)
        dictation.hypothesis("hi")
        clear()
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertEqual(view.text(in: try XCTUnwrap(view.markedTextRange)), "ni")
        view.insertText("你")
        XCTAssertEqual(sent(), [.text("你")])
        XCTAssertEqual(documentText(view), "hi你")
    }

    func testArmedShortcutEndsTheDictatedText() {
        let (view, _, _) = input(language: "zh-Hans")
        var dictation = DictationSimulator(view)
        dictation.hypothesis("hi")
        view.tap(RemoteKeyMap.Key.delete, modifiers: [.command])
        XCTAssertEqual(documentText(view), "", "别的按键改了那一行")
        XCTAssertFalse(dictation.hypothesis("hi there"))
    }

    /// 听写写进 `tail`、改写 `tail`、退格删 `tail` 都要成对通知 `inputDelegate`，且 `replace` 要消费掉待认领听写标记。
    func testDictationEditsNotifyInputDelegateAndClaimHypothesis() {
        final class SpyDelegate: NSObject, UITextInputDelegate {
            var events: [String] = []
            func selectionWillChange(_ textInput: (any UITextInput)?) { events.append("selectionWill") }
            func selectionDidChange(_ textInput: (any UITextInput)?) { events.append("selectionDid") }
            func textWillChange(_ textInput: (any UITextInput)?) { events.append("textWill") }
            func textDidChange(_ textInput: (any UITextInput)?) { events.append("textDid") }
            @available(iOS 18.4, *)
            func conversationContext(_ context: UIConversationContext?, didChange textInput: (any UITextInput)?) {}
        }
        let (view, _, _) = input(language: "zh-Hans")
        let delegate = SpyDelegate()
        view.inputDelegate = delegate

        DictationSimulator.announceHypothesis()
        view.insertText("你好")
        XCTAssertEqual(delegate.events, ["textWill", "selectionWill", "selectionDid", "textDid"])
        delegate.events = []

        DictationSimulator.announceHypothesis()
        guard let all = view.textRange(from: view.beginningOfDocument, to: view.endOfDocument) else {
            return XCTFail("应该有已上屏范围")
        }
        view.replace(all, withText: "你好世界")
        XCTAssertEqual(delegate.events, ["textWill", "selectionWill", "selectionDid", "textDid"])
        XCTAssertFalse(TerminalDictationInput.claimHypothesis(), "replace 已经消费掉听写标记")
        delegate.events = []

        view.deleteBackward()
        XCTAssertEqual(delegate.events, ["textWill", "selectionWill", "selectionDid", "textDid"])
        XCTAssertEqual(documentText(view), "你好世")
    }
}
