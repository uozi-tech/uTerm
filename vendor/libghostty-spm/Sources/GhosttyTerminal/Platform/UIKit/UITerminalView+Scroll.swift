//
//  UITerminalView+Scroll.swift
//  libghostty-spm
//

#if canImport(UIKit)
    import CoreGraphics
    import Foundation
    import GhosttyKit
    import QuartzCore
    import UIKit
    import UIKit.UIGestureRecognizerSubclass

    /// Pan recognizer accepting only wheel and trackpad scroll events.
    final class TerminalScrollWheelGestureRecognizer: UIPanGestureRecognizer {
        override init(target: Any?, action: Selector?) {
            super.init(target: target, action: action)
            allowedScrollTypesMask = [.continuous, .discrete]
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
        }

        override func shouldReceive(_ event: UIEvent) -> Bool {
            event.type == .scroll
        }
    }

    /// The touch pan, which also knows what its finger did before it began.
    final class TerminalTouchPanGestureRecognizer: UIPanGestureRecognizer {
        private var landedTouches = 0
        private var landingInWindow: CGPoint = .zero
        /// When the finger had gone far enough for a pan, by the touch's own time.
        private var recognizableAt: TimeInterval?

        /// How long ago the finger had gone far enough for a pan, this one or another on the same touches.
        var recognitionDelay: TimeInterval {
            recognizableAt.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
        }

        /// The finger's way since it landed, up to `point`; nil when more than one landed.
        func fingerTravel(to point: CGPoint, in view: UIView) -> CGPoint? {
            guard landedTouches == 1 else { return nil }
            let landing = view.convert(landingInWindow, from: nil)
            return CGPoint(x: point.x - landing.x, y: point.y - landing.y)
        }

        /// What the translation leaves out if the pan, which begins now, is late; zero when more than one finger landed.
        func untoldTravel(in view: UIView) -> CGPoint {
            fingerTravel(to: location(in: view), in: view).map {
                TerminalTouchPanTravel.untold(by: translation(in: view), of: $0, delay: recognitionDelay)
            } ?? .zero
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            landedTouches += touches.count
            landingInWindow = touches.first?.location(in: nil) ?? .zero
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesMoved(touches, with: event)
            guard recognizableAt == nil, landedTouches == 1, let touch = touches.first else { return }
            // A busy main thread gets the finger's moves merged into one or two; what was merged still has its times.
            recognizableAt = (event.coalescedTouches(for: touch) ?? [touch]).first {
                let point = $0.location(in: nil)
                return hypot(point.x - landingInWindow.x, point.y - landingInWindow.y)
                    >= TerminalTouchPanTravel.recognitionDistance
            }?.timestamp
        }

        override func reset() {
            super.reset()
            landedTouches = 0
            recognizableAt = nil
        }
    }

    struct MomentumScrollState {
        var displayLink: CADisplayLink?
        var velocity: CGPoint = .zero
        var scrollsLocally = false
        var localRow: CGFloat = 0
        var panIsActive = false
        var settleToken = 0
        // uTerm 本地补丁（抓鼠标的程序松手后的惯性）：这段惯性的位移是不是按行报给程序的（起惯性那一刻定），
        // 以及它慢到多少 pt/s 就停（见 startMomentumScrolling）。
        var reportsToProgram = false
        var stopSpeed: CGFloat = 50
    }

    extension UITerminalView {
        static let scrollMovingDelta: Double = 3
        static let scrollFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

        @objc func handleScrollWheelGesture(_ gesture: UIPanGestureRecognizer) {
            guard pointer.session.reported == nil else { return }
            switch gesture.state {
            case .began:
                dismissTouchSelection(restoringViewport: false)
                stopMomentumScrolling(settle: .none)
                core.scrollSettler.hold()
            case .changed:
                core.scrollSettler.hold()
            case .ended:
                break
            case .cancelled, .failed:
                core.scrollSettler.release(followingTravel: false)
                return
            default:
                return
            }
            defer {
                if gesture.state == .ended {
                    let settler = core.scrollSettler
                    settler.release(
                        after: TerminalSmoothScrollSettler.idleDelay,
                        followingTravel: abs(settler.lastTravel) >= Self.scrollMovingDelta,
                    )
                }
            }

            let translation = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            TerminalDebugLog.log(
                .input,
                "scroll wheel translation=\(String(format: "%.2f", translation.x))x\(String(format: "%.2f", translation.y))",
            )

            // Update mouse_pos first so Ghostty attaches modifiers and targets the cell under the pointer.
            let point = pointer.lastLocation ?? gesture.location(in: self)
            sendPointerPosition(at: point, remember: pointer.lastLocation == nil)

            // Always precision: UIKit delivers even discrete notches as point translations, not line counts.
            let scrollMods = TerminalScrollModifiers(precision: true)
            let pixels = TerminalScrollDistance.scrollPixels(for: translation, displayScale: resolvedDisplayScale())
            if pixels.x == 0, pixels.y == 0 { return }
            surface?.sendMouseScroll(x: Double(pixels.x), y: Double(pixels.y), mods: scrollMods.rawValue)
        }

        // uTerm 本地补丁：参数保留 `UIPanGestureRecognizer`（上游收窄成 `TerminalTouchPanGestureRecognizer`），
        // 避免探针单测经 `perform(NSSelectorFromString("handleTouchScrollGesture:"), with: fakePan)` 传入假手势时在
        // ObjC 桥接层强转崩溃；真手势仍是 `TerminalTouchPanGestureRecognizer`，在 `scrollTouchTravel` 里条件强转。
        @objc func handleTouchScrollGesture(_ gesture: UIPanGestureRecognizer) {
            #if !targetEnvironment(macCatalyst)
                if usesInlineTextSelection {
                    if gesture.state == .began {
                        touchSelection.active?.panUsesSelection = gesture.numberOfTouches == 1
                        momentumScroll.scrollsLocally = gesture.numberOfTouches == 2
                        momentumScroll.localRow = CGFloat(touchViewportOffset)
                    }
                    if touchSelection.active?.panUsesSelection == true {
                        handleTouchSelectionPan(gesture)
                        return
                    }
                }
            #endif
            switch gesture.state {
            case .began:
                guard pointer.session.reported == nil else { return }
                #if targetEnvironment(macCatalyst)
                    if surface?.isMouseCaptured == true {
                        sendPointerPosition(at: gesture.location(in: self), remember: false)
                    }
                #else
                    softwareKeyboard.tapCandidateArmed = false
                #endif
                if !usesInlineTextSelection {
                    dismissTouchSelection(restoringViewport: false)
                }
                TerminalDebugLog.log(.input, "touch scroll began")
                stopMomentumScrolling(settle: momentumScroll.scrollsLocally ? .now : .none)
                momentumScroll.panIsActive = true
                momentumScroll.settleToken += 1
                core.scrollSettler.hold()
                scrollTouchTravel(of: gesture, at: .began)

            case .changed:
                guard pointer.session.reported == nil else { return }
                scrollTouchTravel(of: gesture, at: .changed)

            case .ended:
                momentumScroll.panIsActive = false
                guard pointer.session.reported == nil else { return }
                // Read first: setting the translation is documented to reset it.
                let velocity = gesture.velocity(in: self)
                scrollTouchTravel(of: gesture, at: .ended)
                TerminalDebugLog.log(
                    .input,
                    "touch scroll ended velocity=\(String(format: "%.2f", velocity.x))x\(String(format: "%.2f", velocity.y))",
                )
                #if targetEnvironment(macCatalyst)
                    let glides = surface?.isMouseCaptured != true
                #else
                    // uTerm 本地补丁：程序抓着鼠标（Claude 的全屏界面、tmux / vim 开 mouse）时松手也起惯性，
                    // 按行报给程序（见 startMomentumScrolling）。上游在这里拦掉，手指一离屏就停。
                    let glides = true
                #endif
                if glides {
                    startMomentumScrolling(velocity: velocity)
                }
                if momentumScroll.displayLink == nil {
                    core.scrollSettler.release(followingTravel: false)
                }

            case .cancelled, .failed:
                TerminalDebugLog.log(.input, "touch scroll cancelled")
                momentumScroll.panIsActive = false
                stopMomentumScrolling(settle: .none)
                core.scrollSettler.release(followingTravel: false)

            default:
                break
            }
        }

        private func scrollTouchTravel(
            of gesture: UIPanGestureRecognizer,
            at report: TerminalTouchPanTravel.Report,
        ) {
            var translation = gesture.translation(in: self)
            if report == .began, surface?.isMouseCaptured != true,
               let touchPan = gesture as? TerminalTouchPanGestureRecognizer
            {
                let untold = touchPan.untoldTravel(in: self)
                translation.x += untold.x
                translation.y += untold.y
            }
            guard let travel = TerminalTouchPanTravel.taken(translation, at: report) else { return }
            gesture.setTranslation(.zero, in: self)
            TerminalDebugLog.log(
                .input,
                "touch scroll \(report) translation=\(String(format: "%.2f", travel.x))x\(String(format: "%.2f", travel.y))",
            )
            if usesInlineTextSelection, !momentumScroll.scrollsLocally {
                sendPointerPosition(at: gesture.location(in: self))
            }
            core.scrollSettler.hold()
            scrollTouchContent(by: travel, momentum: .none)
        }

        func scrollTouchContent(by delta: CGPoint, momentum: TerminalScrollModifiers.Momentum) {
            if usesInlineTextSelection, momentumScroll.scrollsLocally {
                guard let metrics = surface?.size(), let bar = core.bridge.scrollbar else { return }
                let cellHeight = CGFloat(metrics.cellHeightPixels) / resolvedDisplayScale()
                guard cellHeight > 0 else { return }
                momentumScroll.localRow = min(
                    max(0, CGFloat(bar.total) - CGFloat(bar.len)),
                    max(0, momentumScroll.localRow - delta.y / cellHeight),
                )
                _ = surface?.scrollToRow(UInt(momentumScroll.localRow.rounded()))
                core.requestImmediateTick()
                return
            }
            let pixels = TerminalScrollDistance.scrollPixels(for: delta, displayScale: resolvedDisplayScale())
            let mods = TerminalScrollModifiers(precision: true, momentum: momentum)
            surface?.sendMouseScroll(x: Double(pixels.x), y: Double(pixels.y), mods: mods.rawValue)
            // uTerm 本地补丁：给回归测试逐帧读（`UTermScrollTrace`，关着时不记）。
            if momentum == .none, pixels.y != 0 { UTermScrollTrace.record("drag", Double(pixels.y)) }
            if let bar = core.bridge.scrollbar { UTermScrollTrace.record("row", Double(bar.offset)) }
        }

        /// uTerm 本地补丁：现在的位移是不是按行报给程序（程序抓着鼠标，且不是双指的本地整行滚动）。
        private var scrollReportsToProgram: Bool {
            !(usesInlineTextSelection && momentumScroll.scrollsLocally) && surface?.isMouseCaptured == true
        }

        func startMomentumScrolling(velocity: CGPoint) {
            var velocity = velocity
            var stopSpeed: CGFloat = 50
            // uTerm 本地补丁（抓鼠标的程序松手后的惯性）：位移交给引擎，引擎每攒够一格就给程序报一次滚轮，画面由程序自己
            // 一行一行地重画，和 Mac 触控板的惯性滚动是一回事。和别的惯性（备用屏、没有回滚、双指本地滚动）有三处不同：
            // - 滑得近：距离是 UIScrollView `.normal` 的 `UTermScrollTrace.programMomentumTravel` 倍（四分之一，见 momentumScrollFrame）。
            //   照 `.normal` 滑时 user 觉得太远：整行整行跳的画面跟不住眼睛，程序一次滚轮也可能不止滚一行；
            // - 只留主方向：横向那点速度攒够一格会被报成横向滚轮；
            // - 慢到两行相隔 0.15 s 以上就停：一行一跳的画面，收尾那几下零星的跳比早点停难看
            //  （按 50 pt/s 那条线，13 pt 的行高最后几行要隔 0.26 s 才跳一下）。抬手速度不到这条线的不起惯性。
            let reports = scrollReportsToProgram
            if reports {
                let vertical = abs(velocity.y) >= abs(velocity.x)
                if vertical { velocity.x = 0 } else { velocity.y = 0 }
                if let metrics = surface?.size() {
                    let cell = CGFloat(vertical ? metrics.cellHeightPixels : metrics.cellWidthPixels) / resolvedDisplayScale()
                    stopSpeed = max(stopSpeed, cell / 0.15)
                }
            }
            guard abs(velocity.x) > stopSpeed || abs(velocity.y) > stopSpeed else { return }

            momentumScroll.velocity = velocity
            momentumScroll.reportsToProgram = reports
            momentumScroll.stopSpeed = stopSpeed
            TerminalDebugLog.log(
                .input,
                "momentum start velocity=\(String(format: "%.2f", velocity.x))x\(String(format: "%.2f", velocity.y))",
            )
            scrollTouchContent(by: .zero, momentum: .began)

            let link = CADisplayLink(target: self, selector: #selector(momentumScrollFrame(_:)))
            link.preferredFrameRateRange = Self.scrollFrameRateRange
            link.add(to: .main, forMode: .common)
            momentumScroll.displayLink = link
        }

        @objc func momentumScrollFrame(_ link: CADisplayLink) {
            // uTerm 本地补丁：位移的去向途中变了（起的时候程序抓着鼠标，现在它放开了，比如退出了全屏界面；或者反过来），
            // 惯性到此为止。接着走的话，本来报给程序的速度会拿去滚视口，或者本来滚视口的速度变成一串滚轮报给刚起来的程序。
            if momentumScroll.reportsToProgram != scrollReportsToProgram {
                stopMomentumScrolling()
                return
            }
            let dt = link.targetTimestamp - link.timestamp
            // uTerm 本地补丁：减速按 UIScrollView 的 `.normal`（每毫秒 0.998），和系统滚动甩出去的距离、收尾一致。
            // 上游是每 1/60 s 0.92，摩擦大得多，甩一下只滑出去四成。按帧时长缩放，60 / 120 Hz 一样远。
            // 报给程序的那种惯性再按 `programMomentumTravel` 缩短距离（距离和减速率成反比）。
            let travel = momentumScroll.reportsToProgram ? max(0.05, UTermScrollTrace.programMomentumTravel) : 1
            let decay = CGFloat(pow(0.998, dt * 1000 / travel))
            momentumScroll.velocity.x *= decay
            momentumScroll.velocity.y *= decay

            let deltaX = momentumScroll.velocity.x * dt
            let deltaY = momentumScroll.velocity.y * dt

            let stopSpeed = momentumScroll.stopSpeed
            if abs(momentumScroll.velocity.x) < stopSpeed, abs(momentumScroll.velocity.y) < stopSpeed {
                stopMomentumScrolling(settle: .none)
                core.scrollSettler.release(followingTravel: true)
                return
            }

            TerminalDebugLog.log(
                .input,
                "momentum frame velocity=\(String(format: "%.2f", momentumScroll.velocity.x))x\(String(format: "%.2f", momentumScroll.velocity.y)) delta=\(String(format: "%.2f", deltaX))x\(String(format: "%.2f", deltaY))",
            )
            UTermScrollTrace.record("momentum", Double(deltaY * resolvedDisplayScale()))
            scrollTouchContent(by: CGPoint(x: deltaX, y: deltaY), momentum: .changed)
        }

        func stopMomentumScrolling(sendTerminalEndEvent: Bool = true, settle: ScrollSettle = .now) {
            #if !targetEnvironment(macCatalyst)
                if settle != ScrollSettle.none {
                    systemScrollStop()
                }
            #endif
            if momentumScroll.displayLink != nil {
                TerminalDebugLog.log(.input, "momentum stop")
                if sendTerminalEndEvent {
                    scrollTouchContent(by: .zero, momentum: .none)
                }
                momentumScroll.displayLink?.invalidate()
                momentumScroll.displayLink = nil
                momentumScroll.velocity = .zero
            }
            switch settle {
            case .none: break
            case .later: settleScrollSoon()
            case .now: settleScrollNow()
            case .pointer: settleScrollForPointer()
            }
        }
    }
#endif
