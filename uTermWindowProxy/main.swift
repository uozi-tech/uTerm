import AppKit
import CoreGraphics
import Darwin
import Foundation
import QuartzCore
import os

/// 融合模式 P2 独立 Dock & ⌘Tab 远程 App 代理进程（`uTermWindowProxy.app`，按远端 App 维度 1 进程托管多窗）：
/// - 由 `uTermShellAgent` 经匿名 `socketpair`（fd 3）拉起，零监听端口、主进程退出或断连时 EOF 自动退出无僵尸图标；
/// - 独立 `.regular` 激活策略、动态写入 Dock/⌘Tab 真实远端 App 名称与带雷电角标的原生图标；
/// - 进程内 `windows: [UInt32: ProxyWindowController]` 托管同一远端 App 的多个独立 `NSWindow`，共享单个 `ProxyMetalContext`
///   （预编译 `.metal` 着色器、零运行时编译停顿），支持 `⌘Tab` 跨 App 切换、`⌘~` 同 App 内切窗、各自独立 `NSApp.mainMenu`；
/// - 窗口最小化或被完全遮挡时上报 `.windowVisibility` 触发 `desktopPause` 节流，恢复可见立刻唤醒。
@MainActor
final class WindowProxyAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let controlFD: Int32 = 3
    private let sendQueue = DispatchQueue(label: "com.uozi.uTerm.WindowProxy.tx", qos: .userInteractive)
    private let metalContext: ProxyMetalContext? = ProxyMetalContext()
    /// 供后台读线程零主线程切换直推帧到对应 `windowID` 的渲染器。
    private let presentersLock = OSAllocatedUnfairLock<[UInt32: ProxyMetalPresenter]>(initialState: [:])

    private var windows: [UInt32: ProxyWindowController] = [:]
    private var activeWindowID: UInt32?
    private var appMetadata: WindowProxyWire.Metadata?
    private var terminatingByHost = false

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
    private var cascadeIndex: Int = 0

    init(appName: String, macName: String) {
        self.initialAppName = appName
        self.initialMacName = macName
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        // 先设置 LSDisplayName / CFBundleName 再切换为 `.regular`，让顶部菜单栏粗体应用名与 Dock/⌘Tab 一致显示远端 App 名。
        applyDockDisplayName(appName: initialAppName, macName: initialMacName)
        NSApp.setActivationPolicy(.regular)
        applyDockIcon(pngData: nil, isRDMA: true)
        installFallbackMenu(appName: initialAppName, macName: initialMacName)
        startReadLoop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // 仅在已经打开过至少一扇窗、且所有窗都已关闭时自动退出；启动瞬间尚未收到首条 openWindow 前不误退。
        !windows.isEmpty || terminatingByHost
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !terminatingByHost else { return }
        for (wid, ctrl) in windows where !ctrl.closedByHost {
            ctrl.closedByHost = true
            send(kind: .windowClosed, windowID: wid)
        }
    }

    // MARK: - 多窗口管理（同一远端 App 内托管多窗）

    private func openOrFocusWindow(windowID: UInt32, spec: WindowProxyWire.WindowOpenDTO) {
        if let existing = windows[windowID] {
            existing.applyTitle(spec.windowTitle, appName: currentAppName, macName: currentMacName)
            existing.updateBadge(macName: currentMacName, isRDMA: spec.isRDMA, linkGbps: spec.rdmaLinkGbps)
            if spec.displayWidth > 0, spec.displayHeight > 0 {
                existing.syncWindowSize(to: CGSize(width: spec.displayWidth, height: spec.displayHeight))
            }
            if spec.minimized {
                if !existing.window.isMiniaturized { existing.window.miniaturize(nil) }
            } else {
                if existing.window.isMiniaturized { existing.window.deminiaturize(nil) }
                if spec.activate {
                    existing.window.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            return
        }

        let presenter = metalContext.map { ProxyMetalPresenter(context: $0, windowID: windowID) }
        if let presenter {
            presentersLock.withLock { $0[windowID] = presenter }
        }

        let controller = ProxyWindowController(
            windowID: windowID,
            appName: currentAppName,
            macName: currentMacName,
            spec: spec,
            cascadeOffset: CGFloat((cascadeIndex % 6) * 28),
            presenter: presenter,
            onInput: { [weak self] input in
                guard let data = try? JSONEncoder().encode(input) else { return }
                self?.send(kind: .input, windowID: windowID, payload: data)
            },
            onPaste: { [weak self] in
                self?.send(kind: .pasteTrigger, windowID: windowID)
            },
            onBringBack: { [weak self] in
                self?.bringBackWindowToUTerm(windowID: windowID)
            },
            onRefit: { [weak self] size, live in
                let geom = WindowProxyWire.Geometry(displayWidth: size.width, displayHeight: size.height, live: live ? true : nil)
                if let data = try? JSONEncoder().encode(geom) {
                    self?.send(kind: .refit, windowID: windowID, payload: data)
                }
            },
            onFocusChanged: { [weak self] isKey in
                guard let self else { return }
                if isKey {
                    self.activeWindowID = windowID
                    self.requestRootMenu(for: windowID)
                }
                if let data = try? JSONEncoder().encode(WindowProxyWire.FocusDTO(isKey: isKey)) {
                    self.send(kind: .focusChanged, windowID: windowID, payload: data)
                }
            },
            onVisibilityChanged: { [weak self] vis in
                if let data = try? JSONEncoder().encode(vis) {
                    self?.send(kind: .windowVisibility, windowID: windowID, payload: data)
                }
            },
            onCycleWindows: { [weak self] backwards in
                self?.cycleProxyWindows(backwards: backwards)
            },
            onUserClosed: { [weak self] in
                self?.handleWindowClosedLocally(windowID: windowID)
            }
        )
        cascadeIndex += 1
        windows[windowID] = controller
        if activeWindowID == nil { activeWindowID = windowID }

        if spec.minimized {
            controller.window.orderBack(nil)
            controller.window.miniaturize(nil)
        } else if spec.activate {
            controller.window.makeKeyAndOrderFront(nil)
            controller.window.makeFirstResponder(controller.canvasView)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            controller.window.orderFront(nil)
        }
        requestRootMenu(for: windowID)
    }

    private func closeWindowFromHost(windowID: UInt32) {
        guard let ctrl = windows.removeValue(forKey: windowID) else { return }
        presentersLock.withLock { _ = $0.removeValue(forKey: windowID) }
        ctrl.closedByHost = true
        ctrl.teardown()
        ctrl.window.close()
        if activeWindowID == windowID {
            activeWindowID = windows.keys.first
        }
        if windows.isEmpty {
            terminatingByHost = true
            NSApp.terminate(nil)
        }
    }

    private func focusWindowFromHost(windowID: UInt32) {
        if let ctrl = windows[windowID] {
            if ctrl.window.isMiniaturized { ctrl.window.deminiaturize(nil) }
            ctrl.window.makeKeyAndOrderFront(nil)
            ctrl.window.makeFirstResponder(ctrl.canvasView)
            activeWindowID = windowID
        } else if let any = windows.values.first {
            if any.window.isMiniaturized { any.window.deminiaturize(nil) }
            any.window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func applyWindowState(windowID: UInt32, state: WindowProxyWire.WindowStateDTO) {
        guard let ctrl = windows[windowID] else { return }
        if let title = state.title {
            ctrl.applyTitle(title, appName: currentAppName, macName: currentMacName)
        }
        if let w = state.displayWidth, let h = state.displayHeight, w > 0, h > 0 {
            ctrl.syncWindowSize(to: CGSize(width: w, height: h))
        }
        if let minimized = state.minimized {
            if minimized, !ctrl.window.isMiniaturized {
                ctrl.window.miniaturize(nil)
            } else if !minimized, ctrl.window.isMiniaturized {
                ctrl.window.deminiaturize(nil)
            }
        }
    }

    private func handleWindowClosedLocally(windowID: UInt32) {
        guard let ctrl = windows.removeValue(forKey: windowID) else { return }
        presentersLock.withLock { _ = $0.removeValue(forKey: windowID) }
        ctrl.teardown()
        if !ctrl.closedByHost && !terminatingByHost {
            send(kind: .windowClosed, windowID: windowID)
        }
        if activeWindowID == windowID {
            activeWindowID = windows.keys.first
        }
        if windows.isEmpty {
            // 稍等 40ms 让 windowClosed 写入 socketpair 后干净退出。
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(40)) {
                NSApp.terminate(nil)
            }
        }
    }

    private func bringBackWindowToUTerm(windowID: UInt32) {
        guard let ctrl = windows.removeValue(forKey: windowID) else { return }
        presentersLock.withLock { _ = $0.removeValue(forKey: windowID) }
        ctrl.closedByHost = true
        ctrl.teardown()
        send(kind: .bringBackToUTerm, windowID: windowID)
        ctrl.window.close()
        if activeWindowID == windowID {
            activeWindowID = windows.keys.first
        }
        if windows.isEmpty {
            terminatingByHost = true
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) {
                NSApp.terminate(nil)
            }
        }
    }

    /// ⌘` / ⌘~ 同 App 内切窗：在当前代理进程托管的所有可见 `NSWindow` 之间顺/逆序轮转。
    private func cycleProxyWindows(backwards: Bool) {
        let visible = NSApp.orderedWindows.filter { $0.isVisible && !$0.isMiniaturized }
        guard visible.count > 1 else { return }
        let target: NSWindow
        if backwards {
            target = visible.last!
        } else {
            // 把当前最前窗压到后面，激活下一扇
            if let current = visible.first {
                current.orderBack(nil)
            }
            target = visible[1]
        }
        target.makeKeyAndOrderFront(nil)
    }

    private var currentAppName: String {
        if let name = appMetadata?.appName, !name.isEmpty { return name }
        return initialAppName
    }

    private var currentMacName: String {
        if let name = appMetadata?.macName, !name.isEmpty { return name }
        return initialMacName
    }

    private func requestRootMenu(for windowID: UInt32) {
        let data = (try? JSONEncoder().encode(WindowProxyWire.MenuRequestDTO(path: nil))) ?? Data()
        send(kind: .menuRequest, windowID: windowID, payload: data)
    }

    // MARK: - 独立 Dock 名称与角标图标

    private func applyDockDisplayName(appName: String, macName: String) {
        let cleanApp = appName.isEmpty ? macName : appName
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
            _ = setInfo(-2, asn, "CFBundleName" as CFString, cleanApp as CFString, nil)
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
        let back = NSMenuItem(title: "将当前窗口切回 uTerm", action: #selector(handleBringBackMenu), keyEquivalent: "")
        back.target = self
        sub.addItem(back)
        let quit = NSMenuItem(title: "退出并断开此 App 投影", action: #selector(handleQuitMenu), keyEquivalent: "q")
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

        let macName = currentMacName
        let root = NSMenu(title: "MainMenu")
        root.autoenablesItems = false
        var detectedWindowsMenu: NSMenu?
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
                let back = NSMenuItem(title: "将当前窗口切回 uTerm", action: #selector(handleBringBackMenu), keyEquivalent: "")
                back.target = self
                sub.addItem(back)
                let quit = NSMenuItem(title: "退出并断开此 App 投影", action: #selector(handleQuitMenu), keyEquivalent: "")
                quit.target = self
                sub.addItem(quit)
            } else if title == "Window" || title == "窗口" {
                detectedWindowsMenu = sub
            }
            barItem.submenu = sub
            root.addItem(barItem)
        }
        NSApp.mainMenu = root
        if let detectedWindowsMenu {
            NSApp.windowsMenu = detectedWindowsMenu
        }
        root.update()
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
        let targetWID = activeWindowID ?? windows.keys.first ?? 0
        if let data = try? JSONEncoder().encode(WindowProxyWire.MenuRequestDTO(path: path)) {
            send(kind: .menuRequest, windowID: targetWID, payload: data)
        }
    }

    @objc private func handleRemoteMenuAction(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? MenuBox,
              let data = try? JSONEncoder().encode(WindowProxyWire.MenuInvokeDTO(path: box.path, expectedTitle: box.title)) else { return }
        let targetWID = activeWindowID ?? windows.keys.first ?? 0
        send(kind: .menuInvoke, windowID: targetWID, payload: data)
    }

    @objc private func handleBringBackMenu() {
        if let wid = activeWindowID ?? windows.keys.first {
            bringBackWindowToUTerm(windowID: wid)
        }
    }

    @objc private func handleQuitMenu() {
        NSApp.terminate(nil)
    }

    // MARK: - 匿名 socketpair 收发

    private func send(kind: WindowProxyWire.Kind, windowID: UInt32 = 0, payload: Data = Data()) {
        let fd = controlFD
        sendQueue.async {
            _ = WindowProxyWire.writeFrame(fd: fd, kind: kind, windowID: windowID, payload: payload)
        }
    }

    private func startReadLoop() {
        let fd = controlFD
        let presentersLock = self.presentersLock
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            while let (kind, windowID, payload) = WindowProxyWire.readFrame(fd: fd) {
                switch kind {
                case .frameSurface:
                    if let hdr = WindowProxyWire.SurfaceFrameHeader.decode(payload) {
                        let presenter = presentersLock.withLock { $0[windowID] }
                        presenter?.presentSurface(surfaceID: hdr.surfaceID,
                                                  width: Int(hdr.width), height: Int(hdr.height),
                                                  pixelFormat: hdr.pixelFormat)
                    }
                case .frameBGRA:
                    if let (hdr, bytes) = WindowProxyWire.BGRAFrameHeader.decode(payload) {
                        let presenter = presentersLock.withLock { $0[windowID] }
                        presenter?.presentBGRA(width: Int(hdr.width), height: Int(hdr.height),
                                               bytesPerRow: Int(hdr.bytesPerRow), data: bytes)
                    }
                case .openWindow:
                    if let spec = try? JSONDecoder().decode(WindowProxyWire.WindowOpenDTO.self, from: payload) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { self?.openOrFocusWindow(windowID: windowID, spec: spec) }
                        }
                    }
                case .closeWindow:
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.closeWindowFromHost(windowID: windowID) }
                    }
                case .focusWindow:
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.focusWindowFromHost(windowID: windowID) }
                    }
                case .windowState:
                    if let state = try? JSONDecoder().decode(WindowProxyWire.WindowStateDTO.self, from: payload) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { self?.applyWindowState(windowID: windowID, state: state) }
                        }
                    }
                case .metadata:
                    if let meta = try? JSONDecoder().decode(WindowProxyWire.Metadata.self, from: payload) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { self?.applyMetadata(windowID: windowID, meta: meta) }
                        }
                    }
                case .geometry:
                    if let geom = try? JSONDecoder().decode(WindowProxyWire.Geometry.self, from: payload) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                guard let ctrl = self?.windows[windowID] else { return }
                                let origin = CGPoint(x: geom.contentOriginX ?? 0, y: geom.contentOriginY ?? 0)
                                let fraction = CGSize(width: geom.contentFractionW ?? 1, height: geom.contentFractionH ?? 1)
                                ctrl.canvasView.updateContentGeometry(origin: origin, fraction: fraction)
                                ctrl.syncWindowSize(to: CGSize(width: geom.displayWidth, height: geom.displayHeight))
                            }
                        }
                    }
                case .menuSnapshot:
                    if let snap = try? JSONDecoder().decode(WindowProxyWire.MenuSnapshotDTO.self, from: payload) {
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.applyMenuSnapshot(snap) } }
                    }
                case .cursorImage:
                    if let cur = try? JSONDecoder().decode(WindowProxyWire.Cursor.self, from: payload) {
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.windows[windowID]?.canvasView.applyCursor(cur) } }
                    }
                case .close:
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.terminatingByHost = true
                            NSApp.terminate(nil)
                        }
                    }
                default:
                    break
                }
            }
            // 主进程断开、崩溃或远端断连 -> socketpair EOF 立即清理全部窗口并退出，绝不残留 Dock 图标。
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.terminatingByHost = true
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private func applyMetadata(windowID: UInt32, meta: WindowProxyWire.Metadata) {
        let iconChanged = appMetadata?.iconPNG != meta.iconPNG || appMetadata?.isRDMA != meta.isRDMA
        let nameChanged = appMetadata?.appName != meta.appName || appMetadata?.macName != meta.macName
        appMetadata = meta
        if nameChanged {
            applyDockDisplayName(appName: meta.appName, macName: meta.macName)
        }
        if iconChanged {
            applyDockIcon(pngData: meta.iconPNG, isRDMA: meta.isRDMA)
        }
        for (_, ctrl) in windows {
            ctrl.updateBadge(macName: meta.macName, isRDMA: meta.isRDMA, linkGbps: meta.rdmaLinkGbps)
        }
        if windowID != 0, let ctrl = windows[windowID] {
            ctrl.applyTitle(meta.windowTitle, appName: meta.appName, macName: meta.macName)
            if meta.displayWidth > 0, meta.displayHeight > 0 {
                ctrl.syncWindowSize(to: CGSize(width: meta.displayWidth, height: meta.displayHeight))
            }
        }
    }
}

