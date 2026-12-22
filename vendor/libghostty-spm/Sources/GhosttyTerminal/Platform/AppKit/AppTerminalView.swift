//
//  AppTerminalView.swift
//  libghostty-spm
//
//  Created by Lakr233 on 2026/3/16.
//

#if !canImport(UIKit) && canImport(AppKit)
    import AppKit
    import CoreGraphics
    import DisplayLink
    import Foundation
    import GhosttyKit
    import Metal
    import QuartzCore

    @MainActor
    open class AppTerminalView: NSView {
        let core = TerminalSurfaceCoordinator()
        lazy var inputHandler = TerminalKeyEventHandler(view: self)

        var markedTextState = TerminalMarkedTextState()
        var accumulatedTexts: [String]?
        var lastPerformKeyEvent: TimeInterval?
        var pointer = PointerSelectionState()
        var focusBridge = FocusBridgeState()
        var directTouch = DirectTouchState()
        /// uTerm 本地补丁：宿主放掉了 surface（`uTermReleaseSurface()`），回窗口、布局都不自己重建。
        var uTermSurfaceReleased = false
        /// uTerm 本地补丁：把所在显示器报给引擎的记录（见 AppTerminalView+DisplayID.swift）。
        var displayReport = DisplayReportState()

        /// Whether files (paths, staged images) drop here; true by default.
        public var acceptsFileDrops = true

        open weak var delegate: (any TerminalSurfaceViewDelegate)? {
            get { core.delegate }
            set { core.delegate = newValue }
        }

        open var controller: TerminalController? {
            get { core.controller }
            set { core.controller = newValue }
        }

        open var configuration: TerminalSurfaceOptions {
            get { core.configuration }
            set { core.configuration = newValue }
        }

        open func setSurfaceVisible(_ visible: Bool) {
            core.setDisplayVisible(visible)
        }

        /// Adjusts this surface's resize coalescing window without rebuilding
        /// it; pass `nil` to fall back to `TerminalSurfaceOptions.resizeThrottleMilliseconds`.
        open func setResizeThrottle(milliseconds: Double?) {
            core.resizeThrottleInterval = milliseconds.map { max(0, $0) / 1000 }
        }

        var surface: TerminalSurface? {
            core.surface
        }

        override public init(frame: NSRect) {
            super.init(frame: frame)
            commonInit()
        }

        @available(*, unavailable)
        public required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func commonInit() {
            wantsLayer = true

            let metal = CAMetalLayer()
            metal.device = MTLCreateSystemDefaultDevice()
            metal.pixelFormat = .bgra8Unorm
            metal.framebufferOnly = true
            metal.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
            metal.isOpaque = false
            metal.backgroundColor = NSColor.clear.cgColor
            layer = metal

            setupTrackingArea()
            registerForDraggedTypes(Self.dropTypes)
            setupDirectTouchInput()

            // uTerm 本地补丁：放掉 surface 期间不算挂着（不自己重建）。
            core.isAttached = { [weak self] in
                guard let self else { return false }
                return window != nil && !uTermSurfaceReleased
            }
            core.displayLinkContext = .view(self)
            // uTerm 本地补丁：上游这里设的是它那份协调器的 `wakeupSkipsDraw`。我们的协调器（补丁第 2、20 条）里同一件事叫
            // `wakeupDefersSyncDraw`：手指在触控屏上拖着或滑行时，引擎 wakeup 的 tick 不 refresh（欠着，停下后补）。
            // Mac 上 wakeup 本来就不同步重画（`wakeupDrawsSynchronously`），所以这里多出来的只有「不 refresh」；
            // 没有触控屏的 Mac 上 `directTouchIsScrolling` 恒为 false，行为不变。
            core.wakeupDefersSyncDraw = { [weak self] in self?.directTouchIsScrolling ?? false }
            core.scaleFactor = { [weak self] in self?.currentScaleFactor() ?? 2.0 }
            core.viewSize = { [weak self] in
                guard let self else { return (0, 0) }
                return (bounds.width, bounds.height)
            }
            core.platformSetup = { [weak self] config in
                guard let self else { return }
                config.platform_tag = GHOSTTY_PLATFORM_MACOS
                config.platform = ghostty_platform_u(
                    macos: ghostty_platform_macos_s(
                        nsview: Unmanaged.passUnretained(self).toOpaque(),
                    ),
                )
            }
            core.onMetricsUpdate = { [weak self] in self?.updateMetalLayerMetrics() }
            core.onPostRender = { [weak self] in self?.enforceMetalLayerScale() }
        }

        /// Offers Copy whenever Ghostty has a selection (matching upstream).
        open func selectionMenuPoint(at point: CGPoint) -> CGPoint? {
            let hasSelection = surface?.hasSelection() == true
            TerminalDebugLog.log(
                .input,
                "selection menu \(hasSelection ? "hit" : "miss") point=\(String(format: "%.2fx%.2f", point.x, point.y))",
            )
            return hasSelection ? point : nil
        }

        open func selectionContextMenu() -> NSMenu {
            let menu = NSMenu()
            let copyItem = NSMenuItem(
                title: String(localized: "Copy", bundle: .ghosttyTerminal),
                action: #selector(copy(_:)),
                keyEquivalent: "",
            )
            copyItem.target = self
            menu.addItem(copyItem)
            return menu
        }

        @discardableResult
        open func copySelectedTextToPasteboard() -> Bool {
            guard surface?.hasSelection() == true,
                  surface?.performBindingAction("copy_to_clipboard") == true
            else { return false }
            TerminalDebugLog.log(.input, "selection copied to clipboard")
            return true
        }

        /// Renders the view into an image via `cacheDisplay`. Best-effort on
        /// AppKit: a Metal layer's presented frame may not be included.
        public func snapshotImage() -> NSImage? {
            guard bounds.width > 0, bounds.height > 0,
                  let representation = bitmapImageRepForCachingDisplay(in: bounds)
            else { return nil }
            cacheDisplay(in: bounds, to: representation)
            let image = NSImage(size: bounds.size)
            image.addRepresentation(representation)
            return image
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }
#endif
