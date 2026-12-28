import AppKit
import SwiftUI

/// 窗口外壳告诉 SwiftUI 内容的事。
@MainActor
@Observable
final class AppWindowState {
    /// 离开 SwiftUI 的 `Scene` 后系统不再更新 `scenePhase`，由窗口的可见状态算出来。
    fileprivate(set) var scenePhase: ScenePhase = .inactive
    @ObservationIgnored fileprivate weak var window: NSWindow?

    func close() { window?.close() }
}

/// 一扇普通窗口：外形、初始位置与大小、记住位置。内容自己画标题栏（`WorkspaceWindowChrome`），这里只把系统标题栏让出来。
final class AppWindowController: NSWindowController, NSWindowDelegate {
    static let restorationKey = "uTerm.windowValue"

    let kind: AppWindowKind
    /// 同类窗口里的第几扇（从 1 起）。只有第一扇记住位置，其余从旁边那扇错开。
    let slot: Int
    var onClose: (() -> Void)?

    private let state = AppWindowState()
    private let restoration: Data?
    private var minSizeObservation: NSKeyValueObservation?

    init(kind: AppWindowKind, slot: Int, neighbor: NSWindow?, restoration: Data?,
         content: (AppWindowState) -> AnyView) {
        self.kind = kind
        self.slot = slot
        self.restoration = restoration
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        if kind.fitsContent { style.remove(.resizable) }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: kind.size), styleMask: style,
                              backing: .buffered, defer: true)
        super.init(window: window)

        window.title = kind.title
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.tabbingMode = .disallowed
        window.collectionBehavior = kind.isSingle && kind.id != "welcome" ? [.auxiliary, .fullScreenAuxiliary]
                                                                          : [.primary, .fullScreenPrimary]
        window.isExcludedFromWindowsMenu = kind.isSingle
        window.identifier = NSUserInterfaceItemIdentifier(kind.id)
        window.isRestorable = kind.isRestorable
        if kind.isRestorable { window.restorationClass = AppWindows.self }
        window.delegate = self
        state.window = window

        // 用 `NSHostingView` 不用 `NSHostingController`：后者在窗口只是藏起来（转入后台、最小化）时也会触发内容的
        // `onDisappear`，终端窗口会在那里收掉会话。
        let hosting = NSHostingView(rootView: content(state))
        hosting.sizingOptions = kind.fitsContent ? [.minSize, .intrinsicContentSize, .maxSize] : [.minSize]
        window.contentView = hosting
        // 内容的最小尺寸会变（解锁后换上正式内容、远程桌面切换样式）。`NSHostingView` 只更新 `contentMinSize`，窗口比它小时
        // 要自己撑大，SwiftUI 的窗口原来会。
        minSizeObservation = window.observe(\.contentMinSize) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.fitToMinimum() }
        }
        place(window, hosting: hosting, neighbor: neighbor)
        updateScenePhase()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 位置

    /// 第一扇用记住的位置，没记过就放在屏幕可见区域正中（SwiftUI 也是正中，`NSWindow.center()` 会偏上）；其余错开。
    private func place(_ window: NSWindow, hosting: NSView, neighbor: NSWindow?) {
        hosting.layoutSubtreeIfNeeded()
        let fitting = hosting.fittingSize
        // 锁屏遮罩没有固定大小，先按默认大小摆，解锁换上内容后再贴合（`fitToMinimum`）。
        let size = kind.fitsContent && fitting == window.contentMinSize ? fitting : NSSize(width: max(kind.size.width, window.contentMinSize.width),
                                                       height: max(kind.size.height, window.contentMinSize.height))
        window.setContentSize(size)
        guard slot == 1 else {
            if let neighbor { window.cascadeTopLeft(from: neighbor.cascadeTopLeft(from: .zero)) }
            return
        }
        // 不让系统恢复的窗口也不记位置：终端、Code 的位置跟布局一起存（`HeldWindowFrame`）。
        if kind.isRestorable { LegacyWindowFrames.adopt(kind: kind.id) }
        if !kind.isRestorable || !window.setFrameUsingName(kind.id), let visible = NSScreen.main?.visibleFrame {
            let size = NSSize(width: min(window.frame.width, visible.width), height: min(window.frame.height, visible.height))
            window.setFrame(NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                                   width: size.width, height: size.height), display: false)
        }
        if kind.isRestorable { window.setFrameAutosaveName(kind.id) }
    }

    /// 顶边不动：比最小尺寸小就向右下撑大；大小跟着内容走的窗口直接贴合，水平方向保持居中。
    private func fitToMinimum() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        let current = window.contentRect(forFrameRect: window.frame).size, minimum = window.contentMinSize
        let size = kind.fitsContent ? minimum : NSSize(width: max(current.width, minimum.width), height: max(current.height, minimum.height))
        guard size != current else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: kind.fitsContent ? window.frame.midX - frame.width / 2 : window.frame.minX,
                               y: window.frame.maxY - frame.height)
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
    }

    // MARK: - NSWindowDelegate

    func window(_ window: NSWindow, willEncodeRestorableState state: NSCoder) {
        if let restoration { state.encode(restoration as NSData, forKey: Self.restorationKey) }
    }

    func windowDidBecomeKey(_ notification: Notification) { updateScenePhase() }
    func windowDidResignKey(_ notification: Notification) { updateScenePhase() }
    func windowDidMiniaturize(_ notification: Notification) { updateScenePhase() }
    func windowDidDeminiaturize(_ notification: Notification) { updateScenePhase() }
    func windowDidChangeOcclusionState(_ notification: Notification) { updateScenePhase() }

    private func updateScenePhase() {
        guard let window else { return }
        // 被别的窗口完全挡住不算后台：内容照常更新，露出来时不用补。
        let phase: ScenePhase = if window.isKeyWindow { .active } else if window.isVisible { .inactive } else { .background }
        if state.scenePhase != phase { state.scenePhase = phase }
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
        onClose = nil
        minSizeObservation = nil
        // 内容的 `onDisappear` 要在视图离开窗口时才触发（终端在那里收会话）。推到下一轮：现在还在窗口自己的关闭流程里。
        // 控制器已经没有别人持有，由这个闭包留到那时。
        DispatchQueue.main.async { self.window?.contentView = NSView() }
    }
}