// MARK: - 无边框可调尺寸代理窗口（彻底消除 .titled 与 .darkAqua 叠加的系统黑边）

@MainActor
final class ProxyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - 单窗口控制器（每扇远端窗口对应一个 ProxyWindowController）

@MainActor
final class ProxyWindowController: NSObject, NSWindowDelegate {
    let windowID: UInt32
    let window: NSWindow
    let canvasView: ProxyCanvasView
    let presenter: ProxyMetalPresenter?

    var closedByHost = false
    private var syncedContentSize: CGSize?
    private var liveResizeTimer: Timer?
    private var lastLiveRefitAt: ContinuousClock.Instant?
    private var lastVisibility: WindowProxyWire.WindowVisibilityDTO?
    private var occlusionObserver: NSObjectProtocol?

    private let onRefit: (CGSize, Bool) -> Void
    private let onFocusChanged: (Bool) -> Void
    private let onVisibilityChanged: (WindowProxyWire.WindowVisibilityDTO) -> Void
    private let onUserClosed: () -> Void

    init(windowID: UInt32,
         appName: String,
         macName: String,
         spec: WindowProxyWire.WindowOpenDTO,
         cascadeOffset: CGFloat,
         presenter: ProxyMetalPresenter?,
         onInput: @escaping (WindowProxyWire.InputEvent) -> Void,
         onPaste: @escaping () -> Void,
         onBringBack: @escaping () -> Void,
         onRefit: @escaping (CGSize, Bool) -> Void,
         onFocusChanged: @escaping (Bool) -> Void,
         onVisibilityChanged: @escaping (WindowProxyWire.WindowVisibilityDTO) -> Void,
         onCycleWindows: @escaping (Bool) -> Void,
         onUserClosed: @escaping () -> Void) {
        self.windowID = windowID
        self.presenter = presenter
        self.onRefit = onRefit
        self.onFocusChanged = onFocusChanged
        self.onVisibilityChanged = onVisibilityChanged
        self.onUserClosed = onUserClosed

        let targetSize = Self.clampedInitialSize(width: spec.displayWidth, height: spec.displayHeight)
        let screenVis = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let startX = min(screenVis.maxX - targetSize.width, max(screenVis.minX + 40, screenVis.midX - targetSize.width / 2 + cascadeOffset))
        let startY = max(screenVis.minY + 40, min(screenVis.maxY - targetSize.height - 20, screenVis.midY - targetSize.height / 2 - cascadeOffset))
        let initialRect = NSRect(x: startX.rounded(), y: startY.rounded(), width: targetSize.width, height: targetSize.height)

        // 使用 `.borderless` 彻底关闭系统标题栏边框（避免与远端窗口自身边缘叠加成黑边），
        // 同时保留 `.resizable` / `.miniaturizable` / `.closable`，原生支持四边八角拖拽调尺寸、缩放、最小化与关闭。
        let style: NSWindow.StyleMask = [.borderless, .closable, .miniaturizable, .resizable]
        let win = ProxyWindow(contentRect: initialRect, styleMask: style, backing: .buffered, defer: false)
        let titleText = spec.windowTitle.isEmpty ? appName : spec.windowTitle
        win.title = "\(titleText) · \(macName)"
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.minSize = NSSize(width: 240, height: 180)
        self.window = win

        let view = ProxyCanvasView(presenter: presenter, initialTitle: titleText)
        view.onInput = onInput
        view.onPaste = onPaste
        view.onBringBack = onBringBack
        view.onCycleWindows = onCycleWindows
        view.onClose = { [weak win] in win?.performClose(nil) }
        view.onMinimize = { [weak win] in win?.miniaturize(nil) }
        view.updateBadge(macName: macName, isRDMA: spec.isRDMA, linkGbps: spec.rdmaLinkGbps)
        self.canvasView = view

        super.init()
        view.onZoom = { [weak self, weak win] in
            win?.zoom(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(40)) {
                self?.emitRefitCurrentSize(live: false)
            }
        }
        win.delegate = self
        win.contentView = view
        self.syncedContentSize = targetSize

        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: win, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.emitVisibilityIfChanged() }
        }
    }

    func teardown() {
        liveResizeTimer?.invalidate()
        liveResizeTimer = nil
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        presenter?.invalidate()
        canvasView.releasePressedKeys()
    }

    func applyTitle(_ title: String, appName: String, macName: String) {
        let display = title.isEmpty ? appName : title
        window.title = "\(display) · \(macName)"
        canvasView.updatePlaceholderTitle(display)
    }

    func updateBadge(macName: String, isRDMA: Bool, linkGbps: Int?) {
        canvasView.updateBadge(macName: macName, isRDMA: isRDMA, linkGbps: linkGbps)
    }

    func syncWindowSize(to remote: CGSize) {
        guard !window.inLiveResize, !window.styleMask.contains(.fullScreen),
              remote.width >= 160, remote.height >= 120,
              let screen = window.screen ?? NSScreen.main else { return }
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
        let cur = window.frame
        let frameSize = window.frameRect(forContentRect: CGRect(origin: .zero, size: target)).size
        var x = cur.minX
        var y = cur.maxY - frameSize.height
        if x + frameSize.width > vis.maxX { x = vis.maxX - frameSize.width }
        if x < vis.minX { x = vis.minX }
        if y < vis.minY { y = vis.minY }
        if y + frameSize.height > vis.maxY { y = vis.maxY - frameSize.height }
        window.setFrame(CGRect(x: x.rounded(), y: y.rounded(), width: frameSize.width, height: frameSize.height),
                        display: true, animate: false)
        window.invalidateShadow()
    }

    private static func clampedInitialSize(width: Double, height: Double) -> CGSize {
        let vis = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var w = width >= 160 ? CGFloat(width).rounded() : 960
        var h = height >= 120 ? CGFloat(height).rounded() : 640
        if w > vis.width || h > vis.height {
            let s = min(vis.width / w, vis.height / h)
            w = max(240, (w * s).rounded())
            h = max(180, (h * s).rounded())
        }
        return CGSize(width: max(240, w), height: max(180, h))
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        hideLocalTrafficLights()
        canvasView.setWindowActive(true)
        emitVisibilityIfChanged()
        onFocusChanged(true)
    }

    func windowDidResignKey(_ notification: Notification) {
        canvasView.setWindowActive(false)
        canvasView.releasePressedKeys()
        onFocusChanged(false)
    }

    func windowDidMiniaturize(_ notification: Notification) {
        canvasView.releasePressedKeys()
        emitVisibilityIfChanged()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        hideLocalTrafficLights()
        emitVisibilityIfChanged()
    }

    func windowDidResize(_ notification: Notification) {
        hideLocalTrafficLights()
        guard window.inLiveResize else { return }
        // 注意：窗口开启了 `.fullSizeContentView`，必须使用完整内容区 `canvasView.bounds.size`，
        // 绝不能用 `window.contentLayoutRect.size`（它会扣掉 32 pt 标题栏高度，导致远端窗口矮 32 pt 而被纵向拉窄）。
        let size = canvasView.bounds.size
        guard size.width >= 200, size.height >= 150 else { return }
        // 拖拽进行中按 25 ms（~40 Hz）前沿 + 尾沿节流发 `live: true` 零冻结快调，
        // 被控端不阻塞采集与编码，SCStream 下一帧 VSync 直接出实时尺寸；松手再发 `live: false` 做一次 2× 原生精修。
        let now = ContinuousClock.now
        let throttle = Duration.milliseconds(25)
        if lastLiveRefitAt == nil || (now - lastLiveRefitAt!) >= throttle {
            liveResizeTimer?.invalidate()
            liveResizeTimer = nil
            lastLiveRefitAt = now
            emitRefitCurrentSize(live: true)
        } else if liveResizeTimer == nil {
            liveResizeTimer = Timer.scheduledTimer(withTimeInterval: 0.025, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.liveResizeTimer = nil
                    self.lastLiveRefitAt = ContinuousClock.now
                    self.emitRefitCurrentSize(live: true)
                }
            }
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        liveResizeTimer?.invalidate()
        liveResizeTimer = nil
        lastLiveRefitAt = nil
        window.invalidateShadow()
        emitRefitCurrentSize(live: false)
    }

    func windowWillClose(_ notification: Notification) {
        onUserClosed()
    }

    private func hideLocalTrafficLights() {
        guard !window.styleMask.contains(.fullScreen) else { return }
        for btn: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(btn)?.isHidden = true
        }
    }

    private func emitRefitCurrentSize(live: Bool) {
        let size = canvasView.bounds.size
        guard size.width >= 200, size.height >= 150 else { return }
        syncedContentSize = size
        onRefit(size, live)
    }

    private func emitVisibilityIfChanged() {
        let minimized = window.isMiniaturized
        let occluded = !window.occlusionState.contains(.visible)
        let visible = !minimized && !occluded
        let dto = WindowProxyWire.WindowVisibilityDTO(visible: visible, minimized: minimized, occluded: occluded)
        guard dto != lastVisibility else { return }
        lastVisibility = dto
        onVisibilityChanged(dto)
    }
}

