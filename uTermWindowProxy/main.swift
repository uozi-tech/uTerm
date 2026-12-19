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
        // 切到其他 App 时临时清掉自动隐藏菜单栏与程序坞，避免前台别的 App 被压着菜单栏。
        NSApp.presentationOptions = []
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        syncPresentationOptions()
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
            onUserClosed: { [weak self] in
                self?.handleWindowClosedLocally(windowID: windowID)
            }
        )
        cascadeIndex += 1
        windows[windowID] = controller
        if !windowOrder.contains(windowID) { windowOrder.append(windowID) }
        if activeWindowID == nil { activeWindowID = windowID }

        if spec.minimized {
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

// MARK: - 无边框可调尺寸代理窗口（彻底消除 .titled 与 .darkAqua 叠加的系统黑边）

@MainActor
final class ProxyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// 系统的 `performClose` 要找标题栏上的关闭按钮，无边框窗口没有，什么都不做（红灯、⌘W 都关不掉）。
    override func performClose(_ sender: Any?) {
        if delegate?.windowShouldClose?(self) ?? true { close() }
    }
}

// MARK: - 单窗口控制器（每扇远端窗口对应一个 ProxyWindowController）

@MainActor
final class ProxyWindowController: NSObject, NSWindowDelegate {
    let windowID: UInt32
    let window: NSWindow
    let canvasView: ProxyCanvasView
    let presenter: ProxyMetalPresenter?

    var closedByHost = false
    private(set) var displayTitle: String = ""
    private var syncedContentSize: CGSize?
    private var liveResizeTimer: Timer?
    private var lastLiveRefitAt: ContinuousClock.Instant?
    private var lastVisibility: WindowProxyWire.WindowVisibilityDTO?
    private var occlusionObserver: NSObjectProtocol?

    private let onRefit: (CGSize, Bool) -> Void
    /// 跟着远端全屏时记着进入前的窗口位置、样式与尺寸约束（nil = 没在全屏）。
    private struct FullScreenRestoreState {
        var frame: NSRect
        var styleMask: NSWindow.StyleMask
        var minSize: NSSize
        var maxSize: NSSize
        var contentMinSize: NSSize
        var contentMaxSize: NSSize
    }
    private var fullScreenRestore: FullScreenRestoreState?
    var isRemoteFullScreen: Bool { fullScreenRestore != nil }
    var canToggleRemoteFullScreen: Bool
    private var fullScreenExit: DispatchWorkItem?
    private let onFocusChanged: (Bool) -> Void
    private let onVisibilityChanged: (WindowProxyWire.WindowVisibilityDTO) -> Void
    private let onToggleRemoteFullScreen: () -> Void
    private let onFullScreenStateChanged: () -> Void
    private let onUserClosed: () -> Void

