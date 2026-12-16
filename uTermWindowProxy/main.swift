import AppKit
import CoreGraphics
import Darwin
import Foundation
import QuartzCore

/// 阶段 3 独立 Dock & ⌘Tab 远程窗口代理进程（`uTermWindowProxy.app`）：
/// - 由 `uTermShellAgent` 经匿名 `socketpair`（fd 3）拉起，零监听端口、主进程退出自动退出无僵尸图标；
/// - 设置独立 `.regular` 激活策略、动态写入 Dock/⌘Tab 真实远端 App 名称与带雷电角标的原生图标；
/// - 独占独立的 `NSApp.mainMenu`（阶段 2 菜单栏实时镜像），无边框 1:1 Retina `NSWindow` + Metal 零拷贝渲染。
@MainActor
final class WindowProxyAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let controlFD: Int32 = 3
    private let sendQueue = DispatchQueue(label: "com.uozi.uTerm.WindowProxy.tx", qos: .userInteractive)
    private var metalPresenter: ProxyMetalPresenter?
    private var window: NSWindow?
    private var canvasView: ProxyCanvasView?
    private var metadata: WindowProxyWire.Metadata?
    private var syncedContentSize: CGSize?
    private var liveResizeTimer: Timer?
    private var closedByHost = false

    // 独立 NSMenu 镜像状态
    private final class MenuBox: NSObject {
        let path: [Int]
        let title: String
        init(path: [Int], title: String) { self.path = path; self.title = title }
    }
    private var submenuByPath: [[Int]: NSMenu] = [:]
    private var pathByMenu: [ObjectIdentifier: [Int]] = [:]
    private var requestedSubmenus: Set<[Int]> = []

    private var initialAppName: String
    private var initialMacName: String

    init(appName: String, macName: String) {
        self.initialAppName = appName
        self.initialMacName = macName
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        NSApp.setActivationPolicy(.regular)
        applyDockDisplayName(appName: initialAppName, macName: initialMacName)
        applyDockIcon(pngData: nil, isRDMA: true)
        installFallbackMenu(appName: initialAppName, macName: initialMacName)

        let presenter = ProxyMetalPresenter()
        self.metalPresenter = presenter

        let initialRect = NSRect(x: 220, y: 220, width: 960, height: 640)
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let win = NSWindow(contentRect: initialRect, styleMask: style, backing: .buffered, defer: false)
        win.delegate = self
        win.title = "\(initialAppName) · \(initialMacName)"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.minSize = NSSize(width: 240, height: 180)
        win.appearance = NSAppearance(named: .darkAqua)
        for btn: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            win.standardWindowButton(btn)?.isHidden = true
        }

        let view = ProxyCanvasView(presenter: presenter)
        view.onInput = { [weak self] input in
            guard let data = try? JSONEncoder().encode(input) else { return }
            self?.send(kind: .input, payload: data)
        }
        view.onPaste = { [weak self] in
            self?.send(kind: .pasteTrigger)
        }
        view.onBringBack = { [weak self] in
            self?.bringBackToUTerm()
        }
        view.onClose = { [weak self] in
            self?.window?.performClose(nil)
        }
        win.contentView = view
        self.canvasView = view
        self.window = win

        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)

        startReadLoop()
        send(kind: .menuRequest, payload: (try? JSONEncoder().encode(WindowProxyWire.MenuRequestDTO(path: nil))) ?? Data())
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        if !closedByHost {
            send(kind: .windowClosed)
        }
    }

    // MARK: - 窗口生命周期与双向实时 Resize

    func windowDidBecomeKey(_ notification: Notification) {
        hideLocalTrafficLights()
        send(kind: .focusChanged, payload: (try? JSONEncoder().encode(WindowProxyWire.FocusDTO(isKey: true))) ?? Data())
        send(kind: .menuRequest, payload: (try? JSONEncoder().encode(WindowProxyWire.MenuRequestDTO(path: nil))) ?? Data())
    }

    func windowDidResignKey(_ notification: Notification) {
        canvasView?.releasePressedKeys()
        send(kind: .focusChanged, payload: (try? JSONEncoder().encode(WindowProxyWire.FocusDTO(isKey: false))) ?? Data())
    }

    func windowDidResize(_ notification: Notification) {
        hideLocalTrafficLights()
        guard let win = window, win.inLiveResize else { return }
        let size = win.contentLayoutRect.size
        guard size.width >= 200, size.height >= 150 else { return }
        liveResizeTimer?.invalidate()
        liveResizeTimer = Timer.scheduledTimer(withTimeInterval: 0.11, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.emitRefitCurrentSize() }
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        liveResizeTimer?.invalidate()
        liveResizeTimer = nil
        emitRefitCurrentSize()
    }

    func windowWillClose(_ notification: Notification) {
        if !closedByHost {
            send(kind: .windowClosed)
        }
    }

    private func hideLocalTrafficLights() {
        guard let win = window, !win.styleMask.contains(.fullScreen) else { return }
        for btn: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            win.standardWindowButton(btn)?.isHidden = true
        }
    }

    private func emitRefitCurrentSize() {
        guard let win = window else { return }
        let size = win.contentLayoutRect.size
        guard size.width >= 200, size.height >= 150 else { return }
        syncedContentSize = size
        let geom = WindowProxyWire.Geometry(displayWidth: size.width, displayHeight: size.height)
        if let data = try? JSONEncoder().encode(geom) {
            send(kind: .refit, payload: data)
        }
    }

    private func syncWindowSize(to remote: CGSize) {
        guard let win = window, !win.inLiveResize, !win.styleMask.contains(.fullScreen),
              remote.width >= 160, remote.height >= 120,
              let screen = win.screen ?? NSScreen.main else { return }
        let vis = screen.visibleFrame
        var w = max(240, remote.width.rounded())
        var h = max(180, remote.height.rounded())
        if w > vis.width || h > vis.height {
            let s = min(vis.width / w, vis.height / h)
            w = max(240, (w * s).rounded())
            h = max(180, (h * s).rounded())
        }
        let target = CGSize(width: w, height: h)
        if let prev = syncedContentSize, abs(prev.width - w) < 1.5, abs(prev.height - h) < 1.5 { return }
        syncedContentSize = target
        let cur = win.frame
        let frameSize = win.frameRect(forContentRect: CGRect(origin: .zero, size: target)).size
        var x = cur.minX
        var y = cur.maxY - frameSize.height
        if x + frameSize.width > vis.maxX { x = vis.maxX - frameSize.width }
        if x < vis.minX { x = vis.minX }
        if y < vis.minY { y = vis.minY }
        if y + frameSize.height > vis.maxY { y = vis.maxY - frameSize.height }
        win.setFrame(CGRect(x: x.rounded(), y: y.rounded(), width: frameSize.width, height: frameSize.height),
                     display: true, animate: false)
    }

    // MARK: - 独立 Dock 名称与角标图标

    private func applyDockDisplayName(appName: String, macName: String) {
        let displayName = appName.isEmpty ? macName : "\(appName) · \(macName)"
        guard let ls = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY),
              let getASNSym = dlsym(ls, "_LSGetCurrentApplicationASN"),
              let setInfoSym = dlsym(ls, "_LSSetApplicationInformationItem") else { return }
        typealias GetASNFn = @convention(c) () -> CFTypeRef?
        typealias SetInfoFn = @convention(c) (Int32, CFTypeRef, CFString, CFTypeRef?, UnsafeMutableRawPointer?) -> OSStatus
        let getASN = unsafeBitCast(getASNSym, to: GetASNFn.self)
        let setInfo = unsafeBitCast(setInfoSym, to: SetInfoFn.self)
        if let asn = getASN() {
            _ = setInfo(-2, asn, "LSDisplayName" as CFString, displayName as CFString, nil)
        }
    }

    private func applyDockIcon(pngData: Data?, isRDMA: Bool) {
        let baseIcon: NSImage = pngData.flatMap(NSImage.init(data:))
            ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
            ?? NSImage(size: NSSize(width: 128, height: 128))
        let canvasSize = NSSize(width: 256, height: 256)
        let composed = NSImage(size: canvasSize)
        composed.lockFocus()
        baseIcon.draw(in: NSRect(origin: .zero, size: canvasSize), from: .zero, operation: .sourceOver, fraction: 1.0)
        // 右下角雷电 / 远控小徽章，一眼区分本地与远端 Mac App
        let badgeRect = NSRect(x: 162, y: 14, width: 78, height: 78)
        let bgPath = NSBezierPath(ovalIn: badgeRect)
        NSColor(calibratedWhite: 0.08, alpha: 0.94).setFill()
        bgPath.fill()
        let ringColor = isRDMA
            ? NSColor(calibratedRed: 0.18, green: 0.84, blue: 0.45, alpha: 1.0)
            : NSColor(calibratedRed: 0.25, green: 0.62, blue: 1.0, alpha: 1.0)
        ringColor.setStroke()
        bgPath.lineWidth = 5
        bgPath.stroke()
        let symbolName = isRDMA ? "bolt.horizontal.fill" : "network"
        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 34, weight: .bold)) {
            let tinted = NSImage(size: sym.size)
            tinted.lockFocus()
            sym.draw(in: NSRect(origin: .zero, size: sym.size))
            ringColor.set()
            NSRect(origin: .zero, size: sym.size).fill(using: .sourceAtop)
            tinted.unlockFocus()
            let drawRect = NSRect(
                x: badgeRect.midX - sym.size.width / 2,
                y: badgeRect.midY - sym.size.height / 2,
                width: sym.size.width,
                height: sym.size.height
            )
            tinted.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        }
        composed.unlockFocus()
        NSApp.applicationIconImage = composed
    }

    // MARK: - 独立顶部系统菜单栏

    private func installFallbackMenu(appName: String, macName: String) {
        let root = NSMenu(title: "MainMenu")
        let appItem = NSMenuItem(title: appName, action: nil, keyEquivalent: "")
        let sub = NSMenu(title: appName)
        let header = NSMenuItem(title: "uTerm · \(macName)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        sub.addItem(header)
        sub.addItem(.separator())
        let back = NSMenuItem(title: "切回 uTerm 窗口", action: #selector(handleBringBackMenu), keyEquivalent: "")
        back.target = self
        sub.addItem(back)
        let quit = NSMenuItem(title: "退出并断开投影", action: #selector(handleQuitMenu), keyEquivalent: "q")
        quit.target = self
        sub.addItem(quit)
        appItem.submenu = sub
        root.addItem(appItem)
        NSApp.mainMenu = root
    }

    private func applyMenuSnapshot(_ snapshot: WindowProxyWire.MenuSnapshotDTO) {
        if let path = snapshot.path {
            guard let menu = submenuByPath[path] else { return }
            menu.removeAllItems()
            populateMenu(menu, items: snapshot.items)
            return
        }
        submenuByPath.removeAll()
        pathByMenu.removeAll()
        requestedSubmenus.removeAll()

        let macName = metadata?.macName ?? initialMacName
        let root = NSMenu(title: "MainMenu")
        root.autoenablesItems = false
        for (index, top) in snapshot.items.enumerated() {
            let title = (index == 0 && !snapshot.appName.isEmpty) ? snapshot.appName : top.title
            let barItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = NSMenu(title: title)
            sub.autoenablesItems = false
            sub.delegate = self
            if let children = top.children, !children.isEmpty {
                populateMenu(sub, items: children)
            } else if top.hasSubmenu {
                registerLazy(sub, path: top.path)
            }
            if index == 0 {
                if !sub.items.isEmpty { sub.addItem(.separator()) }
                let header = NSMenuItem(title: "uTerm · \(macName)", action: nil, keyEquivalent: "")
                header.isEnabled = false
                sub.addItem(header)
                let back = NSMenuItem(title: "切回 uTerm 窗口", action: #selector(handleBringBackMenu), keyEquivalent: "")
                back.target = self
                sub.addItem(back)
                let quit = NSMenuItem(title: "退出并断开投影", action: #selector(handleQuitMenu), keyEquivalent: "")
                quit.target = self
                sub.addItem(quit)
            }
            barItem.submenu = sub
            root.addItem(barItem)
        }
        NSApp.mainMenu = root
    }

    private func populateMenu(_ menu: NSMenu, items: [WindowProxyWire.MenuItemDTO]) {
        for item in items {
            if item.isSeparator {
                menu.addItem(.separator())
                continue
            }
            let keyEq = item.keyEquivalent ?? ""
            let mi = NSMenuItem(title: item.title,
                                action: item.hasSubmenu ? nil : #selector(handleRemoteMenuAction(_:)),
                                keyEquivalent: keyEq)
            if !keyEq.isEmpty {
                var flags: NSEvent.ModifierFlags = []
                if (item.modifiers & 1) != 0 { flags.insert(.shift) }
                if (item.modifiers & 2) != 0 { flags.insert(.option) }
                if (item.modifiers & 4) != 0 { flags.insert(.control) }
                if (item.modifiers & 8) != 0 { flags.insert(.command) }
                mi.keyEquivalentModifierMask = flags
            }
            mi.isEnabled = item.enabled
            mi.state = item.checked ? .on : .off
            if item.hasSubmenu {
                let sub = NSMenu(title: item.title)
                sub.autoenablesItems = false
                sub.delegate = self
                if let children = item.children, !children.isEmpty {
                    populateMenu(sub, items: children)
                } else {
                    registerLazy(sub, path: item.path)
                }
                mi.submenu = sub
            } else {
                mi.target = self
                mi.representedObject = MenuBox(path: item.path, title: item.title)
            }
            menu.addItem(mi)
        }
    }

    private func registerLazy(_ menu: NSMenu, path: [Int]) {
        submenuByPath[path] = menu
        pathByMenu[ObjectIdentifier(menu)] = path
        let placeholder = NSMenuItem(title: "正在加载…", action: nil, keyEquivalent: "")
        placeholder.isEnabled = false
        menu.addItem(placeholder)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let path = pathByMenu[ObjectIdentifier(menu)], !requestedSubmenus.contains(path) else { return }
        requestedSubmenus.insert(path)
        if let data = try? JSONEncoder().encode(WindowProxyWire.MenuRequestDTO(path: path)) {
            send(kind: .menuRequest, payload: data)
        }
    }

    @objc private func handleRemoteMenuAction(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? MenuBox,
              let data = try? JSONEncoder().encode(WindowProxyWire.MenuInvokeDTO(path: box.path, expectedTitle: box.title)) else { return }
        send(kind: .menuInvoke, payload: data)
    }

    @objc private func handleBringBackMenu() { bringBackToUTerm() }

    @objc private func handleQuitMenu() {
        window?.performClose(nil)
        NSApp.terminate(nil)
    }

    private func bringBackToUTerm() {
        closedByHost = true
        send(kind: .bringBackToUTerm)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            NSApp.terminate(nil)
        }
    }

    // MARK: - 匿名 socketpair 收发

    private func send(kind: WindowProxyWire.Kind, payload: Data = Data()) {
        let fd = controlFD
        sendQueue.async {
            _ = WindowProxyWire.writeFrame(fd: fd, kind: kind, payload: payload)
        }
    }

    private func startReadLoop() {
        let fd = controlFD
        let presenter = metalPresenter
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            while let (kind, payload) = WindowProxyWire.readFrame(fd: fd) {
                switch kind {
                case .frameSurface:
                    if let hdr = WindowProxyWire.SurfaceFrameHeader.decode(payload) {
                        presenter?.presentSurface(surfaceID: hdr.surfaceID,
                                                  width: Int(hdr.width), height: Int(hdr.height),
                                                  pixelFormat: hdr.pixelFormat)
                    }
                case .frameBGRA:
                    if let (hdr, bytes) = WindowProxyWire.BGRAFrameHeader.decode(payload) {
                        presenter?.presentBGRA(width: Int(hdr.width), height: Int(hdr.height),
                                               bytesPerRow: Int(hdr.bytesPerRow), data: bytes)
                    }
                case .metadata:
                    if let meta = try? JSONDecoder().decode(WindowProxyWire.Metadata.self, from: payload) {
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.applyMetadata(meta) } }
                    }
                case .geometry:
                    if let geom = try? JSONDecoder().decode(WindowProxyWire.Geometry.self, from: payload) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                self?.syncWindowSize(to: CGSize(width: geom.displayWidth, height: geom.displayHeight))
                            }
                        }
                    }
                case .menuSnapshot:
                    if let snap = try? JSONDecoder().decode(WindowProxyWire.MenuSnapshotDTO.self, from: payload) {
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.applyMenuSnapshot(snap) } }
                    }
                case .cursorImage:
                    if let cur = try? JSONDecoder().decode(WindowProxyWire.Cursor.self, from: payload) {
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.canvasView?.applyCursor(cur) } }
                    }
                case .close:
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.closedByHost = true
                            NSApp.terminate(nil)
                        }
                    }
                default:
                    break
                }
            }
            // 主进程断开或退出 -> 立刻清理代理进程，绝不残留 Dock 图标。
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.closedByHost = true
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private func applyMetadata(_ meta: WindowProxyWire.Metadata) {
        metadata = meta
        let title = meta.windowTitle.isEmpty ? meta.appName : meta.windowTitle
        window?.title = "\(title) · \(meta.macName)"
        applyDockDisplayName(appName: meta.appName, macName: meta.macName)
        applyDockIcon(pngData: meta.iconPNG, isRDMA: meta.isRDMA)
        canvasView?.updateBadge(macName: meta.macName, isRDMA: meta.isRDMA, linkGbps: meta.rdmaLinkGbps)
        if meta.displayWidth > 0, meta.displayHeight > 0 {
            syncWindowSize(to: CGSize(width: meta.displayWidth, height: meta.displayHeight))
        }
    }
}