/// 接过旧版（SwiftUI `WindowGroup`）记住的窗口位置。
///
/// 单实例窗口的键新旧一样（`NSWindow Frame settings`）。多实例的旧键是根视图的**完整类型名**，形如
/// `NSWindow Frame SwiftUI.WindowGroup<SwiftUI.PresentedWindowContent<uTerm.TerminalWindowID, …>>-3-AppWindow-1`，
/// 换个版本就多一条，挑最像最新版的那条。
enum LegacyWindowFrames {
    nonisolated static func adopt(kind: String, in defaults: UserDefaults = .standard) {
        let key = "NSWindow Frame \(kind)"
        guard defaults.object(forKey: key) == nil,
              let legacy = latest(kind: kind, in: defaults.dictionaryRepresentation().keys),
              let frame = defaults.string(forKey: legacy) else { return }
        defaults.set(frame, forKey: key)
    }

    /// 只看每类的第一扇。类型名里带地址的（`unknown context at $…`）是早期版本；修饰层随版本只增不减，越长越新。
    nonisolated static func latest(kind: String, in keys: some Sequence<String>) -> String? {
        keys.filter {
            $0.hasPrefix("NSWindow Frame SwiftUI.") && $0.contains("PresentedWindowContent<uTerm.\(kind),")
                && $0.hasSuffix("-AppWindow-1")
        }
        .max { rank($0) < rank($1) }
    }

    nonisolated private static func rank(_ key: String) -> (Int, Int, Int, String) {
        (key.contains("unknown context") ? 0 : 1, key.contains("WindowGroup<") ? 1 : 0, key.count, key)
    }
}
