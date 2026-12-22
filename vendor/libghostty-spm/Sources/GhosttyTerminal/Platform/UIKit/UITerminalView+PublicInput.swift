//
//  UITerminalView+PublicInput.swift
//  libghostty-spm
//
//  Public wrappers around TerminalSurface input and navigation actions.
//

#if canImport(UIKit)
    import UIKit

    public extension UITerminalView {
        /// Make this view the first responder, reporting whether keyboard
        /// focus was actually acquired. Fails (returns false) while the view
        /// is not in a window; ``TerminalViewState/requestFocus()`` retries
        /// then on window attach.
        @discardableResult
        func acquireProgrammaticFocus() -> Bool {
            guard window != nil else { return false }
            if isFirstResponder {
                return true
            }
            return becomeFirstResponder()
        }

        /// uTerm 本地补丁：宿主绕过这个视图往终端写了字节（自己的粘贴、快捷短语）时调它，
        /// 清掉听写还可能改写的那段字——终端那一行已经不是它记的样子了。
        func resetRewritableTextInput() {
            inputHandler.resetCommittedText()
        }

        /// Paste text into the terminal. This is the text path: a program
        /// that enabled bracketed paste receives it framed as a paste, so a
        /// `\r` in it is a pasted character, not Enter. Keystrokes go
        /// through ``sendKey(_:)``. False with no surface yet.
        @discardableResult
        func paste(text: String) -> Bool {
            dismissTouchSelection()
            inputHandler.resetCommittedText()
            return surface?.paste(text: text) ?? false
        }

        /// Paste text through paste protection — see
        /// ``TerminalSurface/pasteWithProtection(text:)``. False with no
        /// surface yet.
        @discardableResult
        func pasteWithProtection(text: String) -> Bool {
            dismissTouchSelection()
            inputHandler.resetCommittedText()
            return surface?.pasteWithProtection(text: text) ?? false
        }

        /// Presses and releases a key, as if typed on a hardware keyboard —
        /// see ``TerminalSurface/sendKey(_:)``. Armed sticky Ctrl/Alt/Cmd
        /// apply to the key and are spent by it, as on the bundled accessory
        /// bar. Cmd+C copies an inline selection; ordinary input clears it
        /// and commits any open IME composition. False with no surface yet.
        @discardableResult
        func sendKey(_ press: TerminalKeyPress) -> Bool {
            guard surface != nil else { return false }
            var press = press
            #if !targetEnvironment(macCatalyst)
                press.modifiers.formUnion(stickyModifiers.consumeForNextKey())
            #endif
            return sendInputKey(press)
        }
    }
#endif