    init(windowID: UInt32,
         appName: String,
         macName: String,
         spec: WindowProxyWire.WindowOpenDTO,
         cascadeOffset: CGFloat,
         presenter: ProxyMetalPresenter?,
         strings: WindowProxyWire.UIStrings,
         onInput: @escaping (WindowProxyWire.InputEvent) -> Void,
         onPaste: @escaping () -> Void,
         onToggleSound: @escaping () -> Void,
         onUnlock: @escaping (String) -> Void,
         onCancelAuthPrompt: @escaping () -> Void,
         onBringBack: @escaping () -> Void,
         onRefit: @escaping (CGSize, Bool) -> Void,
         onFocusChanged: @escaping (Bool) -> Void,
         onVisibilityChanged: @escaping (WindowProxyWire.WindowVisibilityDTO) -> Void,
         onCycleWindows: @escaping (Bool) -> Bool,
         onToggleRemoteFullScreen: @escaping () -> Void,
         onFullScreenStateChanged: @escaping () -> Void,
         onUserClosed: @escaping () -> Void) {
        self.windowID = windowID
        self.presenter = presenter
        self.canToggleRemoteFullScreen = spec.canToggleFullScreen
        self.onRefit = onRefit
        self.onFocusChanged = onFocusChanged
        self.onVisibilityChanged = onVisibilityChanged
        self.onToggleRemoteFullScreen = onToggleRemoteFullScreen
        self.onFullScreenStateChanged = onFullScreenStateChanged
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
        self.displayTitle = titleText
        // 代码建的窗口默认在 close() 时自己再 release 一次，ARC 还会再放一次：关窗即崩（2026-12-17 真机）。
        win.isReleasedWhenClosed = false
        win.title = "\(titleText) · \(macName)"
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.minSize = NSSize(width: 240, height: 180)
        // 壳上没有图标（第一次开、远端没给）时，最小化后的角标是一块空白：不如不画。
        win.dockTile.showsApplicationBadge = FileManager.default.fileExists(
            atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/.icon.png").path)
        self.window = win

        let view = ProxyCanvasView(presenter: presenter, initialTitle: titleText, strings: strings)
        view.canControl = spec.canControl
        if spec.displayWidth > 0, spec.displayHeight > 0 {
            view.seedRemoteWindowSize(CGSize(width: spec.displayWidth, height: spec.displayHeight))
        }
        view.onInput = onInput
        view.onPaste = onPaste
        view.onToggleSound = onToggleSound
        view.onUnlock = onUnlock
        view.onCancelAuthPrompt = onCancelAuthPrompt
        view.onBringBack = onBringBack
        view.onCycleWindows = onCycleWindows
        view.onClose = { [weak win] in win?.performClose(nil) }
        view.onMinimize = { [weak win] in win?.miniaturize(nil) }
        view.updateBadge(macName: macName, isRDMA: spec.isRDMA, linkGbps: spec.rdmaLinkGbps)
        self.canvasView = view

        super.init()
        view.onZoom = { [weak self, weak win] in
            guard let self else { return }
            // 默认绿灯 `⤢` 语义为切换远端窗口原生全屏；按住 Option 点击（`+`）或老版本被控端回退传统本机 Zoom。
            if !NSEvent.modifierFlags.contains(.option), self.canToggleRemoteFullScreen {
                self.onToggleRemoteFullScreen()
                return
            }
            guard self.fullScreenRestore == nil else { return }
            win?.zoom(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
                self?.emitRefitCurrentSize(live: false)
            }
        }
        win.delegate = self
        win.contentView = view
        win.initialFirstResponder = view
        _ = win.makeFirstResponder(view)
        self.syncedContentSize = targetSize

        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: win, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.emitVisibilityIfChanged() }
        }
    }

    func teardown() {
        fullScreenExit?.cancel()
        fullScreenExit = nil
        if fullScreenRestore != nil {
            fullScreenRestore = nil
            onFullScreenStateChanged()
        }
        canvasView.closePopups()
        liveResizeTimer?.invalidate()
        liveResizeTimer = nil
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        canvasView.stopDisplayLink()
        presenter?.invalidate()
        canvasView.releasePressedKeys()
    }

    func applyTitle(_ title: String, appName: String, macName: String) {
        let display = title.isEmpty ? appName : title
        self.displayTitle = display
        window.title = "\(display) · \(macName)"
        canvasView.updatePlaceholderTitle(display)
    }

    func updateBadge(macName: String, isRDMA: Bool, linkGbps: Int?) {
        canvasView.updateBadge(macName: macName, isRDMA: isRDMA, linkGbps: linkGbps)
    }

    /// 远端窗口进、出全屏：本机的窗口跟着铺满屏幕（菜单栏、程序坞自动收起）、退出时回到原来的位置大小。
    /// 不用系统的全屏：没有边框的窗口进不去，而且要另开一个桌面、带一秒多的动画。
    func setRemoteFullScreen(_ on: Bool) {
        // 进全屏的过渡里会报来一两个中间值（实测约 0.1 秒）：退出晚一点认，免得窗口来回跳。
        fullScreenExit?.cancel()
        fullScreenExit = nil
        if on {
            applyFullScreen(true)
        } else if fullScreenRestore != nil {
            let work = DispatchWorkItem { [weak self] in self?.applyFullScreen(false) }
            fullScreenExit = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(350), execute: work)
        }
    }

    private func applyFullScreen(_ on: Bool) {
        guard on != (fullScreenRestore != nil), let screen = window.screen ?? NSScreen.main else { return }
        if on {
            fullScreenRestore = FullScreenRestoreState(
                frame: window.frame,
                styleMask: window.styleMask,
                minSize: window.minSize,
                maxSize: window.maxSize,
                contentMinSize: window.contentMinSize,
                contentMaxSize: window.contentMaxSize
            )
            // 先切换 presentationOptions 与画布全屏态，再移除 `.resizable`、锁死尺寸并 setFrame：
            // 否则无刘海屏上 `constrainFrameRect` 会按尚未收起的顶部菜单栏把窗口下压 24pt，且首帧 layout 会读到旧的全屏标志。
            onFullScreenStateChanged()
            canvasView.setFillsScreen(true)
            var frame = screen.frame
            frame.size.height -= screen.safeAreaInsets.top
            window.styleMask.remove(.resizable)
            window.isMovable = false
            window.minSize = frame.size
            window.maxSize = frame.size
            window.contentMinSize = frame.size
            window.contentMaxSize = frame.size
            window.setFrame(frame, display: true, animate: false)
        } else if let saved = fullScreenRestore {
            fullScreenRestore = nil
            syncedContentSize = nil
            onFullScreenStateChanged()
            canvasView.setFillsScreen(false)
            window.styleMask = saved.styleMask
            window.isMovable = true
            window.minSize = saved.minSize
            window.maxSize = saved.maxSize
            window.contentMinSize = saved.contentMinSize
            window.contentMaxSize = saved.contentMaxSize
            window.setFrame(saved.frame, display: true, animate: false)
        }
        window.hasShadow = !on
        window.invalidateShadow()
    }

    func syncWindowSize(to remote: CGSize) {
        guard fullScreenRestore == nil, !window.inLiveResize, !window.styleMask.contains(.fullScreen),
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
        canvasView.focusIfAppropriate()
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
        canvasView.focusIfAppropriate()
        emitVisibilityIfChanged()
    }

    func windowDidResize(_ notification: Notification) {
        hideLocalTrafficLights()
        guard fullScreenRestore == nil, window.inLiveResize else { return }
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
        guard fullScreenRestore == nil, size.width >= 200, size.height >= 150 else { return }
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
    private let bringBackButton = NSButton(title: "", target: nil, action: nil)
    private let soundButton = NSButton(title: "", target: nil, action: nil)
    private var soundOn: Bool?
    /// 伸出窗口外的菜单、面板画在这里。
    private var popupPanel: ProxyPopupPanel?
    private var strings: WindowProxyWire.UIStrings
    private var badge: (macName: String, isRDMA: Bool, linkGbps: Int?) = ("", false, nil)
    private var pillHideTimer: Timer?

    /// 发给那台 Mac 的键鼠。盖着解锁入口时不发（见 `holdsInput`）。
    var onInput: (WindowProxyWire.InputEvent) -> Void {
        get { { [weak self] in if self?.holdsInput != true { self?.rawInput($0) } } }
        set { rawInput = newValue }
    }
    private var rawInput: (WindowProxyWire.InputEvent) -> Void = { _ in }
    var onPaste: () -> Void = {}
    var onToggleSound: () -> Void = {}
    var onUnlock: (String) -> Void = { _ in }
    var onCancelAuthPrompt: () -> Void = {}
    private var lockOverlay: ProxyLockOverlay?
    /// 盖着解锁入口：键鼠不发给那台 Mac。
    private var holdsInput: Bool { lockOverlay?.blocksInput == true }
    var canControl = true
    var onBringBack: () -> Void = {}
    var onCycleWindows: (Bool) -> Bool = { _ in false }
    var onClose: () -> Void = {}
    var onMinimize: () -> Void = {}
    var onZoom: () -> Void = {}

    init(presenter: ProxyMetalPresenter?, initialTitle: String, strings: WindowProxyWire.UIStrings) {
        self.presenter = presenter
        self.strings = strings
        super.init(frame: .zero)
        let root = CALayer()
        // 首帧到达前保持深色不透明圆角底，窗口一弹出来立刻肉眼可见；首帧渲染后切透明，避免底色在圆角边缘渗出黑边。
        root.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1.0).cgColor
        root.cornerRadius = 16
        root.cornerCurve = .continuous
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        // macOS 14+ NSView.clipsToBounds 默认 false，挂为 NSWindow.contentView 时 AppKit 会把 layer.masksToBounds 重置成 clipsToBounds，
        // 必须显式设为 true 并在 pictureLayer 同步圆角裁切，圆角才会生效。
        clipsToBounds = true
        pictureLayer.cornerRadius = 16
        pictureLayer.cornerCurve = .continuous
        pictureLayer.masksToBounds = true
        pictureLayer.isGeometryFlipped = true
        root.addSublayer(pictureLayer)
        if let presenter {
            pictureLayer.addSublayer(presenter.layer)
            pictureLayer.addSublayer(presenter.directLayer)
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
                self?.matchPillToTitlebar()
            }
        }
        presenter?.setRefreshWantedHandler { [weak self] running in
            Task { @MainActor [weak self] in self?.setRefreshRunning(running) }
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
        lightsFrame = [
            trafficLightsView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            trafficLightsView.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            // 不知道远端的按钮在哪儿时垫的这一块：要盖得住 macOS 27 的（16 点大，最靠下到 34、最靠右到 80）。
            trafficLightsView.widthAnchor.constraint(equalToConstant: 92),
            trafficLightsView.heightAnchor.constraint(equalToConstant: 34),
        ]
        NSLayoutConstraint.activate(lightsFrame)
    }

    /// 左、上、宽、高。
    private var lightsFrame: [NSLayoutConstraint] = []
    private var remoteButtons: [CGRect] = []
    private var remoteWindowSize = CGSize.zero

    func seedRemoteWindowSize(_ size: CGSize) {
        if remoteWindowSize.width <= 0, size.width > 0 {
            remoteWindowSize = size
        }
    }

    /// 远端窗口自己的红绿灯在哪儿（点，相对它的左上角）。知道了就把本机的三个按钮正好叠在上面、不再垫底色；
    /// 不知道（老版本的 Mac、读不到）照旧放在左上角、垫一块标题栏颜色的底盖住远端的。
    func updateRemoteButtons(_ values: [Double]?, windowSize: CGSize) {
        let frames = WindowProxyCanvasLayout.mergedRemoteButtons(incoming: values, previous: remoteButtons)
        let nextSize = windowSize.width > 0 && windowSize.height > 0 ? windowSize : remoteWindowSize
        let changed = frames != remoteButtons || nextSize != remoteWindowSize
        remoteButtons = frames
        remoteWindowSize = nextSize
        if changed {
            syncMetalLayout()
        } else {
            placeTrafficLights()
        }
    }

    private func placeTrafficLights() {
        guard lightsFrame.count == 4 else { return }
        let placement = WindowProxyCanvasLayout.trafficLightPlacement(
            pictureFrame: pictureFrame,
            remoteWindowWidth: remoteWindowSize.width,
            remoteButtons: remoteButtons
        )
        let g = placement.groupFrame
        for (constraint, value) in zip(lightsFrame, [g.minX, g.minY, g.width, g.height]) where abs(constraint.constant - value) > 0.01 {
            constraint.constant = value
        }
        trafficLightsView.spots = placement.spots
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
        hoverPill.material = .popover
        hoverPill.blendingMode = .withinWindow
        hoverPill.state = .active
        hoverPill.wantsLayer = true
        hoverPill.layer?.cornerRadius = 12
        hoverPill.layer?.borderWidth = 0.5
        hoverPill.layer?.masksToBounds = true
        hoverPill.alphaValue = 0
        hoverPill.isHidden = true

        pillLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        pillLabel.setContentHuggingPriority(.required, for: .horizontal)

        let backBtn = bringBackButton
        backBtn.title = strings.bringBackButton
        backBtn.target = self
        backBtn.action = #selector(didTapBringBack)
        backBtn.bezelStyle = .inline
        backBtn.font = .systemFont(ofSize: 10.5, weight: .medium)
        backBtn.isBordered = false
        backBtn.contentTintColor = .labelColor

        let closeBtn = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: nil) ?? NSImage(),
                                target: self, action: #selector(didTapClose))
        closeBtn.isBordered = false
        closeBtn.contentTintColor = .secondaryLabelColor

        soundButton.target = self
        soundButton.action = #selector(didTapSound)
        soundButton.isBordered = false
        soundButton.contentTintColor = .labelColor
        soundButton.isHidden = true

        let stack = NSStackView(views: [pillLabel, soundButton, backBtn, closeBtn])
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
        matchPillToTitlebar()
    }

    /// 悬浮条压在远端标题栏上，深浅跟标题栏走，不跟本机的外观走。
    private func matchPillToTitlebar() {
        let appearance = trafficLightsView.appearance ?? NSAppearance(named: .darkAqua)
        hoverPill.appearance = appearance
        appearance?.performAsCurrentDrawingAppearance {
            hoverPill.layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    /// 走雷电时的绿色，和程序坞图标上的角标一个意思；浅底上压深一些才看得清。
    private static let rdmaTint = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.30, green: 0.86, blue: 0.50, alpha: 1) : NSColor(srgbRed: 0.04, green: 0.49, blue: 0.24, alpha: 1)
    }

    func updateBadge(macName: String, isRDMA: Bool, linkGbps: Int?) {
        badge = (macName, isRDMA, linkGbps)
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let text = NSMutableAttributedString(string: macName + "   ", attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        if isRDMA {
            let tint: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Self.rdmaTint]
            if let bolt = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold)) {
                let attachment = NSTextAttachment()
                attachment.image = bolt
                let mark = NSMutableAttributedString(attachment: attachment)
                mark.addAttributes(tint, range: NSRange(location: 0, length: mark.length))
                text.append(mark)
            }
            text.append(NSAttributedString(string: " " + (linkGbps.map { "\($0)G RDMA" } ?? "RDMA"), attributes: tint))
        } else {
            text.append(NSAttributedString(string: strings.remoteBadge,
                                           attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        }
        pillLabel.attributedStringValue = text
    }

    func updateSound(_ on: Bool?) {
        soundOn = on
        soundButton.isHidden = on == nil
        guard let on else { return }
        let hint = on ? strings.turnSoundOff : strings.turnSoundOn
        soundButton.image = NSImage(systemSymbolName: on ? "speaker.wave.2.fill" : "speaker.slash.fill", accessibilityDescription: hint)
        soundButton.contentTintColor = on ? .labelColor : .secondaryLabelColor
        soundButton.toolTip = hint
    }

    func applyStrings(_ newStrings: WindowProxyWire.UIStrings) {
        strings = newStrings
        updateSound(soundOn)
        bringBackButton.title = newStrings.bringBackButton
        updateBadge(macName: badge.macName, isRDMA: badge.isRDMA, linkGbps: badge.linkGbps)
    }

    @objc private func didTapSound() { onToggleSound() }
    @objc private func didTapBringBack() { onBringBack() }
    @objc private func didTapClose() { onClose() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        clipsToBounds = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        syncMetalLayout()
        window?.invalidateShadow()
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
        // 菜单、浮层伸出窗口时系统把整帧缩小，窗口内容不再是 1:1 像素：查「画面发虚」先看这一行。
        ProxyMetalPresenter.log.notice("窗口画面：内容占比 \(clampedFraction.width, format: .fixed(precision: 4))×\(clampedFraction.height, format: .fixed(precision: 4))，起点 \(clampedOrigin.x, format: .fixed(precision: 4)),\(clampedOrigin.y, format: .fixed(precision: 4))")
        syncMetalLayout()
    }

    // MARK: 屏幕刷新

    /// 只转发，不让 `CADisplayLink` 强持有视图。
    private final class RefreshTarget: NSObject {
        weak var presenter: ProxyMetalPresenter?
        @objc func tick(_ link: CADisplayLink) { presenter?.refreshTick() }
    }
    private var refreshLink: CADisplayLink?

    private func setRefreshRunning(_ running: Bool) {
        if running, refreshLink == nil, window != nil {
            let target = RefreshTarget()
            target.presenter = presenter
            let link = displayLink(target: target, selector: #selector(RefreshTarget.tick(_:)))
            link.add(to: .main, forMode: .common)
            refreshLink = link
        }
        refreshLink?.isPaused = !running
        presenter?.refreshRunningChanged(running && refreshLink != nil)
    }

    func stopDisplayLink() {
        refreshLink?.invalidate()
        refreshLink = nil
        presenter?.refreshRunningChanged(false)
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
        let screenVis = (window?.screen ?? NSScreen.main)?.visibleFrame.size
        let targetPicture = WindowProxyCanvasLayout.pictureFrame(
            bounds: bounds,
            framePixelSize: framePixelSize,
            contentFraction: contentFraction,
            remoteWindowSize: remoteWindowSize,
            screenVisibleSize: screenVis,
            fillsScreen: trafficLightsView.isHidden
        )
        pictureFrame = targetPicture
        placeTrafficLights()

        let videoWidth = targetPicture.width / fw
        let videoHeight = targetPicture.height / fh
        let videoRect = CGRect(
            x: -contentOrigin.x * videoWidth,
            // `pictureLayer` 里 y 朝上（视图翻一次、它自己又翻一次）：内容在画面的上面，要按顶边对齐，下面空着的那截才裁得掉。
            // 写成 0 就成了按底边对齐：顶上被裁掉、底下露出系统补的黑（2026-12-17 真机）。
            y: targetPicture.height - videoHeight + contentOrigin.y * videoHeight,
            width: videoWidth,
            height: videoHeight
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if pictureLayer.frame != targetPicture { pictureLayer.frame = targetPicture }
        if let presenter {
            for layer in [presenter.layer, presenter.directLayer] {
                if layer.frame != videoRect { layer.frame = videoRect }
                if layer.contentsScale != scale { layer.contentsScale = scale }
            }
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
        if !trafficLightsView.isHidden && trafficLightsView.frame.contains(point) { return true }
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

    func focusIfAppropriate() {
        guard !holdsInput,
              let window,
              !(window.firstResponder is NSTextView),
              window.firstResponder !== self else { return }
        window.makeFirstResponder(self)
    }

    override func mouseEntered(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        mouseInside = true
        lastPointerInView = p
        if window?.isKeyWindow == true { focusIfAppropriate() }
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
        let x = (point.x - rect.minX) / w, y = (point.y - rect.minY) / h
        // 伸出窗口外的菜单上照实给（可以小于 0、大于 1），别处夹在窗口里。
        if let popupPanel, popupPanel.isVisible, popupPanel.area.contains(point) { return (Float(x), Float(y)) }
        return (Float(min(1, max(0, x))), Float(min(1, max(0, y))))
    }

    // MARK: 跟着远端全屏

    private var windowedBackground: CGColor??

    /// 铺满屏幕时去掉圆角和红绿灯，画面四周垫黑（画面和屏幕比例不一样时两边不透出桌面）。
    func setFillsScreen(_ on: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if on, windowedBackground == nil { windowedBackground = .some(layer?.backgroundColor) }
        layer?.backgroundColor = on ? NSColor.black.cgColor : (windowedBackground ?? layer?.backgroundColor)
        if !on { windowedBackground = nil }
        layer?.cornerRadius = on ? 0 : 16
        pictureLayer.cornerRadius = on ? 0 : 16
        CATransaction.commit()
        trafficLightsView.isHidden = on
        needsLayout = true
    }

    // MARK: 那台 Mac 锁着屏

    func showLock(_ notice: WindowProxyWire.LockNotice?) {
        guard let notice else {
            guard let overlay = lockOverlay else { return }
            lockOverlay = nil
            overlay.removeFromSuperview()
            focusIfAppropriate()
            return
        }
        let wasHolding = holdsInput
        let overlay = lockOverlay ?? {
            let view = ProxyLockOverlay()
            view.onSubmit = { [weak self] in self?.onUnlock($0) }
            view.onCancel = { [weak self] in self?.onCancelAuthPrompt() }
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            // 红绿灯和悬浮条留在上面：锁着也要能关窗、回 uTerm。
            addSubview(view, positioned: .below, relativeTo: subviews.first { $0 === trafficLightsView || $0 === hoverPill })
            lockOverlay = view
            return view
        }()
        // 先松开按着的键再盖（盖上之后就不发了）。
        if notice.form != nil, !wasHolding {
            closePopups()
            releasePressedKeys()
        }
        overlay.apply(notice)
        if wasHolding && !holdsInput {
            focusIfAppropriate()
        }
    }

    // MARK: 伸出窗口外的菜单

    func showPopups(_ overlay: RemotePopupOverlay) {
        guard !overlay.isGone, let window, pictureFrame.width >= 16, let image = ProxyPopupPanel.image(overlay) else {
            if let popupPanel {
                window?.removeChildWindow(popupPanel)
                popupPanel.orderOut(nil)
            }
            return
        }
        let scale = pictureFrame.width / max(1, overlay.windowSize.width)
        let area = CGRect(x: pictureFrame.minX + overlay.frame.minX * scale, y: pictureFrame.minY + overlay.frame.minY * scale,
                          width: overlay.frame.width * scale, height: overlay.frame.height * scale)
        let panel = popupPanel ?? ProxyPopupPanel(canvas: self)
        popupPanel = panel
        panel.show(image, area: area, frame: window.convertToScreen(convert(area, to: nil)))
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
    }

    func closePopups() { showPopups(.gone) }

    /// 浮层上的鼠标事件：和落在窗口里的一样发，坐标换成相对窗口的。
    func handlePopupEvent(_ event: NSEvent) {
        guard let window, let panel = event.window else { return }
        let point = convert(window.convertPoint(fromScreen: panel.convertPoint(toScreen: event.locationInWindow)), from: nil)
        switch event.type {
        case .leftMouseDown: sendMouseButton(event, at: point, buttonRaw: 0, down: true)
        case .leftMouseUp: sendMouseButton(event, at: point, buttonRaw: 0, down: false)
        case .rightMouseDown: sendMouseButton(event, at: point, buttonRaw: 1, down: true)
        case .rightMouseUp: sendMouseButton(event, at: point, buttonRaw: 1, down: false)
        case .scrollWheel:
            if event.momentumPhase.isEmpty && !event.phase.contains(.mayBegin)
                && (event.phase.isEmpty || event.phase.contains(.began)) {
                let n = normalized(point)
                onInput(.move(x: n.0, y: n.1))
            }
            scrollWheel(with: event)
        default:
            (remoteCursor ?? .arrow).set()
            let n = normalized(point)
            onInput(.move(x: n.0, y: n.1))
        }
    }

    private static func mapModifiers(_ flags: NSEvent.ModifierFlags) -> UInt16 {
        var bits: UInt16 = 0
        if flags.contains(.shift) { bits |= 1 << 0 }
        if flags.contains(.control) { bits |= 1 << 1 }
        if flags.contains(.option) { bits |= 1 << 2 }
        if flags.contains(.command) { bits |= 1 << 3 }
        if flags.contains(.capsLock) { bits |= 1 << 4 }
        if flags.contains(.function) { bits |= 1 << 5 }
        return bits
    }

    private static func modifierFlag(forKeyCode code: UInt16) -> NSEvent.ModifierFlags? {
        switch code {
        case 0x38, 0x3C: return .shift
        case 0x3B, 0x3E: return .control
        case 0x3A, 0x3D: return .option
        case 0x37, 0x36: return .command
        case 0x39: return .capsLock
        case 0x3F: return .function
        default: return nil
        }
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
        // 指针停在本地红绿灯或顶部悬浮药丸上时不向远端同步坐标，避免触发远端顶部控件或胶囊。
        guard !isOverLocalChrome(p) else { return }
        if window?.isKeyWindow == true { focusIfAppropriate() }
        let n = normalized(p)
        onInput(.move(x: n.0, y: n.1))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        if isOverLocalChrome(p) {
            if !hoverPill.isHidden && hoverPill.frame.contains(p) {
                window?.performDrag(with: event)
            }
            return
        }
        let rel = event.modifierFlags.intersection([.option, .command, .control, .shift])
        if !trafficLightsView.isHidden {
            if rel == .option {
                window?.performDrag(with: event)
                return
            }
            if p.y >= 0 && p.y <= 34 && p.x >= 90 && p.x <= bounds.width - 8 {
                pendingDragDown = event
                pendingDragOrigin = p
                return
            }
        }
        sendMouseButton(event, buttonRaw: 0, down: true)
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let down = pendingDragDown, let origin = pendingDragOrigin {
            // 适当放宽到 8 pt，避免点击 Chrome 标签页时轻微手抖误判成拖窗。
            if hypot(p.x - origin.x, p.y - origin.y) >= 8 {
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
            // 留出 16 ms 离散间隔再发抬起，避免 Chromium / Electron 丢弃 0 ms 同帧按下抬起点击。
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in
                self?.sendMouseButton(event, buttonRaw: 0, down: false)
            }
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
    override func otherMouseDown(with event: NSEvent) {
        focusIfAppropriate()
        sendMouseButton(event, buttonRaw: 2, down: true)
    }
    override func otherMouseUp(with event: NSEvent) { sendMouseButton(event, buttonRaw: 2, down: false) }

    private func sendMouseButton(_ event: NSEvent, buttonRaw: UInt8, down: Bool) {
        sendMouseButton(event, at: convert(event.locationInWindow, from: nil), buttonRaw: buttonRaw, down: down)
    }

    private func sendMouseButton(_ event: NSEvent, at point: CGPoint, buttonRaw: UInt8, down: Bool) {
        let n = normalized(point)
        if down { pressedButtons.insert(buttonRaw) } else { pressedButtons.remove(buttonRaw) }
        onInput(.button(buttonRaw: buttonRaw, down: down,
                        clickCount: UInt8(clamping: max(1, event.clickCount)),
                        x: n.0, y: n.1, modifiersRaw: Self.mapModifiers(event.modifierFlags)))
    }

    override func scrollWheel(with event: NSEvent) {
        // 手指刚碰到触控板 / Magic Mouse（`mayBegin`）尚未产生滚动：不能发 `.none` 过去，否则会提前掐断远端正在滑行的惯性。
        if event.momentumPhase.isEmpty && event.phase.contains(.mayBegin) { return }
        let phaseRaw: UInt8
        if event.phase.isEmpty {
            phaseRaw = 0
        } else if event.phase.contains(.began) {
            phaseRaw = 1
        } else if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            phaseRaw = 3
        } else {
            phaseRaw = 2
        }
        let momRaw: UInt8
        if event.momentumPhase.isEmpty {
            momRaw = 0
        } else if event.momentumPhase.contains(.began) {
            momRaw = 1
        } else if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
            momRaw = 3
        } else {
            momRaw = 2
        }
        let tsNanos: UInt64?
        if let cg = event.cgEvent, cg.timestamp > 0 {
            tsNanos = cg.timestamp
        } else if event.timestamp.isFinite, event.timestamp > 0 {
            tsNanos = UInt64((event.timestamp * 1_000_000_000).rounded())
        } else {
            tsNanos = nil
        }
        onInput(.scroll(dx: Float(event.scrollingDeltaX), dy: Float(event.scrollingDeltaY),
                        precise: event.hasPreciseScrollingDeltas, phaseRaw: phaseRaw,
                        momentumRaw: momRaw, timestampNanos: tsNanos))
    }

    override func keyDown(with event: NSEvent) {
        guard canControl, !holdsInput else { return }
        let rel = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if rel == .command && event.keyCode == 9 && !event.isARepeat { // ⌘V
            onPaste()
            return
        }
        pressedKeys.insert(event.keyCode)
        onInput(.key(code: event.keyCode, down: true, modifiersRaw: Self.mapModifiers(event.modifierFlags)))
    }

    override func keyUp(with event: NSEvent) {
        guard pressedKeys.remove(event.keyCode) != nil else { return }
        onInput(.key(code: event.keyCode, down: false, modifiersRaw: Self.mapModifiers(event.modifierFlags)))
    }

    override func flagsChanged(with event: NSEvent) {
        guard canControl, !holdsInput, let flag = Self.modifierFlag(forKeyCode: event.keyCode) else { return }
        let mods = Self.mapModifiers(event.modifierFlags)
        if flag == .capsLock {
            onInput(.key(code: event.keyCode, down: true, modifiersRaw: mods))
            onInput(.key(code: event.keyCode, down: false, modifiersRaw: mods))
            return
        }
        let down = event.modifierFlags.contains(flag)
        if down {
            pressedKeys.insert(event.keyCode)
        } else {
            pressedKeys.remove(event.keyCode)
        }
        onInput(.key(code: event.keyCode, down: down, modifiersRaw: mods))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, !holdsInput,
           let window, window.isKeyWindow, !(window.firstResponder is NSTextView),
           window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        guard window?.firstResponder === self, event.type == .keyDown, !holdsInput else { return super.performKeyEquivalent(with: event) }
        let rel = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // ⌘Q 退出此远端 App 代理进程；⌘M 最小化；⌘H 隐藏；多窗口打开时 ⌘`/⌘~ 同 App 内切窗。
        // ⌘W 在可控时直接透传给远端 App（用于关闭浏览器/编辑器标签页，远端单窗关闭后会经拓扑/流同步自动收掉本机代理窗）；只读旁观时才本地关窗。
        if rel == .command && event.keyCode == 12 { // ⌘Q
            releasePressedKeys()
            NSApp.terminate(nil)
            return true
        }
        if !canControl && rel == .command && event.keyCode == 13 { // 旁观态 ⌘W
            window?.performClose(nil)
            return true
        }
        if (rel == .command || rel == [.command, .shift]) && event.keyCode == 50 { // ⌘` / ⌘~
            if onCycleWindows(rel.contains(.shift)) {
                return true
            }
        }
        if rel == .command && event.keyCode == 46 { // ⌘M
            releasePressedKeys()
            window?.miniaturize(nil)
            return true
        }
        if rel == .command && event.keyCode == 4 { // ⌘H
            releasePressedKeys()
            NSApp.hide(nil)
            return true
        }
        guard canControl else { return super.performKeyEquivalent(with: event) }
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

// MARK: - 原生 macOS 27 红绿灯容器（自适应标题栏底色遮盖系统 `[📺👤]` 共享徽章 + 内嵌真实 NSWindow.standardWindowButton）

@MainActor
/// 画伸出窗口外的菜单、面板：透明、没有边框，挂在窗口上跟着走；不抢焦点，鼠标事件交给画布按窗口坐标发出去。
/// 全透明的地方系统自己会让点击穿过去。
final class ProxyPopupPanel: NSPanel {
    private final class Content: NSView {
        weak var canvas: ProxyCanvasView?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        }
        override func mouseMoved(with event: NSEvent) { canvas?.handlePopupEvent(event) }
        override func mouseDown(with event: NSEvent) { canvas?.handlePopupEvent(event) }
        override func mouseUp(with event: NSEvent) { canvas?.handlePopupEvent(event) }
        override func mouseDragged(with event: NSEvent) { canvas?.handlePopupEvent(event) }
        override func rightMouseDown(with event: NSEvent) { canvas?.handlePopupEvent(event) }
        override func rightMouseUp(with event: NSEvent) { canvas?.handlePopupEvent(event) }
        override func scrollWheel(with event: NSEvent) { canvas?.handlePopupEvent(event) }
    }

    /// 在画布坐标里占的地方。
    private(set) var area = CGRect.zero
    private let content = Content()

    init(canvas: ProxyCanvasView) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        content.canvas = canvas
        content.wantsLayer = true
        content.layer?.contentsGravity = .resize
        contentView = content
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(_ image: CGImage, area: CGRect, frame: CGRect) {
        self.area = area
        if self.frame != frame { setFrame(frame, display: false) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.layer?.contents = image
        CATransaction.commit()
        if !isVisible { orderFront(nil) }
    }

    static func image(_ overlay: RemotePopupOverlay) -> CGImage? {
        guard let provider = CGDataProvider(data: overlay.pixels as CFData), let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return CGImage(width: overlay.pixelWidth, height: overlay.pixelHeight, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: overlay.pixelWidth * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// 那台 Mac 锁着屏或弹着系统验证框时盖在画面上的提示。需要密码时接管键鼠（锁屏压暗居中，验证框停在底部卡片）；只提示时不挡操作。
final class ProxyLockOverlay: NSView, NSTextFieldDelegate {
    var onSubmit: (String) -> Void = { _ in }
    var onCancel: () -> Void = {}
    private(set) var blocksInput = false
    private let titleLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let field = NSSecureTextField()
    private let button = NSButton(title: "", target: nil, action: nil)
    private let cancelButton = NSButton(title: "", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let form = NSStackView()
    private let card = NSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .white
        messageLabel.font = .systemFont(ofSize: 12.5)
        messageLabel.textColor = NSColor.white.withAlphaComponent(0.78)
        messageLabel.alignment = .center
        messageLabel.preferredMaxLayoutWidth = 420
        field.delegate = self
        field.target = self
        field.action = #selector(submit)
        field.bezelStyle = .roundedBezel
        field.widthAnchor.constraint(equalToConstant: 200).isActive = true
        button.target = self
        button.action = #selector(submit)
        button.bezelStyle = .rounded
        button.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.isHidden = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.appearance = NSAppearance(named: .darkAqua)
        form.setViews([field, button, cancelButton], in: .center)
        form.spacing = 8
        // 转圈单独占一行：和输入框放同一行时，输入框藏起来后它会靠到行首。
        let stack = NSStackView(views: [titleLabel, messageLabel, form, spinner])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.wantsLayer = true
        card.layer?.cornerRadius = 12
        card.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        addSubview(card)
        appearance = NSAppearance(named: .darkAqua)
        centered = [card.centerXAnchor.constraint(equalTo: centerXAnchor), card.centerYAnchor.constraint(equalTo: centerYAnchor)]
        bottom = [card.centerXAnchor.constraint(equalTo: centerXAnchor), card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20)]
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            card.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    private var centered: [NSLayoutConstraint] = []
    private var bottom: [NSLayoutConstraint] = []

    func apply(_ notice: WindowProxyWire.LockNotice) {
        blocksInput = notice.form != nil
        let dims = blocksInput && notice.shouldDimScreen
        titleLabel.stringValue = notice.title
        titleLabel.isHidden = notice.form == nil
        messageLabel.stringValue = notice.message
        field.placeholderString = notice.form?.placeholder
        button.title = notice.form?.button ?? ""
        if let cancelTitle = notice.form?.cancelButton, !cancelTitle.isEmpty {
            cancelButton.title = cancelTitle
            cancelButton.isHidden = false
        } else {
            cancelButton.isHidden = true
        }
        form.isHidden = notice.form == nil || notice.working
        spinner.isHidden = !notice.working
        if notice.working { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        layer?.backgroundColor = dims ? NSColor.black.withAlphaComponent(0.75).cgColor : nil
        card.layer?.backgroundColor = dims ? nil : NSColor.black.withAlphaComponent(blocksInput ? 0.82 : 0.65).cgColor
        NSLayoutConstraint.deactivate(dims ? bottom : centered)
        NSLayoutConstraint.activate(dims ? centered : bottom)
        button.isEnabled = !field.stringValue.isEmpty
        if blocksInput, !form.isHidden, field.currentEditor() == nil { window?.makeFirstResponder(field) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if blocksInput, !form.isHidden { window?.makeFirstResponder(field) }
    }

    func controlTextDidChange(_ notification: Notification) { button.isEnabled = !field.stringValue.isEmpty }

    @objc private func submit() {
        let password = field.stringValue
        guard !password.isEmpty else { return }
        field.stringValue = ""
        onSubmit(password)
    }

    @objc private func cancel() {
        field.stringValue = ""
        onCancel()
    }

    // 只是一句说明时不挡鼠标；盖住画面时鼠标到此为止，不再传给下面的画布。
    override func hitTest(_ point: NSPoint) -> NSView? { blocksInput ? super.hitTest(point) ?? self : nil }
    override func mouseDown(with event: NSEvent) { if !form.isHidden { window?.makeFirstResponder(field) } }
    override func mouseUp(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

final class ProxyTrafficLightsView: NSView {
    var onClose: () -> Void = {}
    var onMinimize: () -> Void = {}
    var onZoom: () -> Void = {}
    var isWindowActive: Bool = true {
        didSet {
            // 点了最小化之后鼠标不再「移出」这里：窗口回来时按此刻的位置重新算。
            updateHover(window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false)
            refreshButtons()
        }
    }

    private var titlebarRGB: (CGFloat, CGFloat, CGFloat) = (0.11, 0.11, 0.11)
    /// 远端窗口的三个按钮在这个视图里的位置：本机的按钮叠在上面，不垫底色。nil = 不知道，自己排、垫底色。
    var spots: [CGRect]? {
        didSet {
            guard spots != oldValue else { return }
            needsLayout = true
            needsDisplay = true
        }
    }
    private var isHovered = false
    private var trackingArea: NSTrackingArea?
    private let nativeButtons: [NSButton]

    override init(frame frameRect: NSRect) {
        let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        self.nativeButtons = kinds.compactMap { NSWindow.standardWindowButton($0, for: .titled) }
        super.init(frame: frameRect)
        wantsLayer = true
        let actions: [Selector] = [#selector(didTapClose), #selector(didTapMinimize), #selector(didTapZoom)]
        for (idx, btn) in nativeButtons.enumerated() {
            btn.target = self
            btn.action = actions[idx]
            addSubview(btn)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// AppKit `_NSThemeWidgetCell` 通过此协议向父视图查询整组红绿灯的悬停态，确保原生组合悬停符号同步显隐。
    @objc func _mouseInGroup(_ button: NSButton) -> Bool { isHovered }

    @objc private func didTapClose() { onClose() }
    @objc private func didTapMinimize() { onMinimize() }
    @objc private func didTapZoom() { onZoom() }

    func updateTitlebarColor(r: CGFloat, g: CGFloat, b: CGFloat) {
        titlebarRGB = (r, g, b)
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        let desired = NSAppearance(named: luminance > 0.5 ? .aqua : .darkAqua)
        if appearance?.name != desired?.name {
            appearance = desired
        }
        needsDisplay = true
        refreshButtons()
    }

    private func refreshButtons() {
        for btn in nativeButtons {
            btn.needsDisplay = true
        }
    }

    override func layout() {
        super.layout()
        // 不知道远端的按钮在哪儿时照 macOS 27 带工具栏窗口的位置摆（相对窗口 18、41、64，中心高 26）。
        let leading: CGFloat = 12
        let pitch: CGFloat = 23
        for (idx, btn) in nativeButtons.enumerated() {
            let size = btn.frame.size.width > 0 ? btn.frame.size : CGSize(width: 14, height: 14)
            if let spots, idx < spots.count {
                btn.frame = CGRect(x: (spots[idx].midX - size.width / 2).rounded(), y: (spots[idx].midY - size.height / 2).rounded(),
                                   width: size.width, height: size.height)
                continue
            }
            let x = leading + CGFloat(idx) * pitch
            let y = (20 - size.height / 2).rounded()
            btn.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { updateHover(true) }
    override func mouseExited(with event: NSEvent) { updateHover(false) }

    /// 鼠标进到这一组里，三个按钮一起露出符号。光重画不够（macOS 27）：按钮自己记着悬停态，只在 `mouseEnteredOrExited`
    /// 里来问 `_mouseInGroup`，系统自己又只给绿灯装了跟踪区，不叫一声就只有绿灯有符号。
    private func updateHover(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        let update = NSSelectorFromString("mouseEnteredOrExited")
        for button in nativeButtons where button.responds(to: update) { button.perform(update) }
        refreshButtons()
    }

    override func mouseDown(with event: NSEvent) {
        // 点在红绿灯周围留白区允许直接拖窗，不穿透到远端 `[📺👤]` 共享徽章。
        window?.performDrag(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let (r, g, b) = titlebarRGB
        if spots != nil {
            // 按钮正好叠在远端的那三个上面：只在每个按钮底下垫一个同样大的圆点盖住远端的（两边的窗口谁在前台不一定一样，
            // 本机的按钮不在前台时是半透明的，不垫会透出远端那个的颜色）。圆点被按钮自己盖着，看不出边。
            ctx.setFillColor(NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0).cgColor)
            for button in nativeButtons {
                // 大一点点：远端那个的抗锯齿边不透出来。
                let side = min(button.frame.width, button.frame.height) + 2
                ctx.fillEllipse(in: CGRect(x: button.frame.midX - side / 2, y: button.frame.midY - side / 2, width: side, height: side))
            }
            return
        }
        // 用与远端标题栏一致的实底圆角块完整盖住 ScreenCaptureKit 自动绘制的 `[📺👤]` 共享胶囊。
        let coverPath = CGPath(roundedRect: bounds, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.setFillColor(NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0).cgColor)
        ctx.addPath(coverPath)
        ctx.fillPath()
    }
}

// MARK: - 入口

private func argValue(_ flag: String) -> String? {
    let args = CommandLine.arguments
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

/// 从壳（`~/Library/Caches/…/ProxyShims/<App>.app`）启动时，对壳里的占用标记加共享锁直到进程退出：
/// 辅助程序清理旧壳时拿不到排他锁就知道有进程在用、不删（见 `ShellAgentServer.windowProxyShimInUseFile`）。
/// 从包里直接启动时没有这个文件，什么都不做。fd 故意不关，进程退出时锁随之释放。
private func holdShimInUseLock() {
    let marker = Bundle.main.bundleURL.appendingPathComponent("Contents/.in-use").path
    let fd = open(marker, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return }
    _ = flock(fd, LOCK_SH)
}

@MainActor
private func runProxyApp() {
    // 辅助程序拉起前的自检（`ShellAgentServer.launchableWindowProxy`）：能跑到这里就说明系统放行。
    if CommandLine.arguments.contains("--probe") {
        print("ok")
        exit(0)
    }
    holdShimInUseLock()
    if !WindowProxySurfaceInbox.shared.start() { ProxyMetalPresenter.log.error("没拿到交接画面表面的端口，改走逐帧拷贝") }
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
