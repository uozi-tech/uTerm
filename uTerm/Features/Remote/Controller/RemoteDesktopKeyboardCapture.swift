import AppKit
import CoreGraphics

/// 控制另一台 Mac 时截下本机的系统快捷键（⌘Tab、⌘空格、调度中心、⌘W / ⌘Q…）交给画布发过去。
///
/// 这些组合在本机由系统先拿走，窗口根本收不到，只能在事件流入口挂一个键盘事件钩子（`CGEventTap`，
/// 与帘幕暂停本机输入是同一种做法），要「辅助功能」授权。钩子只在屏幕窗口是前台、画布有焦点、
/// 鼠标位于远程画面内、有控制权、用户没关这个开关时挂着；鼠标移出画面或切到别的窗口 / app 立刻摘掉，
/// 绝不扣住整台机器的键盘。
///
/// 永远留在本机、不透传给远端的安全逃生与本机快捷键（Parallels / Moonlight / Jump Desktop 最佳实践）：
/// - `⌃⌥⌘F`：立即切换 / 退出独占全屏（先抬起远端按住的修饰键）；
/// - `⌃⌥⌘Esc`：紧急释放键盘捕获并退出全屏，确保任何时候都不会无法退出；
/// - `⌘⇧3 / 4 / 5 / 6`（含加 `⌃` 存到剪贴板）：留给本机截图，避免远端打开选区截图抢走键盘（2026-11-08）。
@MainActor
final class RemoteDesktopKeyboardCapture {
    /// 永远由本机拦截、不发给远端的逃生 / 全屏控制动作。
    nonisolated enum EscapeAction: Equatable, Sendable {
        /// `⌃⌥⌘F`：立即切换或退出独占全屏。
        case toggleFullScreen
        /// `⌃⌥⌘Esc`：立即退出全屏并释放键盘捕获（回到本机）。
        case releaseInput
    }

    /// 截到的按键（已转成 NSEvent），交给画布照常处理。
    var onKey: ((NSEvent) -> Void)?
    /// 截到本地逃生热键（`⌃⌥⌘F` / `⌃⌥⌘Esc`）时触发，绝不转发给远端。
    var onEscape: ((EscapeAction) -> Void)?
    private(set) var isActive = false
    /// 挂钩子失败（多半是没有「辅助功能」授权）。
    private(set) var failed = false

    // deinit 也要摘：钩子拿的是不持有的 self 指针，主人没调 `set(active: false)` 就释放时，留下的钩子会扣住
    // 整台机器的键盘，下一个按键还会访问已释放的对象。CFRunLoop 的增删可以在任何线程做。
    nonisolated(unsafe) private var tap: CFMachPort?
    nonisolated(unsafe) private var source: CFRunLoopSource?

    deinit {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }

    /// 该不该挂：前台、有焦点、鼠标在远程画面内、能控制、开关开着。纯函数，单测用。
    nonisolated static func shouldCapture(enabled: Bool, appActive: Bool, windowKey: Bool, canvasFocused: Bool,
                                          canControl: Bool, mouseInside: Bool = true) -> Bool {
        enabled && appActive && windowKey && canvasFocused && canControl && mouseInside
    }

    /// 截图快捷键的键码：3、4、5、6（kVK_ANSI_*）。
    nonisolated static let screenshotKeyCodes: Set<Int64> = [0x14, 0x15, 0x17, 0x16]
    /// 逃生热键键码：`kVK_ANSI_F`（0x03）、`kVK_Escape`（0x35）。
    nonisolated static let fullScreenEscapeKeyCode: Int64 = 0x03
    nonisolated static let releaseInputEscapeKeyCode: Int64 = 0x35

    /// 识别本机保留的逃生热键（`⌃⌥⌘F` 切换全屏、`⌃⌥⌘Esc` 紧急释放捕获）。纯函数，单测用。
    nonisolated static func escapeAction(keyCode: Int64, flags: CGEventFlags) -> EscapeAction? {
        let required: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
        guard flags.isSuperset(of: required), !flags.contains(.maskShift) else { return nil }
        switch keyCode {
        case fullScreenEscapeKeyCode: return .toggleFullScreen
        case releaseInputEscapeKeyCode: return .releaseInput
        default: return nil
        }
    }

    /// 这个按键留在本机、不发过去：⌘⇧ + 3 / 4 / 5 / 6，⌃ 有没有都算。纯函数，单测用。
    nonisolated static func staysLocal(keyCode: Int64, flags: CGEventFlags) -> Bool {
        flags.contains(.maskCommand) && flags.contains(.maskShift) && screenshotKeyCodes.contains(keyCode)
    }

    func set(active: Bool) {
        if active { start() } else { stop() }
    }

    private func start() {
        guard tap == nil else { return }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let box = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: Self.callback, userInfo: box) else {
            if !failed {
                AppLogger.info("远程桌面：系统快捷键截取未能建立（没有「辅助功能」授权？）", category: RemoteLog.category)
            }
            failed = true
            return
        }
        failed = false
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        isActive = true
    }

    private func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
        isActive = false
    }

    fileprivate func reenable() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    fileprivate func deliver(_ event: NSEvent) {
        onKey?(event)
    }

    fileprivate func triggerEscape(_ action: EscapeAction) {
        onEscape?(action)
    }

    /// 钩子挂在主线程的 run loop 上，回调就在主线程。截下的按键吞掉（返回 nil），不再给本机。
    private static let callback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else { return Unmanaged.passUnretained(event) }
        let capture = Unmanaged<RemoteDesktopKeyboardCapture>.fromOpaque(userInfo).takeUnretainedValue()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            MainActor.assumeIsolated { capture.reenable() }
            return Unmanaged.passUnretained(event)
        }
        if type == .keyDown || type == .keyUp {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            if let action = escapeAction(keyCode: keyCode, flags: flags) {
                if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    MainActor.assumeIsolated { capture.triggerEscape(action) }
                }
                // 吞掉 keyDown/keyUp，既不发给远端也不让本机发出提示音。
                return nil
            }
            if staysLocal(keyCode: keyCode, flags: flags) {
                return Unmanaged.passUnretained(event)
            }
        }
        // 回调本来就在主线程（钩子挂在主 run loop 上），事件不出这个线程。
        guard let converted = NSEvent(cgEvent: event) else { return Unmanaged.passUnretained(event) }
        nonisolated(unsafe) let ns = converted
        MainActor.assumeIsolated { capture.deliver(ns) }
        return nil
    }
}
