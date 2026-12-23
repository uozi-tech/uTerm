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
    nonisolated private let controlFD: Int32 = 3
    nonisolated private let sendQueue = DispatchQueue(label: "com.uozi.uTerm.WindowProxy.tx", qos: .userInteractive)
    private let metalContext: ProxyMetalContext? = ProxyMetalContext()
    /// 供后台读线程零主线程切换直推帧到对应 `windowID` 的渲染器。
    private let presentersLock = OSAllocatedUnfairLock<[UInt32: ProxyMetalPresenter]>(initialState: [:])
    /// 窗口还没建好就到了的帧（每扇窗只留最新一帧）。只在拿着 `presentersLock` 时碰。
    private nonisolated final class EarlyFrames: @unchecked Sendable {
        var value: [UInt32: WindowProxyWire.SurfaceFrameHeader] = [:]
    }
    private let earlyFrames = EarlyFrames()

    private var windows: [UInt32: ProxyWindowController] = [:]
    private var windowOrder: [UInt32] = []
    private var activeWindowID: UInt32?
    private var appMetadata: WindowProxyWire.Metadata?
    private var currentSeamConfig: WindowProxyWire.SeamConfigDTO?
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
    /// 从远端 App「文件 / File」菜单预取的新建窗口/无痕窗口动作，用于 1:1 镜像到 Dock 右键菜单。
    private var fileMenuPath: [Int]?
    private var dockActionItems: [WindowProxyWire.MenuItemDTO] = []

    private var initialAppName: String
    private var initialMacName: String
    private var cascadeIndex: Int = 0
    /// 界面文字：主程序按 uTerm 的界面语言翻好发来（`.uiStrings`），连上后第一帧就是它；之前先用源语言。
    private var strings = WindowProxyWire.UIStrings(
        bringBackMenu: "将当前窗口切回 uTerm",
        quitMenu: "退出并断开此 App 投影",
        loading: "正在加载…",
        bringBackButton: "回到 uTerm",
        remoteBadge: "远程控制",
        dockBringBack: "切回 uTerm"
    )
    /// 是否已经装上远端 App 的菜单（装上之后收到新文字不再覆盖成兜底菜单）。
    private var hasRemoteMenu = false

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
        NSApp.presentationOptions = []
        guard !terminatingByHost else { return }
        for (wid, ctrl) in windows where !ctrl.closedByHost {
            ctrl.closedByHost = true
            send(kind: .windowClosed, windowID: wid)
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        // 切到其他 App 或通用控制切回另一台 Mac 时：清掉全屏菜单隐藏并通知远端释放假激活态，避免源 Mac 快捷键被劫持。
        NSApp.presentationOptions = []
        if let data = try? JSONEncoder().encode(WindowProxyWire.FocusDTO(isKey: false)) {
            for (wid, ctrl) in windows where !ctrl.closedByHost {
                send(kind: .focusChanged, windowID: wid, payload: data)
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        syncPresentationOptions()
        let target = windows.values.first(where: { $0.window.isKeyWindow && !$0.closedByHost && !$0.window.isMiniaturized })
            ?? activeWindowID.flatMap { wid -> ProxyWindowController? in
                guard let ctrl = windows[wid], !ctrl.closedByHost, !ctrl.window.isMiniaturized else { return nil }
                return ctrl
            }
            ?? windows.values.first(where: { !$0.closedByHost && !$0.window.isMiniaturized })
        guard let target else { return }
        activeWindowID = target.windowID
        if !target.window.isKeyWindow {
            target.window.makeKeyAndOrderFront(nil)
        }
        _ = target.window.makeFirstResponder(target.canvasView)
        target.canvasView.setWindowActive(true)
        if let data = try? JSONEncoder().encode(WindowProxyWire.FocusDTO(isKey: true)) {
            send(kind: .focusChanged, windowID: target.windowID, payload: data)
        }
    }

    private func syncPresentationOptions() {
        let hasFullScreen = windows.values.contains(where: \.isRemoteFullScreen)
        NSApp.presentationOptions = (NSApp.isActive && hasFullScreen) ? [.autoHideMenuBar, .autoHideDock] : []
    }

    // MARK: - 多窗口管理（同一远端 App 内托管多窗）

    private func openOrFocusWindow(windowID: UInt32, spec: WindowProxyWire.WindowOpenDTO) {
        if let existing = windows[windowID] {
            existing.canToggleRemoteFullScreen = spec.canToggleFullScreen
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
            presenter.setFrameConsumedHandler { [weak self] generation in
                self?.send(kind: .frameDone, windowID: windowID, payload: WindowProxyWire.encodeGeneration(generation))
            }
            presenter.setSurfaceMissingHandler { [weak self] generation in
                self?.send(kind: .surfaceMissing, windowID: windowID, payload: WindowProxyWire.encodeGeneration(generation))
            }
            let early = presentersLock.withLock { presenters -> WindowProxyWire.SurfaceFrameHeader? in
                presenters[windowID] = presenter
                return earlyFrames.value.removeValue(forKey: windowID)
            }
            if let early {
                presenter.presentSurface(surfaceID: early.surfaceID, width: Int(early.width), height: Int(early.height),
                                         pixelFormat: early.pixelFormat, generation: early.generation)
            }
        }

        let controller = ProxyWindowController(
            windowID: windowID,
            appName: currentAppName,
            macName: currentMacName,
            spec: spec,
            cascadeOffset: CGFloat((cascadeIndex % 6) * 28),
            presenter: presenter,
            strings: strings,
            onInput: { [weak self] input in
                guard let data = try? JSONEncoder().encode(input) else { return }
                self?.send(kind: .input, windowID: windowID, payload: data)
            },
            onPaste: { [weak self] in
                self?.send(kind: .pasteTrigger, windowID: windowID)
            },
            onToggleSound: { [weak self] in
                self?.send(kind: .toggleSound, windowID: windowID)
            },
            onUnlock: { [weak self] password in
                self?.send(kind: .unlock, windowID: windowID, payload: Data(password.utf8))
            },
            onCancelAuthPrompt: { [weak self] in
                self?.send(kind: .cancelAuthPrompt, windowID: windowID)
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
                self?.cycleProxyWindows(backwards: backwards) ?? false
            },
            onToggleRemoteFullScreen: { [weak self] in
                self?.send(kind: .toggleFullScreen, windowID: windowID)
            },
            onFullScreenStateChanged: { [weak self] in
                self?.syncPresentationOptions()
            },
            onSeamReturnDrag: { [weak self] dto in
                if let data = try? JSONEncoder().encode(dto) {
                    self?.send(kind: .seamReturnDrag, windowID: windowID, payload: data)
                }
            },
            onUserClosed: { [weak self] in
                self?.handleWindowClosedLocally(windowID: windowID)
            }
        )
        controller.canvasView.share.send = { [weak self] message in
            if let data = try? JSONEncoder().encode(message) { self?.send(kind: .shareFromProxy, windowID: windowID, payload: data) }
        }
        if let currentSeamConfig {
            controller.applySeamConfig(currentSeamConfig)
        }
        cascadeIndex += 1
        windows[windowID] = controller
        if !windowOrder.contains(windowID) { windowOrder.append(windowID) }
        if activeWindowID == nil { activeWindowID = windowID }

        if spec.hiddenUntilPeek == true {
            controller.window.makeFirstResponder(controller.canvasView)
            controller.window.orderFront(nil)
        } else if spec.minimized {
            controller.window.makeFirstResponder(controller.canvasView)
            controller.window.orderBack(nil)
            controller.window.miniaturize(nil)
        } else if spec.activate {
            controller.window.makeKeyAndOrderFront(nil)
            controller.window.makeFirstResponder(controller.canvasView)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            controller.window.makeFirstResponder(controller.canvasView)
            controller.window.orderFront(nil)
        }
        requestRootMenu(for: windowID)
    }

    private func closeWindowFromHost(windowID: UInt32) {
        guard let ctrl = windows.removeValue(forKey: windowID) else { return }
        windowOrder.removeAll { $0 == windowID }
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
            any.window.makeFirstResponder(any.canvasView)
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
        windowOrder.removeAll { $0 == windowID }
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
        windowOrder.removeAll { $0 == windowID }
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

    /// ⌘` / ⌘~ 同 App 内切窗：在当前代理进程托管的所有可见 `NSWindow` 之间顺/逆序轮转；仅单窗时返回 false 交给远端。
    @discardableResult
    private func cycleProxyWindows(backwards: Bool) -> Bool {
        let visible = NSApp.orderedWindows.filter { $0.isVisible && !$0.isMiniaturized }
        guard visible.count > 1 else { return false }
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
        return true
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
        let back = NSMenuItem(title: strings.bringBackMenu, action: #selector(handleBringBackMenu), keyEquivalent: "")
        back.target = self
        sub.addItem(back)
        let quit = NSMenuItem(title: strings.quitMenu, action: #selector(handleQuitMenu), keyEquivalent: "q")
        quit.target = self
        sub.addItem(quit)
        appItem.submenu = sub
        root.addItem(appItem)
        NSApp.mainMenu = root
    }

    private func applyMenuSnapshot(_ snapshot: WindowProxyWire.MenuSnapshotDTO) {
        if let path = snapshot.path {
            if path == fileMenuPath {
                dockActionItems = Self.extractDockActions(from: snapshot.items)
            }
            guard let menu = submenuByPath[path] else { return }
            menu.removeAllItems()
            populateMenu(menu, items: snapshot.items)
            return
        }
        submenuByPath.removeAll()
        pathByMenu.removeAll()
        requestedSubmenus.removeAll()
        fileMenuPath = nil
        hasRemoteMenu = true

        let macName = currentMacName
        let root = NSMenu(title: "MainMenu")
        root.autoenablesItems = false
        // 不按标题认「文件」「窗口」菜单（标题随远端 App 的语言变）：文件菜单是 App 菜单后面那个；
        // 窗口菜单认里面有 ⌘M（最小化）的那个，子菜单还没加载时取倒数第二个（最后一个照例是帮助）。
        let windowsMenuIndex = Self.windowsMenuIndex(in: snapshot.items)
        var detectedWindowsMenu: NSMenu?
        var fileTopItem: WindowProxyWire.MenuItemDTO?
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
                let back = NSMenuItem(title: strings.bringBackMenu, action: #selector(handleBringBackMenu), keyEquivalent: "")
                back.target = self
                sub.addItem(back)
                let quit = NSMenuItem(title: strings.quitMenu, action: #selector(handleQuitMenu), keyEquivalent: "")
                quit.target = self
                sub.addItem(quit)
            } else if index == 1 {
                fileTopItem = top
            }
            if index == windowsMenuIndex {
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

        // 预取「文件 / File」菜单供 Dock 右键菜单直接呈现「打开新的窗口 / 打开新的无痕式窗口」等原生动作。
        if let fileTop = fileTopItem {
            fileMenuPath = fileTop.path
            if let children = fileTop.children, !children.isEmpty {
                dockActionItems = Self.extractDockActions(from: children)
            } else if fileTop.hasSubmenu, !requestedSubmenus.contains(fileTop.path) {
                requestedSubmenus.insert(fileTop.path)
                let targetWID = activeWindowID ?? windows.keys.first ?? 0
                if let data = try? JSONEncoder().encode(WindowProxyWire.MenuRequestDTO(path: fileTop.path)) {
                    send(kind: .menuRequest, windowID: targetWID, payload: data)
                }
            }
        }
    }

    /// 菜单项快捷键的修饰位（与 `populateMenu` 同一套）：1 = ⇧、2 = ⌥、4 = ⌃、8 = ⌘。
    private static let shiftBit: UInt32 = 1, optionBit: UInt32 = 2, controlBit: UInt32 = 4, commandBit: UInt32 = 8

    /// 文件菜单里放进 Dock 右键菜单的新建动作：按快捷键认 ⌘N（新建窗口 / 文稿）和 ⇧⌘N（无痕 / 隐私窗口、新建文件夹），
    /// 不看标题，任何语言的远端 App 都一样。
    private static func extractDockActions(from items: [WindowProxyWire.MenuItemDTO]) -> [WindowProxyWire.MenuItemDTO] {
        var picked: [WindowProxyWire.MenuItemDTO] = []
        for item in items where !item.isSeparator && !item.hasSubmenu && item.enabled {
            guard item.keyEquivalent?.lowercased() == "n" else { continue }
            let mods = item.modifiers & (shiftBit | optionBit | controlBit | commandBit)
            if mods == commandBit || mods == commandBit | shiftBit {
                picked.append(item)
                if picked.count >= 4 { break }
            }
        }
        return picked
    }

    /// 顶层菜单里哪一个是「窗口」菜单。
    private static func windowsMenuIndex(in items: [WindowProxyWire.MenuItemDTO]) -> Int? {
        if let index = items.firstIndex(where: { top in
            (top.children ?? []).contains { item in
                item.keyEquivalent?.lowercased() == "m"
                    && item.modifiers & (shiftBit | optionBit | controlBit | commandBit) == commandBit
            }
        }) {
            return index
        }
        let loaded = items.contains { !($0.children ?? []).isEmpty }
        return !loaded && items.count >= 4 ? items.count - 2 : nil
    }

    /// 镜像原生 Dock 右键菜单：顶部列出该远端 App 所有打开的窗口（当前焦点打 ✓），
    /// 中段附带远端 App 的新建窗口/无痕窗口动作，系统会在下方自动追加「选项 / 显示所有窗口 / 隐藏 / 退出」。
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu(title: currentAppName)
        menu.autoenablesItems = false

        let orderedIDs = windowOrder.filter { windows[$0] != nil }
        for wid in orderedIDs {
            guard let ctrl = windows[wid] else { continue }
            let item = NSMenuItem(title: ctrl.displayTitle, action: #selector(handleDockWindowSelect(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: wid)
            item.state = (wid == activeWindowID) ? .on : .off
            menu.addItem(item)
        }

        if !dockActionItems.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for actionItem in dockActionItems {
                let mi = NSMenuItem(title: actionItem.title, action: #selector(handleRemoteMenuAction(_:)), keyEquivalent: "")
                mi.target = self
                mi.isEnabled = actionItem.enabled
                mi.representedObject = MenuBox(path: actionItem.path, title: actionItem.title)
                menu.addItem(mi)
            }
        }

        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let back = NSMenuItem(title: strings.dockBringBack, action: #selector(handleBringBackMenu), keyEquivalent: "")
        back.target = self
        menu.addItem(back)
        return menu
    }

    @objc private func handleDockWindowSelect(_ sender: NSMenuItem) {
        guard let wid = (sender.representedObject as? NSNumber)?.uint32Value else { return }
        focusWindowFromHost(windowID: wid)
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
        let placeholder = NSMenuItem(title: strings.loading, action: nil, keyEquivalent: "")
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

    /// 任何线程都能调（GPU 完成回调里回 `frameDone`）：只用到常量 fd 与串行发送队列。
    nonisolated private func send(kind: WindowProxyWire.Kind, windowID: UInt32 = 0, payload: Data = Data()) {
        let fd = controlFD
        sendQueue.async {
            _ = WindowProxyWire.writeFrame(fd: fd, kind: kind, windowID: windowID, payload: payload)
        }
    }

    private func startReadLoop() {
        let fd = controlFD
        let presentersLock = self.presentersLock
        let earlyFrames = self.earlyFrames
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            while let (kind, windowID, payload) = WindowProxyWire.readFrame(fd: fd) {
                switch kind {
                case .frameSurface:
                    if let hdr = WindowProxyWire.SurfaceFrameHeader.decode(payload) {
                        // 窗口还没建好（主线程正忙着启动）：留着最新一帧，建好就画。还回去的话，远端画面不动就再也没有下一帧，
                        // 窗口一直转圈。和 `openOrFocusWindow` 登记渲染器用同一把锁，两边不会错过。
                        let (presenter, replaced) = presentersLock.withLock { presenters -> (ProxyMetalPresenter?, UInt32?) in
                            if let presenter = presenters[windowID] { return (presenter, nil) }
                            return (nil, earlyFrames.value.updateValue(hdr, forKey: windowID)?.generation)
                        }
                        if let presenter {
                            presenter.presentSurface(surfaceID: hdr.surfaceID,
                                                     width: Int(hdr.width), height: Int(hdr.height),
                                                     pixelFormat: hdr.pixelFormat, generation: hdr.generation)
                        } else if let replaced {
                            self?.send(kind: .frameDone, windowID: windowID, payload: WindowProxyWire.encodeGeneration(replaced))
                        }
                    }
                case .frameBGRA:
                    if let (hdr, bytes) = WindowProxyWire.BGRAFrameHeader.decode(payload) {
                        let presenter = presentersLock.withLock { $0[windowID] }
                        presenter?.presentBGRA(width: Int(hdr.width), height: Int(hdr.height),
                                               bytesPerRow: Int(hdr.bytesPerRow), data: bytes)
                    }
                case .popupOverlay:
                    // 解压在读线程上做，主线程只换图。
                    if let overlay = RemotePopupOverlay(decoding: payload) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { self?.windows[windowID]?.canvasView.showPopups(overlay) }
                        }
                    }
                case .openWindow:
                    // 同一扇窗上次关掉后剩下的帧不能拿来当新窗口的第一帧。
                    presentersLock.withLock { _ in earlyFrames.value[windowID] = nil }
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
                                ctrl.canvasView.updateRemoteButtons(
                                    geom.buttons,
                                    windowSize: CGSize(width: geom.displayWidth, height: geom.displayHeight)
                                )
                                ctrl.setRemoteFullScreen(geom.fullScreen == true)
                                ctrl.syncWindowSize(to: CGSize(width: geom.displayWidth, height: geom.displayHeight))
                            }
                        }
                    }
                case .menuSnapshot:
                    if let snap = try? JSONDecoder().decode(WindowProxyWire.MenuSnapshotDTO.self, from: payload) {
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.applyMenuSnapshot(snap) } }
                    }
                case .uiStrings:
                    if let strings = try? JSONDecoder().decode(WindowProxyWire.UIStrings.self, from: payload) {
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.applyStrings(strings) } }
                    }
                case .cursorImage:
                    if let cur = try? JSONDecoder().decode(WindowProxyWire.Cursor.self, from: payload) {
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.windows[windowID]?.canvasView.applyCursor(cur) } }
                    }
                case .shareToProxy:
                    if let message = try? JSONDecoder().decode(WindowProxyWire.ShareToProxy.self, from: payload) {
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.windows[windowID]?.canvasView.share.receive(message) } }
                    }
                case .seamPlacement:
                    if let dto = try? JSONDecoder().decode(WindowProxyWire.SeamPlacementDTO.self, from: payload) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { self?.windows[windowID]?.applySeamPlacement(dto) }
                        }
                    }
                case .seamConfig:
                    if let dto = try? JSONDecoder().decode(WindowProxyWire.SeamConfigDTO.self, from: payload) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                guard let self else { return }
                                self.currentSeamConfig = dto
                                for ctrl in self.windows.values {
                                    ctrl.applySeamConfig(dto)
                                }
                            }
                        }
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

    private func applyStrings(_ newStrings: WindowProxyWire.UIStrings) {
        guard newStrings != strings else { return }
        strings = newStrings
        if !hasRemoteMenu {
            installFallbackMenu(appName: currentAppName, macName: currentMacName)
        }
        for (_, ctrl) in windows {
            ctrl.canvasView.applyStrings(newStrings)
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
            ctrl.canvasView.updateSound(meta.soundOn)
        }
        if windowID != 0 { windows[windowID]?.canvasView.showLock(meta.lock) }
        if windowID != 0, let ctrl = windows[windowID] {
            ctrl.canvasView.canControl = meta.canControl
            if let canToggle = meta.canToggleFullScreen {
                ctrl.canToggleRemoteFullScreen = canToggle
            }
            ctrl.applyTitle(meta.windowTitle, appName: meta.appName, macName: meta.macName)
            if meta.displayWidth > 0, meta.displayHeight > 0 {
                ctrl.syncWindowSize(to: CGSize(width: meta.displayWidth, height: meta.displayHeight))
            }
        }
    }
}
