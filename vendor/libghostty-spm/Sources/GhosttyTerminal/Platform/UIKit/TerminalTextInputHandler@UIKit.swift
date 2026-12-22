//
//  TerminalTextInputHandler@UIKit.swift
//  libghostty-spm
//

#if canImport(UIKit)
    import Foundation
    import GhosttyKit
    import UIKit

    final class TerminalTextPosition: UITextPosition {
        let index: Int

        init(_ index: Int) {
            self.index = index
            super.init()
        }
    }

    final class TerminalTextRange: UITextRange {
        private let startPosition: TerminalTextPosition
        private let endPosition: TerminalTextPosition

        override var start: UITextPosition { startPosition }
        override var end: UITextPosition { endPosition }
        override var isEmpty: Bool { startPosition.index >= endPosition.index }
        var location: Int { startPosition.index }
        var length: Int { endPosition.index - startPosition.index }

        init(start: TerminalTextPosition, end: TerminalTextPosition) {
            startPosition = start
            endPosition = end
            super.init()
        }

        convenience init(location: Int, length: Int) {
            self.init(
                start: TerminalTextPosition(location),
                end: TerminalTextPosition(location + length),
            )
        }
    }

    @MainActor
    final class TerminalTextInputHandler {
        private weak var view: UITerminalView?
        private var markedTextState = TerminalMarkedTextState()
        /// uTerm 本地补丁：上屏后系统还可能改写的那段字（听写），见 `TerminalCommittedTail`。
        private var committedTail = TerminalCommittedTail()
        /// 正在把这一段的改写发给终端：这期间经过 `sendInputKeyEvent` 的按键是我们自己发的，不清这一段。
        private var isApplyingCommittedEdit = false

        var hasMarkedText: Bool { markedTextState.hasMarkedText }

        // On iOS, a 1-position empty anchor before the composition keeps the caret off
        // `beginningOfDocument` so UIKit does not stop a held software-keyboard Delete.
        //
        // uTerm 本地补丁：留着已上屏的一段（听写）时不要占位——那段字已经让光标离开了开头，
        // 而占位没有字，`text(in:)` 读出来比范围短一格，UIKit 往前扩大范围找上一版时位置会差一格。
        #if targetEnvironment(macCatalyst)
            private static let documentAnchorLength = 0
        #else
            private static let documentAnchorLength = 1
        #endif

        var document: TerminalInputDocument {
            TerminalInputDocument(
                anchorLength: committedTail.isEmpty ? Self.documentAnchorLength : 0,
                committedLength: committedTail.length,
                markedLength: markedTextState.documentLength,
            )
        }

        init(view: UITerminalView) {
            self.view = view
            TerminalDictationInput.startObserving()
        }

        // MARK: - Text Input

        func insertText(_ text: String) {
            guard view != nil else { return }
            let isHypothesis = TerminalDictationInput.claimHypothesis()
            let startsCommittedText = !hasMarkedText && committedTail.isEmpty && isHypothesis
            TerminalDebugLog.log(
                .input,
                "insertText text=\(TerminalDebugLog.describe(text)) marked=\(hasMarkedText) dictation=\(startsCommittedText)",
            )
            performTextEdit(notifySelection: shouldNotifySelectionChange || startsCommittedText) { view in
                markedTextState.clear()
                view.surface?.preedit("")
                sendCommittedText(text, to: view, startingTail: startsCommittedText)
            }
        }

        /// Send typed text via `ghostty_surface_key` (not `ghostty_surface_text`, which
        /// frames input as bracketed paste under mode 2004). Multi-line strings still paste.
        private func sendTypedText(_ text: String, to view: UITerminalView) {
            guard !text.isEmpty else { return }
            guard !text.contains(where: \.isNewline) else {
                TerminalDebugLog.log(.input, "typed text has newlines, sending as paste bytes=\(text.utf8.count)")
                view.paste(text: text)
                return
            }

            var event = ghostty_input_key_s()
            event.action = GHOSTTY_ACTION_PRESS
            event.mods = ghostty_input_mods_e(rawValue: 0)
            event.consumed_mods = ghostty_input_mods_e(rawValue: 0)
            event.keycode = 0xFFFF
            event.composing = false
            event.unshifted_codepoint = text.unicodeScalars.first.map(\.value) ?? 0

            text.withCString { ptr in
                event.text = ptr
                view.sendInputKeyEvent(event)
            }
        }

        /// 上屏一段字。留着听写那一段时接在它后面（UIKit 下一版结果要连同它一起找）；没留着就和以前一样直接发。
        /// `startingTail`：这是听写的第一版（UIKit 在光标处插入时走 `insertText`，见 `TerminalDictationInput`），从它开始记。
        private func sendCommittedText(_ text: String, to view: UITerminalView, startingTail: Bool = false) {
            guard !committedTail.isEmpty || startingTail else {
                sendTypedText(text, to: view)
                return
            }
            applyCommittedEdit { sendTypedText(text, to: view) }
            if text.contains(where: \.isNewline) {
                // 带换行的走了粘贴，那一行已经交出去了。
                committedTail.clear()
            } else {
                committedTail.append(text)
            }
        }

        private func applyCommittedEdit(_ body: () -> Void) {
            let wasApplying = isApplyingCommittedEdit
            isApplyingCommittedEdit = true
            defer { isApplyingCommittedEdit = wasApplying }
            body()
        }

        /// uTerm 本地补丁：`replace(_:withText:)` 在没有组字时的实现。范围落在已上屏的那一段里就按范围改
        ///（退格 + 补字），落在那一段之后就是在光标处插入、并从这里开始记。
        func replaceCommittedText(in range: TerminalTextRange, with text: String) {
            guard let view else { return }
            _ = TerminalDictationInput.claimHypothesis()
            let tailRange = document.committedRange(of: NSRange(location: range.location, length: range.length))

            TerminalDebugLog.log(
                .input,
                "replace committed range=\(TerminalDebugLog.describe(tailRange)) tail=\(committedTail.length) text=\(TerminalDebugLog.describe(text))",
            )

            view.inputDelegate?.textWillChange(view)
            view.inputDelegate?.selectionWillChange(view)

            let edit = committedTail.replace(tailRange, with: text)
            applyCommittedEdit {
                for _ in 0 ..< edit.deletions {
                    view.sendInputKey(TerminalKeyPress(.backspace))
                }
                sendTypedText(edit.typed, to: view)
            }
            if edit.typed.contains(where: \.isNewline) {
                committedTail.clear()
            }
            view.refreshInputAccessoryContent()

            view.inputDelegate?.selectionDidChange(view)
            view.inputDelegate?.textDidChange(view)
        }

        /// 不在组字时按了退格：留着那一段就跟着删掉最后一个字符，文档和终端那一行保持一致。
        func performBackspace(_ send: () -> Void) {
            guard let view, !committedTail.isEmpty else {
                send()
                return
            }
            view.inputDelegate?.textWillChange(view)
            view.inputDelegate?.selectionWillChange(view)
            committedTail.removeLast()
            applyCommittedEdit(send)
            view.inputDelegate?.selectionDidChange(view)
            view.inputDelegate?.textDidChange(view)
        }

        /// 终端那一行被别的输入改了（按键、粘贴、失焦）：清掉已上屏的那一段。
        /// 听写进行中清掉会让 UIKit 取消这次听写——用户确实做了别的事。
        func resetCommittedText() {
            guard !isApplyingCommittedEdit, !committedTail.isEmpty, let view else { return }
            TerminalDebugLog.log(.input, "reset committed tail=\(committedTail.length)")
            view.inputDelegate?.textWillChange(view)
            view.inputDelegate?.selectionWillChange(view)
            committedTail.clear()
            view.inputDelegate?.selectionDidChange(view)
            view.inputDelegate?.textDidChange(view)
        }

        func setMarkedText(_ text: String?, selectedRange: NSRange) {
            guard let view else { return }
            TerminalDebugLog.log(
                .ime,
                "setMarkedText text=\(TerminalDebugLog.describe(text)) selected=\(TerminalDebugLog.describe(selectedRange))",
            )

            #if !targetEnvironment(macCatalyst)
                if let text, !text.isEmpty, view.stickyModifiers.hasActiveModifiers {
                    performTextEdit(notifySelection: shouldNotifySelectionChange) { view in
                        markedTextState.clear()
                        view.surface?.preedit("")
                        _ = view.handleStickyMarkedText(text)
                    }
                    return
                }
            #endif

            view.dismissTouchSelection()
            performTextEdit(notifySelection: true) { view in
                markedTextState.setMarkedText(text, selectedRange: selectedRange)
                view.surface?.preedit(markedTextState.text ?? "")
            }
        }

        func unmarkText() {
            guard view != nil else { return }
            let committedText = markedTextState.text
            TerminalDebugLog.log(.ime, "unmarkText committed=\(TerminalDebugLog.describe(committedText))")
            performTextEdit(notifySelection: shouldNotifySelectionChange) { view in
                markedTextState.clear()
                view.surface?.preedit("")
                if let committedText, !committedText.isEmpty {
                    sendCommittedText(committedText, to: view)
                }
            }
        }

        func markedTextRange() -> TerminalTextRange? {
            guard markedTextState.hasMarkedText else { return nil }
            return TerminalTextRange(
                location: document.position(ofMarkedOffset: markedTextState.markedRange.location),
                length: markedTextState.markedRange.length,
            )
        }

        func selectedTextRange() -> TerminalTextRange {
            TerminalTextRange(
                location: document.position(ofMarkedOffset: markedTextState.selectedRange.location),
                length: markedTextState.selectedRange.length,
            )
        }

        func setSelectedTextRange(_ range: UITextRange?) {
            let clampedRange = if let range = range as? TerminalTextRange {
                document.markedRange(of: NSRange(location: range.location, length: range.length))
            } else {
                NSRange(location: 0, length: 0)
            }
            guard markedTextState.selectedRange != clampedRange else { return }
            TerminalDebugLog.log(.ime, "setSelectedTextRange range=\(TerminalDebugLog.describe(clampedRange))")
            if let view { view.inputDelegate?.selectionWillChange(view) }
            markedTextState.setMarkedText(markedTextState.text, selectedRange: clampedRange)
            if let view { view.inputDelegate?.selectionDidChange(view) }
        }

        func text(in range: TerminalTextRange) -> String? {
            let document = document
            guard range.location >= 0, range.length >= 0, range.location + range.length <= document.length else {
                return nil
            }
            let nsRange = NSRange(location: range.location, length: range.length)
            guard let marked = markedTextState.text(in: document.markedRange(of: nsRange)) else { return nil }
            return (committedTail.text(in: document.committedRange(of: nsRange)) ?? "") + marked
        }

        func deleteBackwardInMarkedText() -> Bool {
            guard view != nil, markedTextState.hasMarkedText else { return false }
            TerminalDebugLog.log(
                .ime,
                "deleteBackwardInMarkedText selected=\(TerminalDebugLog.describe(markedTextState.selectedRange))",
            )
            performTextEdit(notifySelection: shouldNotifySelectionChange) { view in
                _ = markedTextState.deleteBackward()
                view.surface?.preedit(markedTextState.text ?? "")
            }
            return true
        }

        func notifyGeometryDidChange(reason: String) {
            guard let view else { return }
            TerminalDebugLog.log(
                .ime,
                "notifyGeometryDidChange reason=\(reason) selected=\(TerminalDebugLog.describe(markedTextState.selectedRange)) documentLength=\(markedTextState.documentLength) marked=\(hasMarkedText)",
            )
            view.inputDelegate?.selectionWillChange(view)
            view.inputDelegate?.selectionDidChange(view)
            if view.isFirstResponder {
                view.reloadInputViews()
            }
        }

        private var shouldNotifySelectionChange: Bool {
            hasMarkedText
                || !committedTail.isEmpty
                || markedTextState.selectedRange.location != 0
                || markedTextState.selectedRange.length != 0
        }

        private func performTextEdit(
            notifySelection: Bool,
            _ body: (UITerminalView) -> Void,
        ) {
            guard let view else { return }
            view.inputDelegate?.textWillChange(view)
            if notifySelection { view.inputDelegate?.selectionWillChange(view) }
            body(view)
            view.refreshInputAccessoryContent()
            if notifySelection { view.inputDelegate?.selectionDidChange(view) }
            view.inputDelegate?.textDidChange(view)
        }
    }
#endif