// MARK: - 代理进程画布视图

@MainActor
final class ProxyCanvasView: NSView {
    private let presenter: ProxyMetalPresenter?
    private let pictureLayer = CALayer()
    private var trackingArea: NSTrackingArea?
    private var pendingDragDown: NSEvent?
    private var pendingDragOrigin: CGPoint?
    private var pressedKeys: Set<UInt16> = []
    private var pressedButtons: Set<UInt8> = []
    private var remoteCursor: NSCursor?
    private var mouseInside = false
    private var lastPointerInView: CGPoint?
    private var contentOrigin = CGPoint.zero
    private var contentFraction = CGSize(width: 1, height: 1)
    private var framePixelSize = CGSize.zero
    private var pictureFrame = CGRect.zero

    // 首帧前深色占位界面（避免透明裸开窗看不到窗口）
    private let placeholderStack = NSStackView()
    private let placeholderSpinner = NSProgressIndicator()
    private let placeholderLabel = NSTextField(labelWithString: "")
    private var hasShownFirstFrame = false

    // 原生质感自定义红绿灯（自动采样标题栏背景色遮盖 ScreenCaptureKit 系统 `[📺👤]` 共享徽章）
    private let trafficLightsView = ProxyTrafficLightsView()

    // 顶部悬浮控制药丸（纯 AutoLayout 定位，彻底消除 frame 与约束冲突）
    private let hoverPill = NSVisualEffectView()
    private let pillLabel = NSTextField(labelWithString: "")
    private var pillHideTimer: Timer?