// MARK: - 代理进程画布视图

@MainActor
final class ProxyCanvasView: NSView {
    private let presenter: ProxyMetalPresenter?
    private let borderLayer = CAShapeLayer()
    private var trackingArea: NSTrackingArea?
    private var pendingDragDown: NSEvent?
    private var pendingDragOrigin: CGPoint?
    private var pressedKeys: Set<UInt16> = []
    private var pressedButtons: Set<UInt8> = []
    private var remoteCursor: NSCursor?

    private let hoverPill = NSVisualEffectView()
    private let pillLabel = NSTextField(labelWithString: "")
    private var pillHideTimer: Timer?

    var onInput: (WindowProxyWire.InputEvent) -> Void = { _ in }
    var onPaste: () -> Void = {}
    var onBringBack: () -> Void = {}
    var onClose: () -> Void = {}

    init(presenter: ProxyMetalPresenter?) {
        self.presenter = presenter
        super.init(frame: .zero)
        let root = CALayer()
        root.backgroundColor = NSColor.clear.cgColor
        root.cornerRadius = 10
        root.cornerCurve = .continuous
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        if let metalLayer = presenter?.layer {
            root.addSublayer(metalLayer)
        }
        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.14).cgColor
        borderLayer.lineWidth = 0.5
        root.addSublayer(borderLayer)
        setupHoverPill()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setupHoverPill() {
        hoverPill.material = .hudWindow
        hoverPill.blendingMode = .withinWindow
        hoverPill.state = .active
        hoverPill.wantsLayer = true
        hoverPill.layer?.cornerRadius = 12
        hoverPill.layer?.borderWidth = 0.5
        hoverPill.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        hoverPill.alphaValue = 0
        hoverPill.isHidden = true

        pillLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        pillLabel.textColor = .white.withAlphaComponent(0.92)

        let backBtn = NSButton(title: "回 uTerm", target: self, action: #selector(didTapBringBack))
        backBtn.bezelStyle = .inline
        backBtn.font = .systemFont(ofSize: 10.5, weight: .medium)
        backBtn.isBordered = false
        backBtn.contentTintColor = .white.withAlphaComponent(0.85)

        let closeBtn = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: nil) ?? NSImage(),
                                target: self, action: #selector(didTapClose))
        closeBtn.isBordered = false
        closeBtn.contentTintColor = .white.withAlphaComponent(0.75)

        let stack = NSStackView(views: [pillLabel, backBtn, closeBtn])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 10, bottom: 3, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        hoverPill.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: hoverPill.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: hoverPill.trailingAnchor),
            stack.topAnchor.constraint(equalTo: hoverPill.topAnchor),
            stack.bottomAnchor.constraint(equalTo: hoverPill.bottomAnchor),
        ])
        addSubview(hoverPill)
    }

    func updateBadge(macName: String, isRDMA: Bool, linkGbps: Int?) {
        let tag = isRDMA ? (linkGbps.map { "⚡ \($0)G RDMA" } ?? "⚡ RDMA") : "远控"
        pillLabel.stringValue = "\(macName) · \(tag)"
        needsLayout = true
    }

    @objc private func didTapBringBack() { onBringBack() }
    @objc private func didTapClose() { onClose() }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let metalLayer = presenter?.layer {
            metalLayer.frame = bounds
            if metalLayer.contentsScale != scale { metalLayer.contentsScale = scale }
            presenter?.setTargetPixelSize(CGSize(width: bounds.width * scale, height: bounds.height * scale))
        }
        borderLayer.frame = bounds
        borderLayer.path = CGPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), cornerWidth: 10, cornerHeight: 10, transform: nil)
        CATransaction.commit()
        let pillSize = hoverPill.fittingSize
        hoverPill.frame = NSRect(x: (bounds.width - pillSize.width) / 2, y: 6, width: pillSize.width, height: max(24, pillSize.height))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    func applyCursor(_ cur: WindowProxyWire.Cursor) {
        guard let img = NSImage(data: cur.png) else { return }
        img.size = NSSize(width: cur.width, height: cur.height)
        remoteCursor = NSCursor(image: img, hotSpot: NSPoint(x: cur.hotX, y: cur.hotY))
        window?.invalidateCursorRects(for: self)
        remoteCursor?.set()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if let remoteCursor { addCursorRect(bounds, cursor: remoteCursor) }
    }

    private func normalized(_ point: CGPoint) -> (Float, Float) {
        let w = max(1, bounds.width), h = max(1, bounds.height)
        return (Float(min(1, max(0, point.x / w))), Float(min(1, max(0, point.y / h))))
    }

    private static func mapModifiers(_ flags: NSEvent.ModifierFlags) -> UInt16 {
        var bits: UInt16 = 0
        if flags.contains(.shift) { bits |= 1 << 0 }
        if flags.contains(.control) { bits |= 1 << 1 }
        if flags.contains(.option) { bits |= 1 << 2 }
        if flags.contains(.command) { bits |= 1 << 3 }
        return bits
    }

    private func updateHoverPillVisibility(at point: CGPoint) {
        let inTopTrigger = point.y <= 6 && abs(point.x - bounds.midX) <= 120
        let inPill = !hoverPill.isHidden && hoverPill.frame.insetBy(dx: -8, dy: -6).contains(point)
        if inTopTrigger || inPill {
            pillHideTimer?.invalidate()
            pillHideTimer = nil
            if hoverPill.isHidden {
                hoverPill.isHidden = false
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    hoverPill.animator().alphaValue = 1
                }
            }
        } else if !hoverPill.isHidden && pillHideTimer == nil {
            pillHideTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pillHideTimer = nil
                    NSAnimationContext.runAnimationGroup({ ctx in
                        ctx.duration = 0.14
                        self.hoverPill.animator().alphaValue = 0
                    }, completionHandler: {
                        Task { @MainActor [weak self] in self?.hoverPill.isHidden = true }
                    })
                }
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        updateHoverPillVisibility(at: p)
        let n = normalized(p)
        onInput(.move(x: n.0, y: n.1))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        if !hoverPill.isHidden && hoverPill.frame.contains(p) {
            window?.performDrag(with: event)
            return
        }
        let rel = event.modifierFlags.intersection([.option, .command, .control, .shift])
        if rel == .option {
            window?.performDrag(with: event)
            return
        }
        if p.y >= 0 && p.y <= 26 && p.x >= 76 && p.x <= bounds.width - 8 {
            pendingDragDown = event
            pendingDragOrigin = p
            return
        }
        sendMouseButton(event, buttonRaw: 0, down: true)
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let down = pendingDragDown, let origin = pendingDragOrigin {
            if hypot(p.x - origin.x, p.y - origin.y) >= 4 {
                pendingDragDown = nil
                pendingDragOrigin = nil
                window?.performDrag(with: down)
            }
            return
        }
        let n = normalized(p)
        onInput(.move(x: n.0, y: n.1))
    }

    override func mouseUp(with event: NSEvent) {
        if let down = pendingDragDown {
            pendingDragDown = nil
            pendingDragOrigin = nil
            sendMouseButton(down, buttonRaw: 0, down: true)
            sendMouseButton(event, buttonRaw: 0, down: false)
            return
        }
        sendMouseButton(event, buttonRaw: 0, down: false)
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouseButton(event, buttonRaw: 1, down: true)
    }
    override func rightMouseUp(with event: NSEvent) { sendMouseButton(event, buttonRaw: 1, down: false) }
    override func rightMouseDragged(with event: NSEvent) {
        let n = normalized(convert(event.locationInWindow, from: nil))
        onInput(.move(x: n.0, y: n.1))
    }
    override func otherMouseDown(with event: NSEvent) { sendMouseButton(event, buttonRaw: 2, down: true) }
    override func otherMouseUp(with event: NSEvent) { sendMouseButton(event, buttonRaw: 2, down: false) }

    private func sendMouseButton(_ event: NSEvent, buttonRaw: UInt8, down: Bool) {
        let n = normalized(convert(event.locationInWindow, from: nil))
        if down { pressedButtons.insert(buttonRaw) } else { pressedButtons.remove(buttonRaw) }
        onInput(.button(buttonRaw: buttonRaw, down: down,
                        clickCount: UInt8(clamping: max(1, event.clickCount)),
                        x: n.0, y: n.1, modifiersRaw: Self.mapModifiers(event.modifierFlags)))
    }

    override func scrollWheel(with event: NSEvent) {
        let phaseRaw: UInt8 = switch event.phase {
        case .began: 1
        case .changed: 2
        case .ended, .cancelled: 3
        default: 0
        }
        let momRaw: UInt8 = switch event.momentumPhase {
        case .began: 1
        case .changed: 2
        case .ended, .cancelled: 3
        default: 0
        }
        onInput(.scroll(dx: Float(event.scrollingDeltaX), dy: Float(event.scrollingDeltaY),
                        precise: event.hasPreciseScrollingDeltas, phaseRaw: phaseRaw, momentumRaw: momRaw))
    }

    override func keyDown(with event: NSEvent) {
        let rel = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if rel == .command && event.keyCode == 9 && !event.isARepeat { // ⌘V
            onPaste()
            return
        }
        pressedKeys.insert(event.keyCode)
        onInput(.key(code: event.keyCode, down: true, modifiersRaw: Self.mapModifiers(event.modifierFlags)))
    }

    override func keyUp(with event: NSEvent) {
        pressedKeys.remove(event.keyCode)
        onInput(.key(code: event.keyCode, down: false, modifiersRaw: Self.mapModifiers(event.modifierFlags)))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        let rel = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // ⌘Q 退出本代理进程，⌘W 仅关闭当前投影窗（留在本机）。
        if rel == .command && event.keyCode == 12 { // ⌘Q
            NSApp.terminate(nil)
            return true
        }
        if rel == .command && event.keyCode == 13 { // ⌘W
            window?.performClose(nil)
            return true
        }
        keyDown(with: event)
        if event.modifierFlags.contains(.command), pressedKeys.contains(event.keyCode) {
            pressedKeys.remove(event.keyCode)
            onInput(.key(code: event.keyCode, down: false, modifiersRaw: Self.mapModifiers(event.modifierFlags)))
        }
        return true
    }

    func releasePressedKeys() {
        for code in pressedKeys { onInput(.key(code: code, down: false, modifiersRaw: 0)) }
        pressedKeys.removeAll()
        for btn in pressedButtons {
            onInput(.button(buttonRaw: btn, down: false, clickCount: 1, x: 0.5, y: 0.5, modifiersRaw: 0))
        }
        pressedButtons.removeAll()
    }
}

// MARK: - 入口

private func argValue(_ flag: String) -> String? {
    let args = CommandLine.arguments
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

@MainActor
private func runProxyApp() {
    let appName = argValue("--app") ?? "Remote App"
    let macName = argValue("--mac") ?? "Mac"
    let app = NSApplication.shared
    let delegate = WindowProxyAppDelegate(appName: appName, macName: macName)
    app.delegate = delegate
    app.run()
}

MainActor.assumeIsolated {
    runProxyApp()
}
