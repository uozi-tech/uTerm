//
//  AppTerminalView+Input.swift
//  libghostty-spm
//
//  Created by Lakr233 on 2026/3/17.
//

#if !canImport(UIKit) && canImport(AppKit)
    import AppKit
    import CoreGraphics
    import Foundation
    import GhosttyKit

    struct PointerSelectionState {
        var pendingSelectionMenuPoint: CGPoint?
        /// uTerm patch: last surface point a pointer event reported (nil once
        /// the pointer left the view), for re-reporting it when ⌘ changes.
        var lastSurfacePoint: CGPoint?
    }

    extension AppTerminalView {
        static let smoothScrollLiftDelay: TimeInterval = 0.08
        /// Minimum speed (pt/s) considered moving on finger lift.
        static let smoothScrollMovingSpeed: Double = 30

        override open func keyDown(with event: NSEvent) {
            inputHandler.handleKeyDown(with: event)
        }

        override open func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.type == .keyDown,
                  window?.firstResponder === self,
                  let surface
            else { return false }

            if keyIsBinding(event, on: surface) {
                keyDown(with: event)
                return true
            }

            let equivalent: String
            switch event.charactersIgnoringModifiers {
            case "\r":
                guard event.modifierFlags.contains(.control) else { return false }
                equivalent = "\r"

            case "/":
                guard event.modifierFlags.contains(.control),
                      event.modifierFlags.isDisjoint(with: [.shift, .command, .option])
                else { return false }
                equivalent = "_"

            default:
                if event.timestamp == 0 { return false }
                if !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.control) {
                    lastPerformKeyEvent = nil
                    return false
                }
                if lastPerformKeyEvent == event.timestamp {
                    lastPerformKeyEvent = nil
                    equivalent = event.characters ?? ""
                    break
                }
                lastPerformKeyEvent = event.timestamp
                return false
            }

            guard let translatedEvent = NSEvent.keyEvent(
                with: .keyDown,
                location: event.locationInWindow,
                modifierFlags: event.modifierFlags,
                timestamp: event.timestamp,
                windowNumber: event.windowNumber,
                context: nil,
                characters: equivalent,
                charactersIgnoringModifiers: equivalent,
                isARepeat: event.isARepeat,
                keyCode: event.keyCode,
            ) else { return false }

            keyDown(with: translatedEvent)
            return true
        }

        override open func keyUp(with event: NSEvent) {
            inputHandler.handleKeyUp(with: event)
        }

        override open func flagsChanged(with event: NSEvent) {
            inputHandler.handleFlagsChanged(with: event)
            // uTerm patch: pressing ⌘ over a link while a program captures the
            // mouse. Ghostty only looks for links on a mouse move then
            // (`linkMods`), so report the pointer again with ⌘ held. A report
            // at the same spot is dropped as a phantom move, hence the nudge.
            // Only when ⌘ itself went down or up (kVK_Command / RightCommand):
            // with any other modifier the two moves reach a program tracking
            // pointer motion (`?1003h`, at a cell edge or under `?1016h`) as
            // mouse reports around the key — Ctrl+S arrived at Claude Code as
            // `CSI <51;x;yM` twice, the key, then `CSI <35;x;yM` twice.
            guard event.keyCode == 0x37 || event.keyCode == 0x36 else { return }
            if surface?.isMouseCaptured == true, let point = pointer.lastSurfacePoint {
                let mods = linkMods(event.modifierFlags)
                surface?.sendMousePos(x: point.x + 1, y: point.y, mods: mods)
                surface?.sendMousePos(x: point.x, y: point.y, mods: mods)
            }
        }

        /// uTerm patch: ⌘-click opens a link even while a program (Claude Code,
        /// vim, tmux) captures the mouse, as in Terminal.app and iTerm2.
        /// Ghostty only lets links through mouse capture with Shift held, so
        /// ⌘ without Shift is passed on as ⌘⇧ for left-button and pointer
        /// events: Ghostty strips the Shift again before matching links and
        /// keeps the click from the program. Without capture nothing changes.
        func linkMods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
            let mods = TerminalInputModifiers(from: flags).ghosttyMods
            guard flags.contains(.command), !flags.contains(.shift), surface?.isMouseCaptured == true else { return mods }
            return ghostty_input_mods_e(mods.rawValue | GHOSTTY_MODS_SHIFT.rawValue)
        }

        override open func doCommand(by _: Selector) {
            if let last = lastPerformKeyEvent,
               let current = NSApp.currentEvent,
               last == current.timestamp
            {
                NSApp.sendEvent(current)
                return
            }
            inputHandler.didInterpretCommand = true
        }

        @IBAction open func copy(_: Any?) {
            _ = copySelectedTextToPasteboard()
        }

        @IBAction open func paste(_: Any?) {
            if let text = NSPasteboard.general.string(forType: .string) {
                TerminalDebugLog.log(
                    .input,
                    "paste binding bytes=\(text.utf8.count) lines=\(TerminalInputText.lineCount(in: text))",
                )
            }
            _ = surface?.performBindingAction("paste_from_clipboard")
        }

        @IBAction override open func selectAll(_: Any?) {
            _ = surface?.performBindingAction("select_all")
        }

        /// The surface's top-left origin, as `mousePoint(from:)` sends it:
        /// with the part of a row a viewport resting between rows is drawn
        /// above the engine's rows (`pointerRowOffset`).
        func surfacePoint(_ point: NSPoint) -> CGPoint {
            CGPoint(x: point.x, y: bounds.height - point.y + pointerRowOffset)
        }

        func mousePoint(from event: NSEvent) -> CGPoint {
            surfacePoint(convert(event.locationInWindow, from: nil))
        }

        /// `TerminalSurfaceCoordinator.pointerRowOffsetPixels`, in points.
        var pointerRowOffset: CGFloat {
            let pixels = core.pointerRowOffsetPixels
            guard pixels != 0 else { return 0 }
            return CGFloat(pixels) / (window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        }

        private func sendMouseButton(
            _ button: ghostty_input_mouse_button_e,
            pressed: Bool,
            event: NSEvent,
        ) {
            if pressed {
                window?.makeFirstResponder(self)
                // Settle fractional smooth-scroll offset before hit testing.
                core.settleScrollForPointer()
                if button == GHOSTTY_MOUSE_LEFT {
                    pointer.pendingSelectionMenuPoint = nil
                }
            }
            let point = mousePoint(from: event)
            // uTerm patch: ⌘-click links under mouse capture, left button only (`linkMods`).
            let mods = button == GHOSTTY_MOUSE_LEFT
                ? linkMods(event.modifierFlags)
                : TerminalInputModifiers(from: event.modifierFlags).ghosttyMods
            surface?.sendMousePos(x: point.x, y: point.y, mods: mods)
            surface?.sendMouseButton(
                state: pressed ? GHOSTTY_MOUSE_PRESS : GHOSTTY_MOUSE_RELEASE,
                button: button,
                mods: mods,
            )
        }

        func beginSecondaryPress(at point: CGPoint, mods: ghostty_input_mods_e) {
            window?.makeFirstResponder(self)
            core.settleScrollForPointer()
            surface?.sendMousePos(x: point.x, y: point.y, mods: mods)
            if let menuPoint = selectionMenuPoint(at: point) {
                pointer.pendingSelectionMenuPoint = menuPoint
                return
            }
            surface?.sendMouseButton(state: GHOSTTY_MOUSE_PRESS, button: GHOSTTY_MOUSE_RIGHT, mods: mods)
        }

        func endSecondaryPress(at point: CGPoint, mods: ghostty_input_mods_e) -> Bool {
            surface?.sendMousePos(x: point.x, y: point.y, mods: mods)
            if pointer.pendingSelectionMenuPoint != nil {
                pointer.pendingSelectionMenuPoint = nil
                return true
            }
            surface?.sendMouseButton(state: GHOSTTY_MOUSE_RELEASE, button: GHOSTTY_MOUSE_RIGHT, mods: mods)
            return false
        }

        override open func mouseDown(with event: NSEvent) {
            sendMouseButton(GHOSTTY_MOUSE_LEFT, pressed: true, event: event)
        }

        override open func mouseUp(with event: NSEvent) {
            sendMouseButton(GHOSTTY_MOUSE_LEFT, pressed: false, event: event)
        }

        override open func rightMouseDown(with event: NSEvent) {
            beginSecondaryPress(
                at: mousePoint(from: event),
                mods: TerminalInputModifiers(from: event.modifierFlags).ghosttyMods,
            )
        }

        override open func rightMouseUp(with event: NSEvent) {
            if endSecondaryPress(
                at: mousePoint(from: event),
                mods: TerminalInputModifiers(from: event.modifierFlags).ghosttyMods,
            ) {
                NSMenu.popUpContextMenu(selectionContextMenu(), with: event, for: self)
            }
        }

        override open func menu(for event: NSEvent) -> NSMenu? {
            selectionMenuPoint(at: mousePoint(from: event)) != nil
                ? selectionContextMenu()
                : super.menu(for: event)
        }

        override open func otherMouseDown(with event: NSEvent) {
            sendMouseButton(GHOSTTY_MOUSE_MIDDLE, pressed: true, event: event)
        }

        override open func otherMouseUp(with event: NSEvent) {
            sendMouseButton(GHOSTTY_MOUSE_MIDDLE, pressed: false, event: event)
        }

        override open func mouseMoved(with event: NSEvent) {
            let point = mousePoint(from: event)
            pointer.lastSurfacePoint = point
            surface?.sendMousePos(x: point.x, y: point.y, mods: linkMods(event.modifierFlags))
        }

        /// Ghostty clears link hover only on a negative position; skipped mid-drag.
        override open func mouseExited(with event: NSEvent) {
            guard NSEvent.pressedMouseButtons == 0 else { return }
            pointer.lastSurfacePoint = nil
            let mods = TerminalInputModifiers(from: event.modifierFlags).ghosttyMods
            surface?.sendMousePos(x: -1, y: -1, mods: mods)
        }

        override open func mouseDragged(with event: NSEvent) {
            mouseMoved(with: event)
        }

        override open func rightMouseDragged(with event: NSEvent) {
            mouseMoved(with: event)
        }

        override open func otherMouseDragged(with event: NSEvent) {
            mouseMoved(with: event)
        }

        override open func scrollWheel(with event: NSEvent) {
            smoothScrollWillScroll(event)
            defer { smoothScrollDidScroll(event) }
            let scrollMods = TerminalScrollModifiers(
                precision: event.hasPreciseScrollingDeltas,
                momentum: TerminalScrollModifiers.momentumFrom(phase: event.momentumPhase),
            )
            // Precise deltas are points (Ghostty expects pixels); wheel notches are unscaled lines.
            var delta = CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
            if event.hasPreciseScrollingDeltas {
                delta = TerminalScrollDistance.scrollPixels(
                    for: delta,
                    displayScale: CGFloat(currentScaleFactor()),
                )
            }
            surface?.sendMouseScroll(x: Double(delta.x), y: Double(delta.y), mods: scrollMods.rawValue)
        }

        func smoothScrollWillScroll(_ event: NSEvent) {
            guard event.hasPreciseScrollingDeltas else { return }
            if !event.phase.isDisjoint(with: [.mayBegin, .began]) {
                core.scrollSettler.touchDown(moving: smoothScrollIsMoving)
            }
            let gesture: NSEvent.Phase = [.mayBegin, .began, .changed, .stationary]
            if !event.phase.isDisjoint(with: gesture) || !event.momentumPhase.isDisjoint(with: [.began, .changed]) {
                core.scrollSettler.hold()
            }
        }

        func smoothScrollDidScroll(_ event: NSEvent) {
            guard event.hasPreciseScrollingDeltas else { return }
            let settler = core.scrollSettler
            if !event.momentumPhase.isDisjoint(with: [.ended, .cancelled]) {
                settler.release(followingTravel: true)
            } else if event.phase.contains(.ended) {
                let moving = smoothScrollIsMoving
                settler.release(after: moving ? 0 : Self.smoothScrollLiftDelay, followingTravel: moving)
            } else if event.phase.contains(.cancelled) {
                settler.release(followingTravel: settler.touchFollowsTravel || smoothScrollIsMoving)
            }
        }

        private var smoothScrollIsMoving: Bool {
            abs(core.scrollSettler.velocity()) >= Self.smoothScrollMovingSpeed * currentScaleFactor()
        }

        private func keyIsBinding(_ event: NSEvent, on surface: TerminalSurface) -> Bool {
            guard let rawSurface = surface.rawValue else { return false }
            var keyEvent = event.buildKeyInput(action: GHOSTTY_ACTION_PRESS)
            var bindingFlags = ghostty_binding_flags_e(rawValue: 0)
            let text = event.characters ?? ""
            return text.withCString { ptr in
                keyEvent.text = ptr
                return ghostty_surface_key_is_binding(rawSurface, keyEvent, &bindingFlags)
            }
        }
    }
#endif