    var onInput: (WindowProxyWire.InputEvent) -> Void = { _ in }
    var onPaste: () -> Void = {}
    var onBringBack: () -> Void = {}
    var onCycleWindows: (Bool) -> Void = { _ in }
    var onClose: () -> Void = {}
    var onMinimize: () -> Void = {}
    var onZoom: () -> Void = {}

    init(presenter: ProxyMetalPresenter?, initialTitle: String) {
        self.presenter = presenter
        super.init(frame: .zero)
        let root = CALayer()
        // 首帧到达前保持深色不透明圆角底，窗口一弹出来立刻肉眼可见；首帧渲染后切透明，避免底色在圆角边缘渗出黑边。
        root.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1.0).cgColor
        root.cornerRadius = 16
        root.cornerCurve = .continuous
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        pictureLayer.masksToBounds = true
        pictureLayer.isGeometryFlipped = true
        root.addSublayer(pictureLayer)
        if let metalLayer = presenter?.layer {
            pictureLayer.addSublayer(metalLayer)
        }

        setupPlaceholder(title: initialTitle)
        setupTrafficLights()
        setupHoverPill()

        presenter?.setFirstFrameHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.markFirstFrameRendered()
            }
        }
        presenter?.setTitlebarColorHandler { [weak self] r, g, b in
            Task { @MainActor [weak self] in
                self?.trafficLightsView.updateTitlebarColor(r: r, g: g, b: b)
            }
        }
        presenter?.setFrameSizeHandler { [weak self] size in
            Task { @MainActor [weak self] in
                self?.updateFramePixelSize(size)
            }
        }
    }

    private func setupTrafficLights() {
        trafficLightsView.translatesAutoresizingMaskIntoConstraints = false
        trafficLightsView.onClose = { [weak self] in self?.onClose() }
        trafficLightsView.onMinimize = { [weak self] in self?.onMinimize() }
        trafficLightsView.onZoom = { [weak self] in self?.onZoom() }
        addSubview(trafficLightsView)
        NSLayoutConstraint.activate([
            trafficLightsView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            trafficLightsView.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            trafficLightsView.widthAnchor.constraint(equalToConstant: 82),
            trafficLightsView.heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    func setWindowActive(_ active: Bool) {
        trafficLightsView.isWindowActive = active
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setupPlaceholder(title: String) {
        placeholderSpinner.style = .spinning
        placeholderSpinner.controlSize = .small
        placeholderSpinner.startAnimation(nil)

        placeholderLabel.stringValue = title
        placeholderLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        placeholderLabel.textColor = .white.withAlphaComponent(0.68)
        placeholderLabel.lineBreakMode = .byTruncatingTail

        placeholderStack.orientation = .vertical
        placeholderStack.alignment = .centerX
        placeholderStack.spacing = 8
        placeholderStack.translatesAutoresizingMaskIntoConstraints = false
        placeholderStack.addArrangedSubview(placeholderSpinner)
        placeholderStack.addArrangedSubview(placeholderLabel)
        addSubview(placeholderStack)
        NSLayoutConstraint.activate([
            placeholderStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholderStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            placeholderStack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
        ])
    }

    func updatePlaceholderTitle(_ title: String) {
        if !hasShownFirstFrame {
            placeholderLabel.stringValue = title
        }
    }

    private func markFirstFrameRendered() {
        guard !hasShownFirstFrame else { return }
        hasShownFirstFrame = true
        placeholderSpinner.stopAnimation(nil)
        placeholderStack.isHidden = true
        layer?.backgroundColor = NSColor.clear.cgColor
        window?.invalidateShadow()
    }

    private func setupHoverPill() {
        hoverPill.translatesAutoresizingMaskIntoConstraints = false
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
        pillLabel.setContentHuggingPriority(.required, for: .horizontal)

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
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 10, bottom: 3, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        hoverPill.addSubview(stack)
        addSubview(hoverPill)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: hoverPill.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: hoverPill.trailingAnchor),
            stack.topAnchor.constraint(equalTo: hoverPill.topAnchor),
            stack.bottomAnchor.constraint(equalTo: hoverPill.bottomAnchor),
            hoverPill.centerXAnchor.constraint(equalTo: centerXAnchor),
            hoverPill.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            hoverPill.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
        ])
    }

    func updateBadge(macName: String, isRDMA: Bool, linkGbps: Int?) {
        let tag = isRDMA ? (linkGbps.map { "⚡ \($0)G RDMA" } ?? "⚡ RDMA") : "远控"
        pillLabel.stringValue = "\(macName) · \(tag)"
    }

    @objc private func didTapBringBack() { onBringBack() }
    @objc private func didTapClose() { onClose() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncMetalLayout()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncMetalLayout()
    }

    override func layout() {
        super.layout()
        syncMetalLayout()
    }

    func updateContentGeometry(origin: CGPoint, fraction: CGSize) {
        let clampedOrigin = CGPoint(x: min(0.99, max(0, origin.x)), y: min(0.99, max(0, origin.y)))
        let clampedFraction = CGSize(
            width: min(1 - clampedOrigin.x, max(0.01, fraction.width)),
            height: min(1 - clampedOrigin.y, max(0.01, fraction.height))
        )
        guard clampedOrigin != contentOrigin || clampedFraction != contentFraction else { return }
        contentOrigin = clampedOrigin
        contentFraction = clampedFraction
        syncMetalLayout()
    }

    private func updateFramePixelSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != framePixelSize else { return }
        framePixelSize = size
        syncMetalLayout()
    }

    private func syncMetalLayout() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let fw = max(0.01, contentFraction.width)
        let fh = max(0.01, contentFraction.height)

        var targetPicture = bounds
        if framePixelSize.width >= 16, framePixelSize.height >= 16,
           bounds.width >= 16, bounds.height >= 16 {
            let effW = framePixelSize.width * fw
            let effH = framePixelSize.height * fh
            let frameAspect = effW / max(1, effH)
            let boundsAspect = bounds.width / max(1, bounds.height)
            // 拖拽过渡帧或远端窗口触达最小/最大约束时按帧真实比例等比适配并靠左上角锚定，绝不非等比压窄或拉伸文字。
            if abs(frameAspect - boundsAspect) / max(frameAspect, boundsAspect) > 0.015 {
                let fitScale = min(bounds.width / max(1, effW), bounds.height / max(1, effH))
                targetPicture = CGRect(
                    x: 0, y: 0,
                    width: max(1, (effW * fitScale).rounded()),
                    height: max(1, (effH * fitScale).rounded())
                )
            }
        }
        pictureFrame = targetPicture

        let videoWidth = targetPicture.width / fw
        let videoHeight = targetPicture.height / fh
        let videoRect = CGRect(
            x: -contentOrigin.x * videoWidth,
            y: -contentOrigin.y * videoHeight,
            width: videoWidth,
            height: videoHeight
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if pictureLayer.frame != targetPicture { pictureLayer.frame = targetPicture }
        if let metalLayer = presenter?.layer {
            if metalLayer.frame != videoRect { metalLayer.frame = videoRect }
            if metalLayer.contentsScale != scale { metalLayer.contentsScale = scale }
        }
        CATransaction.commit()
        if window != nil, videoWidth >= 16, videoHeight >= 16 {
            presenter?.notifyReady(targetPixels: CGSize(width: videoWidth * scale, height: videoHeight * scale))
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    func applyCursor(_ cur: WindowProxyWire.Cursor) {
        guard let img = NSImage(data: cur.png) else { return }
        img.size = NSSize(width: cur.width, height: cur.height)
        remoteCursor = NSCursor(image: img, hotSpot: NSPoint(x: cur.hotX, y: cur.hotY))
        window?.invalidateCursorRects(for: self)
        applyEffectiveCursor(at: lastPointerInView)
    }

    private func isOverLocalChrome(_ point: CGPoint?) -> Bool {
        guard let point else { return false }
        if trafficLightsView.frame.contains(point) { return true }
        if !hoverPill.isHidden && hoverPill.frame.contains(point) { return true }
        return false
    }

    private func applyEffectiveCursor(at point: CGPoint?) {
        guard mouseInside else { return }
        if isOverLocalChrome(point) {
            NSCursor.arrow.set()
        } else {
            (remoteCursor ?? .arrow).set()
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        lastPointerInView = p
        mouseInside = bounds.contains(p)
        applyEffectiveCursor(at: p)
    }

    override func mouseEntered(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        mouseInside = true
        lastPointerInView = p
        applyEffectiveCursor(at: p)
    }

    override func mouseExited(with event: NSEvent) {
        mouseInside = false
        lastPointerInView = nil
        NSCursor.arrow.set()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let activeRect = pictureFrame.width >= 16 && pictureFrame.height >= 16 ? pictureFrame : bounds
        if let remoteCursor { addCursorRect(activeRect, cursor: remoteCursor) }
    }

    private func normalized(_ point: CGPoint) -> (Float, Float) {
        let rect = pictureFrame.width >= 16 && pictureFrame.height >= 16 ? pictureFrame : bounds
        let w = max(1, rect.width), h = max(1, rect.height)
        return (
            Float(min(1, max(0, (point.x - rect.minX) / w))),
            Float(min(1, max(0, (point.y - rect.minY) / h)))
        )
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
        mouseInside = true
        lastPointerInView = p
        applyEffectiveCursor(at: p)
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
        if p.y >= 0 && p.y <= 34 && p.x >= 90 && p.x <= bounds.width - 8 {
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
        // ⌘Q 退出此远端 App 代理进程；⌘W 仅关闭当前投影窗；⌘`/⌘~ 同 App 内切窗；⌘M 最小化；⌘H 隐藏。
        if rel == .command && event.keyCode == 12 { // ⌘Q
            NSApp.terminate(nil)
            return true
        }
        if rel == .command && event.keyCode == 13 { // ⌘W
            window?.performClose(nil)
            return true
        }
        if (rel == .command || rel == [.command, .shift]) && event.keyCode == 50 { // ⌘` / ⌘~
            onCycleWindows(rel.contains(.shift))
            return true
        }
        if rel == .command && event.keyCode == 46 { // ⌘M
            window?.miniaturize(nil)
            return true
        }
        if rel == .command && event.keyCode == 4 { // ⌘H
            NSApp.hide(nil)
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

// MARK: - 原生质感自定义红绿灯（自适应标题栏底色遮盖系统 `[📺👤]` 共享徽章）

@MainActor
final class ProxyTrafficLightsView: NSView {
    var onClose: () -> Void = {}
    var onMinimize: () -> Void = {}
    var onZoom: () -> Void = {}
    var isWindowActive: Bool = true {
        didSet { needsDisplay = true }
    }

    private var titlebarRGB: (CGFloat, CGFloat, CGFloat) = (0.11, 0.11, 0.11)
    private var isHovered = false
    private var pressedIndex: Int?
    private var trackingArea: NSTrackingArea?

    private let buttonDiameter: CGFloat = 12
    private let buttonSpacing: CGFloat = 8
    private let leadingPadding: CGFloat = 8

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func updateTitlebarColor(r: CGFloat, g: CGFloat, b: CGFloat) {
        titlebarRGB = (r, g, b)
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        pressedIndex = nil
        needsDisplay = true
    }

    private func buttonRect(at index: Int) -> CGRect {
        let x = leadingPadding + CGFloat(index) * (buttonDiameter + buttonSpacing)
        let y = (bounds.height - buttonDiameter) / 2
        return CGRect(x: x, y: y, width: buttonDiameter, height: buttonDiameter)
    }

    private func hitButtonIndex(at point: CGPoint) -> Int? {
        for idx in 0..<3 {
            if buttonRect(at: idx).insetBy(dx: -3, dy: -3).contains(point) { return idx }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let idx = hitButtonIndex(at: p) {
            pressedIndex = idx
            needsDisplay = true
        } else {
            // 点在红绿灯周围留白区允许直接拖窗，不穿透到远端 `[📺👤]` 共享徽章。
            window?.performDrag(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let target = pressedIndex
        pressedIndex = nil
        needsDisplay = true
        guard let target, hitButtonIndex(at: p) == target else { return }
        switch target {
        case 0: onClose()
        case 1: onMinimize()
        case 2: onZoom()
        default: break
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let (r, g, b) = titlebarRGB
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        let isLightTitlebar = luminance > 0.55

        // 用与远端标题栏一致的实底圆角块完整盖住 ScreenCaptureKit 自动绘制的 `[📺👤]` 共享胶囊。
        let coverPath = CGPath(roundedRect: bounds, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.setFillColor(NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0).cgColor)
        ctx.addPath(coverPath)
        ctx.fillPath()

        let activeColors: [(fill: NSColor, stroke: NSColor, glyph: NSColor)] = [
            (NSColor(srgbRed: 1.00, green: 0.373, blue: 0.341, alpha: 1),
             NSColor(srgbRed: 0.878, green: 0.267, blue: 0.243, alpha: 1),
             NSColor(srgbRed: 0.30, green: 0.02, blue: 0.01, alpha: 0.85)),
            (NSColor(srgbRed: 0.996, green: 0.737, blue: 0.180, alpha: 1),
             NSColor(srgbRed: 0.847, green: 0.620, blue: 0.141, alpha: 1),
             NSColor(srgbRed: 0.40, green: 0.24, blue: 0.00, alpha: 0.85)),
            (NSColor(srgbRed: 0.157, green: 0.784, blue: 0.251, alpha: 1),
             NSColor(srgbRed: 0.102, green: 0.671, blue: 0.161, alpha: 1),
             NSColor(srgbRed: 0.01, green: 0.30, blue: 0.05, alpha: 0.85)),
        ]
        let inactiveFill = isLightTitlebar
            ? NSColor(srgbRed: 0.82, green: 0.82, blue: 0.84, alpha: 1)
            : NSColor(srgbRed: 0.30, green: 0.30, blue: 0.32, alpha: 1)
        let inactiveStroke = isLightTitlebar
            ? NSColor(srgbRed: 0.72, green: 0.72, blue: 0.74, alpha: 1)
            : NSColor(srgbRed: 0.22, green: 0.22, blue: 0.24, alpha: 1)

        let showColor = isWindowActive || isHovered
        for idx in 0..<3 {
            let rect = buttonRect(at: idx)
            let fillColor = showColor ? activeColors[idx].fill : inactiveFill
            let strokeColor = showColor ? activeColors[idx].stroke : inactiveStroke

            ctx.saveGState()
            ctx.setFillColor(fillColor.cgColor)
            ctx.fillEllipse(in: rect)
            if pressedIndex == idx {
                ctx.setFillColor(NSColor.black.withAlphaComponent(0.18).cgColor)
                ctx.fillEllipse(in: rect)
            }
            ctx.setStrokeColor(strokeColor.cgColor)
            ctx.setLineWidth(0.5)
            ctx.strokeEllipse(in: rect.insetBy(dx: 0.25, dy: 0.25))

            if isHovered {
                ctx.setStrokeColor(activeColors[idx].glyph.cgColor)
                ctx.setFillColor(activeColors[idx].glyph.cgColor)
                ctx.setLineWidth(1.2)
                ctx.setLineCap(.round)
                let cx = rect.midX, cy = rect.midY
                switch idx {
                case 0: // ×
                    ctx.move(to: CGPoint(x: cx - 2.6, y: cy - 2.6))
                    ctx.addLine(to: CGPoint(x: cx + 2.6, y: cy + 2.6))
                    ctx.move(to: CGPoint(x: cx + 2.6, y: cy - 2.6))
                    ctx.addLine(to: CGPoint(x: cx - 2.6, y: cy + 2.6))
                    ctx.strokePath()
                case 1: // −
                    ctx.move(to: CGPoint(x: cx - 3.0, y: cy))
                    ctx.addLine(to: CGPoint(x: cx + 3.0, y: cy))
                    ctx.strokePath()
                case 2: // ⤢ (两个对角实心小三角)
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: cx - 2.8, y: cy - 2.8))
                    ctx.addLine(to: CGPoint(x: cx + 0.8, y: cy - 2.8))
                    ctx.addLine(to: CGPoint(x: cx - 2.8, y: cy + 0.8))
                    ctx.closePath()
                    ctx.fillPath()
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: cx + 2.8, y: cy + 2.8))
                    ctx.addLine(to: CGPoint(x: cx - 0.8, y: cy + 2.8))
                    ctx.addLine(to: CGPoint(x: cx + 2.8, y: cy - 0.8))
                    ctx.closePath()
                    ctx.fillPath()
                default:
                    break
                }
            }
            ctx.restoreGState()
        }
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
