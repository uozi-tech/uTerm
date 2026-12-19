#if os(macOS)
import AppKit
import CoreImage
import CoreVideo
import Foundation
import IOSurface
import Metal
import Observation
import os
import SwiftUI

/// 融合模式 P2 主进程侧「按远端 App 维度独立 Dock / ⌘Tab 多窗口代理」总控中心：
/// - 索引键由 `(macID, windowID)` 升级为 `(macID, appKey)`（优先远端 PID → Bundle ID → 兜底 App 名），
///   同一个远端 App 多个窗口复用同一个 `uTermWindowProxy` 进程（原生支持 `⌘Tab` 独立切换、`⌘~` 同 App 内切窗与独立 `NSApp.mainMenu`），
///   不同远端 App 各自运行独立代理进程并存；
/// - 复用 uTerm 主进程已建立的 `RemoteMacClient` 与 80 Gbps 雷电 RDMA 会话（零额外硬件 QP），
///   按 12 字节帧头中的 `windowID` 多路复用零拷贝 `IOSurfaceID` 帧与键鼠/菜单/尺寸/焦点/可见性消息；
/// - 自动订阅被控端窗口拓扑推送（`NSWorkspace` + `AXObserver` + 轻量 `CGWindowList` diff），远端新建/关闭/最小化/改标题尺寸/退出 App 实时同步；
/// - 本地代理窗最小化或完全被遮挡、或远端窗口最小化时自动通过 `desktopPause` 节流，恢复可见立刻唤醒；
/// - 主进程退出或远端断连时立刻关闭匿名 `socketpair`，所有代理进程随 EOF 秒退，绝不残留 Dock 僵尸图标。
@MainActor
final class RemoteWindowProxyHub {
    static let shared = RemoteWindowProxyHub()

    struct AppProxyKey: Hashable, Sendable {
        let macID: String
        let appKey: String
    }

    private struct WindowLookupKey: Hashable, Sendable {
        let macID: String
        let windowID: UInt32
    }

    /// 解码出来的 YUV 画面（没走雷电 RDMA 时）代理不能直接显示：在 GPU 上转成 BGRA 放进这里的表面再交过去。
    /// RGB 的原始帧不经过这里，收画面的那块表面直接交给代理。
    ///
    /// 表面有没有人在用看内核里的计数（`IOSurfaceIsInUse`）：在途的由 `WindowProxyFrameFlow` 记着，代理和系统显示着的它们自己记着。
    nonisolated final class SurfaceConverter: @unchecked Sendable {
        /// 正显示、等着上屏、被顶掉还没放掉的、在途的，加正在写的。用到才建。
        static let maxSurfaces = 6
        private var surfaces: [IOSurfaceRef] = []
        private var size = (width: 0, height: 0)
        private let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

        /// 转完才返回；所有表面都在用就返回 nil。只在 `WindowProxyFrameFlow` 的出帧队列上调用。
        func convert(_ image: CVPixelBuffer, context: CIContext) -> IOSurfaceRef? {
            let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
            guard width > 0, height > 0 else { return nil }
            if size != (width, height) {
                // 换尺寸：旧表面直接放掉，代理还显示着的由它自己持有。
                size = (width, height)
                surfaces = []
            }
            guard let surface = surfaces.first(where: { !IOSurfaceIsInUse($0) }) ?? makeSurface() else { return nil }
            context.render(CIImage(cvPixelBuffer: image), to: surface,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: colorSpace)
            return surface
        }

        private func makeSurface() -> IOSurfaceRef? {
            guard surfaces.count < Self.maxSurfaces else { return nil }
            let properties: [CFString: Any] = [
                kIOSurfaceWidth: size.width,
                kIOSurfaceHeight: size.height,
                kIOSurfaceBytesPerElement: 4,
                kIOSurfaceBytesPerRow: ((size.width * 4) + 63) & ~63,
                kIOSurfacePixelFormat: Int(kCVPixelFormatType_32BGRA),
            ]
            guard let surface = IOSurfaceCreate(properties as CFDictionary) else { return nil }
            IOSurfaceSetValue(surface, "IOSurfaceColorSpace" as CFString, "kCGColorSpaceDisplayP3" as CFString)
            surfaces.append(surface)
            return surface
        }
    }

    /// 代理能直接显示的原始帧（8-bit / 10-bit RGB）返回它自己的表面。
    nonisolated static func displayableSurface(of image: CVPixelBuffer) -> IOSurfaceRef? {
        switch CVPixelBufferGetPixelFormatType(image) {
        case kCVPixelFormatType_32BGRA, kCVPixelFormatType_ARGB2101010LEPacked:
            CVPixelBufferGetIOSurface(image)?.takeUnretainedValue()
        default:
            nil
        }
    }

    private final class WindowBinding {
        let windowID: UInt32
        let session: RemoteDesktopSession
        let onBringBack: @MainActor (RemoteDesktopWindowID) -> Void
        var observeTask: Task<Void, Never>?
        var isHiddenLocally = false
        var isMinimizedRemotely = false
        var lastTitle: String
        var lastSize: CGSize
        var closed = false
        /// 锁屏与系统验证提示（见 `lockNotice` / `authNotice`）。
        var unlocking = false
        var unlockError: String?
        var authWorking = false
        var authError: String?
        var activeAuthPrompt: RemoteDesktopAuthPrompt?
        var lock: WindowProxyWire.LockNotice?
        nonisolated let closedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
        nonisolated let converter = SurfaceConverter()

        init(windowID: UInt32, session: RemoteDesktopSession,
             initialTitle: String, initialSize: CGSize,
             onBringBack: @escaping @MainActor (RemoteDesktopWindowID) -> Void) {
            self.windowID = windowID
            self.session = session
            self.lastTitle = initialTitle
            self.lastSize = initialSize
            self.onBringBack = onBringBack
        }

        func applyEffectivePause() {
            session.setBackgrounded(isHiddenLocally || isMinimizedRemotely)
        }
    }

    private final class ActiveAppProxy {
        var key: AppProxyKey
        let mac: RemoteMacDirectory.Mac
        let directory: RemoteMacDirectory
        let client: RemoteMacClient
        /// 与代理进程相连的 socketpair 的唯一拥有者（所有写、关闭都经它）。
        nonisolated let channel: WindowProxyChannel
        let pid: Int32
        /// 哪些画面表面已经交给代理了。
        nonisolated let surfaceLedger: WindowProxySurfaceLedger
        /// 各窗口的帧流控，读线程收到 `frameDone` 时不经主线程直接放行（主线程忙时不拖慢出帧）。
        nonisolated let frameFlows = OSAllocatedUnfairLock<[UInt32: WindowProxyFrameFlow]>(initialState: [:])
        var appName: String
        var remotePID: Int32?
        var remoteBundleID: String?
        var appIconPNG: Data?
        var windows: [UInt32: WindowBinding] = [:]
        var activeWindowID: UInt32?
        /// 用户主动在本机点关闭（`⌘W` / ×）的远端窗口号：避免下一次拓扑 diff 又把它重新弹出来。
        var userClosedWindowIDs: Set<UInt32> = []
        /// 默认回调，用于拓扑自动创建新窗口时也能支持「回 uTerm」。
        let defaultBringBack: @MainActor (RemoteDesktopWindowID) -> Void
        var closed = false

        init(key: AppProxyKey, mac: RemoteMacDirectory.Mac, directory: RemoteMacDirectory,
             client: RemoteMacClient, channel: WindowProxyChannel, pid: Int32, surfaceLedger: WindowProxySurfaceLedger,
             appName: String, remotePID: Int32?, remoteBundleID: String?,
             defaultBringBack: @escaping @MainActor (RemoteDesktopWindowID) -> Void) {
            self.key = key
            self.mac = mac
            self.directory = directory
            self.client = client
            self.channel = channel
            self.pid = pid
            self.surfaceLedger = surfaceLedger
            self.appName = appName
            self.remotePID = remotePID
            self.remoteBundleID = remoteBundleID
            self.defaultBringBack = defaultBringBack
        }

        func send(kind: WindowProxyWire.Kind, windowID: UInt32 = 0, payload: Data = Data()) {
            guard !closed else { return }
            channel.send(kind: kind, windowID: windowID, payload: payload)
        }

        func matches(window: RemoteDesktopWindowSummary) -> Bool {
            if let rpid = remotePID, rpid > 0, let wpid = window.pid, wpid > 0 {
                return rpid == wpid
            }
            if let rbid = remoteBundleID, !rbid.isEmpty, let wbid = window.bundleID, !wbid.isEmpty {
                return rbid.caseInsensitiveCompare(wbid) == .orderedSame
            }
            return !appName.isEmpty && appName.caseInsensitiveCompare(window.app) == .orderedSame
        }

        func matchesTerminated(pids: Set<Int32>, bundleIDs: Set<String>) -> Bool {
            if let rpid = remotePID, rpid > 0, pids.contains(rpid) { return true }
            if let rbid = remoteBundleID, !rbid.isEmpty, bundleIDs.contains(rbid.lowercased()) { return true }
            return false
        }
    }

    private var proxies: [AppProxyKey: ActiveAppProxy] = [:]
    private var windowIndex: [WindowLookupKey: AppProxyKey] = [:]
    private var topologyWatchedClients: [String: RemoteMacClient] = [:]
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    /// 同一个远端 App 同时只拉起一个代理进程：双击、连点同一 App 的两个窗口时，后来的调用等前一次拉起的结果。
    private let spawnFlight = RemoteSingleFlight<AppProxyKey, Bool>()

    private init() {}

    /// 若该远端窗口已托管在某个独立代理进程内，直接激活该窗口并返回 true。
    func focusIfOpen(macID: String, windowID: UInt32) -> Bool {
        guard let key = windowIndex[WindowLookupKey(macID: macID, windowID: windowID)],
              let proxy = proxies[key], !proxy.closed,
              proxy.windows[windowID] != nil else {
            return false
        }
        proxy.send(kind: .focusWindow, windowID: windowID)
        NSRunningApplication(processIdentifier: proxy.pid)?.activate(options: [.activateAllWindows])
        return true
    }

    /// 以按 App 维度的独立 Dock & ⌘Tab 代理打开远端指定窗口：
    /// - 若该窗口已打开：直接前置聚焦；
    /// - 若同远端 App 的代理进程已存在（或正在拉起）：在它里面新增一扇 `NSWindow`（共享进程、Dock 图标、Metal 管线与菜单栏）；
    /// - 否则拉起该远端 App 专属的独立 `uTermWindowProxy` 进程。
    @discardableResult
    func openProxy(_ window: RemoteDesktopWindowSummary, macID: String, directory: RemoteMacDirectory,
                   onBringBack: @escaping @MainActor (RemoteDesktopWindowID) -> Void) async -> Bool {
        let windowID = window.id
        if focusIfOpen(macID: macID, windowID: windowID) { return true }
        guard let mac = directory.mac(id: macID) else { return false }

        let displayAppName = window.app.isEmpty ? "Remote App" : window.app
        let appKey = RemoteDesktopAppIdentity.canonicalKey(pid: window.pid, bundleID: window.bundleID, appName: displayAppName)
        let targetKey = AppProxyKey(macID: macID, appKey: appKey)
        func existing() -> ActiveAppProxy? {
            findExistingProxy(macID: macID, preferredKey: targetKey,
                              pid: window.pid, bundleID: window.bundleID, appName: displayAppName)
        }

        if existing() == nil {
            // 先查后拉起之间隔着 await：不经 `spawnFlight` 的话，两次调用都看不到对方，会拉起两个代理进程，
            // 后一个顶掉前一个在 `proxies` 里的位置，前一个的远端流、连接计数都没人收。
            let spawned = await spawnFlight.run(targetKey) { [weak self] in
                await self?.spawnProxy(key: targetKey, mac: mac, directory: directory, appName: displayAppName,
                                       remotePID: window.pid, remoteBundleID: window.bundleID,
                                       defaultBringBack: onBringBack) ?? false
            }
            guard spawned else { return false }
        }
        guard let proxy = existing() else { return false }
        proxy.userClosedWindowIDs.remove(windowID)
        let opened = await addWindow(
            to: proxy,
            windowID: windowID,
            titleHint: window.menuTitle,
            initialSize: window.size,
            minimized: false,
            activate: true,
            onBringBack: onBringBack
        )
        if !opened && proxy.windows.isEmpty {
            teardown(proxy)
            return false
        }
        return opened
    }

    /// 拉起一个代理进程、登记并连上这台 Mac。成功返回 true（之后能在 `proxies` 里按 `key` 找到它）。
    private func spawnProxy(key: AppProxyKey, mac: RemoteMacDirectory.Mac, directory: RemoteMacDirectory,
                            appName: String, remotePID: Int32?, remoteBundleID: String?,
                            defaultBringBack: @escaping @MainActor (RemoteDesktopWindowID) -> Void) async -> Bool {
        let spawned: (handle: FileHandle, pid: Int32)
        let client = directory.acquireClient(for: mac)
        do {
            let icon = await Self.icon(bundleID: remoteBundleID, client: client)
            spawned = try await LocalShellService.shared.client.spawnWindowProxy(appName: appName, macName: mac.name, iconPNG: icon)
        } catch {
            directory.releaseClient(macID: mac.id)
            AppLogger.info("独立 Dock 代理启动失败，回退内嵌原生窗口：\(error.localizedDescription)", category: RemoteLog.category)
            return false
        }

        let proxy = ActiveAppProxy(
            key: key,
            mac: mac,
            directory: directory,
            client: client,
            channel: WindowProxyChannel(handle: spawned.handle, label: "com.uozi.uTerm.WindowProxyHub.tx"),
            pid: spawned.pid,
            surfaceLedger: WindowProxySurfaceLedger { [agent = LocalShellService.shared.client, pid = spawned.pid] surface in
                agent.shareSurfaceWithWindowProxy(pid: pid, surface: LocalRDMASurfaceBox(surface: unsafeBitCast(surface, to: IOSurface.self)))
            },
            appName: appName,
            remotePID: remotePID,
            remoteBundleID: remoteBundleID,
            defaultBringBack: defaultBringBack
        )
        proxies[key] = proxy
        ensureTopologySubscription(macID: key.macID, client: client)
        startReadLoop(for: proxy)
        sendUIStrings(to: proxy)

        if client.state != .connected {
            await client.connect()
        }
        guard !proxy.closed, client.state == .connected else {
            teardown(proxy)
            return false
        }
        return true
    }

    /// 起代理之前先要图标：向那台 Mac 要（1 秒内没回就算了），没有就看本机有没有装同一个 App。
    private static func icon(bundleID: String?, client: RemoteMacClient) async -> Data? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        if client.state == .connected, client.supportsDesktopApps {
            let remote = await withTaskGroup(of: Data?.self) { group in
                group.addTask { try? await client.desktopAppIcons([bundleID])[bundleID] }
                group.addTask { try? await Task.sleep(for: .seconds(1)); return nil }
                defer { group.cancelAll() }
                return await group.next() ?? nil
            }
            if let remote, !remote.isEmpty { return remote }
        }
        guard let local = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return RemoteDesktopWindows.png(of: NSWorkspace.shared.icon(forFile: local.path), pixels: 256)
    }

    /// 代理进程界面上的文字按 uTerm 的界面语言翻好发过去（代理进程不带文案目录）。
    private func sendUIStrings(to proxy: ActiveAppProxy) {
        let macName = proxy.mac.name
        let strings = WindowProxyWire.UIStrings(
            bringBackMenu: String(localized: "将当前窗口切回 uTerm", comment: "融合模式代理窗口的 App 菜单项"),
            quitMenu: String(localized: "退出并断开此 App 投影", comment: "融合模式代理窗口的 App 菜单项：只结束本机的投影窗口"),
            loading: String(localized: "正在加载…"),
            bringBackButton: String(localized: "回到 uTerm", comment: "融合模式代理窗口顶部悬浮条上的按钮"),
            remoteBadge: String(localized: "远程控制"),
            dockBringBack: String(localized: "切回 uTerm（\(macName)）", comment: "融合模式代理的 Dock 右键菜单项，括号里是 Mac 名"),
            turnSoundOff: String(localized: "关闭声音"),
            turnSoundOn: String(localized: "打开声音")
        )
        if let data = try? JSONEncoder().encode(strings) {
            proxy.send(kind: .uiStrings, payload: data)
        }
    }

    func closeAll() {
        for proxy in Array(proxies.values) {
            teardown(proxy)
        }
    }

    /// 远端 Mac 断连时自动清理该 Mac 对应的全部代理进程，防止 Dock 残留假死/僵尸图标。
    func handleClientDisconnected(macID: String) {
        for proxy in proxies.values where proxy.key.macID == macID {
            teardown(proxy)
        }
    }

    // MARK: - 代理进程内多窗口管理

    private func findExistingProxy(macID: String, preferredKey: AppProxyKey,
                                   pid: Int32?, bundleID: String?, appName: String) -> ActiveAppProxy? {
        if let direct = proxies[preferredKey], !direct.closed { return direct }
        for proxy in proxies.values where proxy.key.macID == macID && !proxy.closed {
            if let pid, pid > 0, let rpid = proxy.remotePID, rpid == pid { return proxy }
            if let bundleID, !bundleID.isEmpty, let rbid = proxy.remoteBundleID,
               rbid.caseInsensitiveCompare(bundleID) == .orderedSame { return proxy }
            if (pid == nil || proxy.remotePID == nil),
               !appName.isEmpty, proxy.appName.caseInsensitiveCompare(appName) == .orderedSame {
                return proxy
            }
        }
        return nil
    }

    @discardableResult
    private func addWindow(to proxy: ActiveAppProxy,
                           windowID: UInt32,
                           titleHint: String,
                           initialSize: CGSize,
                           minimized: Bool,
                           activate: Bool,
                           onBringBack: @escaping @MainActor (RemoteDesktopWindowID) -> Void) async -> Bool {
        guard !proxy.closed else { return false }
        if proxy.windows[windowID] != nil {
            if activate {
                proxy.send(kind: .focusWindow, windowID: windowID)
                NSRunningApplication(processIdentifier: proxy.pid)?.activate(options: [.activateAllWindows])
            }
            return true
        }

        let reqSize = RemoteDesktopWindowModel.requestedPixels()
        let maxFPS = NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60
        let defaults = UserDefaults.standard
        let keepFront = defaults.bool(forKey: DefaultsKey.remoteDesktopWindowKeepFront)
        // 融合模式独立代理窗口走全局 HID 指针通道（`windowIndependentInput: false`），确保被控端 WindowServer 与
        // Electron/AppKit 真实更新系统光标形态（I-beam、手型、拖拽调整等）与悬停态，点击被遮挡窗口时由 pressGuard 自动提窗。
        let session = RemoteDesktopSession(
            client: proxy.client,
            maxWidth: reqSize.width,
            maxHeight: reqSize.height,
            pointScale: reqSize.scale,
            maxFrameRate: maxFPS,
            virtualDisplay: false,
            windowID: windowID,
            windowFit: nil,
            windowKeepFront: keepFront,
            windowIndependentInput: false,
            autoRestoreAudio: false,
            cursorImages: true
        )
        session.audioFollowsWindowApp = true
        session.onPopupOverlay = { [channel = proxy.channel] payload in
            channel.send(kind: .popupOverlay, windowID: windowID, payload: payload)
        }

        let binding = WindowBinding(
            windowID: windowID,
            session: session,
            initialTitle: titleHint,
            initialSize: initialSize,
            onBringBack: onBringBack
        )
        binding.isMinimizedRemotely = minimized
        proxy.windows[windowID] = binding
        if proxy.activeWindowID == nil { proxy.activeWindowID = windowID }
        windowIndex[WindowLookupKey(macID: proxy.key.macID, windowID: windowID)] = proxy.key

        // 立刻通知代理进程弹出带深色占位的独立 NSWindow，不等首帧或协商完成即可看到窗口。
        let openDTO = WindowProxyWire.WindowOpenDTO(
            windowTitle: titleHint,
            displayWidth: Double(initialSize.width),
            displayHeight: Double(initialSize.height),
            minimized: minimized,
            isRDMA: proxy.client.isRDMAActive,
            rdmaLinkGbps: proxy.client.rdmaLinkGbps,
            canControl: true,
            canToggleFullScreen: proxy.client.supportsDesktopWindowAction,
            activate: activate
        )
        if let openData = try? JSONEncoder().encode(openDTO) {
            proxy.send(kind: .openWindow, windowID: windowID, payload: openData)
        }

        // 绑定帧推送（按 windowID 多路复用）：收画面的表面直接交给代理显示，每帧只发 20 字节的编号。在途帧数按代理进程回的
        // `frameDone` 计，不按 socket 写完计：写完时代理可能还没接手那块表面，提前放开会被下一帧覆盖。
        let channel = proxy.channel
        let ledger = proxy.surfaceLedger
        let ciCtx = self.ciContext
        let windowClosed = binding.closedFlag
        let converter = binding.converter
        let flow = WindowProxyFrameFlow { flow, gen, image in
            guard channel.isOpen, !windowClosed.withLock({ $0 }) else { return flow.acknowledge(gen) }
            // 没发出去的帧（通道已关、写失败）不会有 `frameDone`，当场还掉名额。
            let releaseIfUnsent: @Sendable (Bool) -> Void = { ok in if !ok { flow.acknowledge(gen) } }
            if let surface = Self.displayableSurface(of: image) ?? converter.convert(image, context: ciCtx) {
                flow.hold(surface, for: gen)
                if ledger.share(surface) {
                    let hdr = WindowProxyWire.SurfaceFrameHeader(
                        surfaceID: IOSurfaceGetID(surface), width: UInt32(CVPixelBufferGetWidth(image)),
                        height: UInt32(CVPixelBufferGetHeight(image)), pixelFormat: IOSurfaceGetPixelFormat(surface), generation: gen
                    ).encode()
                    channel.send(kind: .frameSurface, windowID: windowID, payload: hdr, completion: releaseIfUnsent)
                    return
                }
            }
            // 最终兜底（极少走到）：紧凑 BGRA 像素推送。像素随帧拷进 socket，写完即可放行下一帧。
            if let bgraPayload = Self.encodeBGRAFallback(image: image, context: ciCtx) {
                channel.send(kind: .frameBGRA, windowID: windowID, payload: bgraPayload) { _ in flow.acknowledge(gen) }
            } else {
                flow.acknowledge(gen)
            }
        }
        proxy.frameFlows.withLock { $0[windowID] = flow }
        session.receiver.setHandlers(
            onImage: { image, _ in
                guard channel.isOpen, !windowClosed.withLock({ $0 }) else { return }
                flow.offer(image)
            },
            onCursor: { _ in }
        )

        session.onMenuRootUpdate = { [weak proxy] snap in
            guard let proxy, !proxy.closed else { return }
            let dto = WindowProxyWire.MenuSnapshotDTO(
                appName: snap.appName.isEmpty ? proxy.appName : snap.appName,
                path: nil,
                items: snap.items.map(Self.toDTO)
            )
            if let data = try? JSONEncoder().encode(dto) {
                proxy.send(kind: .menuSnapshot, windowID: 0, payload: data)
            }
        }

        session.onMenuSubmenuUpdate = { [weak proxy] path, items in
            guard let proxy, !proxy.closed else { return }
            let dto = WindowProxyWire.MenuSnapshotDTO(
                appName: proxy.appName,
                path: path,
                items: items.map(Self.toDTO)
            )
            if let data = try? JSONEncoder().encode(dto) {
                proxy.send(kind: .menuSnapshot, windowID: 0, payload: data)
            }
        }

        session.onCursorImageUpdate = { [weak proxy] cur in
            guard let proxy, !proxy.closed else { return }
            let dto = WindowProxyWire.Cursor(
                png: cur.png, width: cur.width, height: cur.height, hotX: cur.hotX, hotY: cur.hotY
            )
            if let data = try? JSONEncoder().encode(dto) {
                proxy.send(kind: .cursorImage, windowID: windowID, payload: data)
            }
        }

        session.onGeometryUpdate = { [weak proxy, weak binding] size, origin, fraction in
            guard let proxy, let binding, !proxy.closed, !binding.closed,
                  size.width > 0, size.height > 0 else { return }
            binding.lastSize = size
            let s = binding.session
            let dto = WindowProxyWire.Geometry(
                displayWidth: size.width,
                displayHeight: size.height,
                contentOriginX: origin.x,
                contentOriginY: origin.y,
                contentFractionW: fraction.width,
                contentFractionH: fraction.height,
                fullScreen: s.windowFillsScreen ? true : nil,
                buttons: s.windowButtons.isEmpty ? nil : s.windowButtons.flatMap { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] }
            )
            if let data = try? JSONEncoder().encode(dto) {
                proxy.send(kind: .geometry, windowID: windowID, payload: data)
            }
        }

        startWindowStateSync(for: binding, in: proxy)

        await session.start()
        guard !proxy.closed, !binding.closed else { return false }
        if session.state == .streaming {
            reconcileAppIdentityIfNeeded(for: proxy, info: session.info)
            syncSound(of: proxy)
            pushMetadata(for: binding, in: proxy)
            if minimized { binding.applyEffectivePause() }
            if proxy.activeWindowID == windowID {
                session.requestWindowMenu(path: nil)
                // 部分 Electron / 重型 App 刚建流时 AXMenuBar 尚未就绪，450 ms 后若仍未拿到菜单则自动补拉一次。
                Task { [weak proxy, weak binding] in
                    try? await Task.sleep(for: .milliseconds(450))
                    guard let proxy, let binding, !proxy.closed, !binding.closed,
                          binding.session.menuSnapshot == nil else { return }
                    binding.session.requestWindowMenu(path: nil)
                }
            }
            return true
        } else if session.state.isTerminal {
            removeWindow(windowID: windowID, from: proxy, notifyProxy: true)
            return false
        }
        return true
    }

    private func reconcileAppIdentityIfNeeded(for proxy: ActiveAppProxy, info: RemoteDesktopInfo?) {
        guard let info else { return }
        if let name = info.appName, !name.isEmpty { proxy.appName = name }
        if let pid = info.appPID, pid > 0 { proxy.remotePID = pid }
        if let bid = info.appBundleID, !bid.isEmpty { proxy.remoteBundleID = bid }
        if let icon = info.appIconPNG, !icon.isEmpty { proxy.appIconPNG = icon }

        let refinedAppKey = RemoteDesktopAppIdentity.canonicalKey(
            pid: proxy.remotePID, bundleID: proxy.remoteBundleID, appName: proxy.appName
        )
        let refinedKey = AppProxyKey(macID: proxy.key.macID, appKey: refinedAppKey)
        if refinedKey != proxy.key, proxies[refinedKey] == nil {
            proxies.removeValue(forKey: proxy.key)
            proxy.key = refinedKey
            proxies[refinedKey] = proxy
            for wid in proxy.windows.keys {
                windowIndex[WindowLookupKey(macID: refinedKey.macID, windowID: wid)] = refinedKey
            }
        }
    }

    private func startWindowStateSync(for binding: WindowBinding, in proxy: ActiveAppProxy) {
        let windowID = binding.windowID
        binding.observeTask = Task { [weak self, weak proxy, weak binding] in
            var lastMeta: WindowProxyWire.Metadata?
            var lastMenu: RemoteDesktopMenuSnapshot?
            var lastCursor: RemoteDesktopCursorImage?
            var lastGeom: WindowProxyWire.Geometry?

            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                guard let self, let proxy, let binding, !proxy.closed, !binding.closed else { return }
                let s = binding.session
                if s.state.isTerminal {
                    self.removeWindow(windowID: windowID, from: proxy, notifyProxy: true)
                    return
                }
                if let info = s.info {
                    self.reconcileAppIdentityIfNeeded(for: proxy, info: info)
                    let title = info.windowTitle ?? binding.lastTitle
                    binding.lastTitle = title
                    let meta = WindowProxyWire.Metadata(
                        appName: proxy.appName,
                        macName: proxy.mac.name,
                        windowTitle: title,
                        displayWidth: info.displayWidth,
                        displayHeight: info.displayHeight,
                        iconPNG: proxy.appIconPNG ?? info.appIconPNG,
                        isRDMA: s.isUsingRDMA,
                        rdmaLinkGbps: proxy.client.rdmaLinkGbps,
                        canControl: s.canControl,
                        canToggleFullScreen: s.supportsWindowAction,
                        soundOn: s.supportsAudio ? !Self.isMuted(proxy) : nil,
                        lock: self.refreshLock(of: binding, in: proxy)
                    )
                    if meta != lastMeta {
                        lastMeta = meta
                        if let data = try? JSONEncoder().encode(meta) {
                            proxy.send(kind: .metadata, windowID: windowID, payload: data)
                        }
                    }
                    let geomDTO = WindowProxyWire.Geometry(
                        displayWidth: info.displayWidth,
                        displayHeight: info.displayHeight,
                        contentOriginX: s.contentOrigin.x,
                        contentOriginY: s.contentOrigin.y,
                        contentFractionW: s.exactContentFraction.width,
                        contentFractionH: s.exactContentFraction.height,
                        fullScreen: s.windowFillsScreen ? true : nil,
                        buttons: s.windowButtons.isEmpty ? nil : s.windowButtons.flatMap { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] }
                    )
                    if geomDTO != lastGeom && geomDTO.displayWidth > 0 && geomDTO.displayHeight > 0 {
                        lastGeom = geomDTO
                        binding.lastSize = CGSize(width: geomDTO.displayWidth, height: geomDTO.displayHeight)
                        if let data = try? JSONEncoder().encode(geomDTO) {
                            proxy.send(kind: .geometry, windowID: windowID, payload: data)
                        }
                    }
                }
                if proxy.activeWindowID == windowID, let snap = s.menuSnapshot, snap != lastMenu {
                    lastMenu = snap
                    let dto = WindowProxyWire.MenuSnapshotDTO(
                        appName: snap.appName, path: snap.path, items: snap.items.map(Self.toDTO)
                    )
                    if let data = try? JSONEncoder().encode(dto) {
                        proxy.send(kind: .menuSnapshot, windowID: 0, payload: data)
                    }
                }
                if let cur = s.cursorImage, cur != lastCursor {
                    lastCursor = cur
                    let dto = WindowProxyWire.Cursor(
                        png: cur.png, width: cur.width, height: cur.height, hotX: cur.hotX, hotY: cur.hotY
                    )
                    if let data = try? JSONEncoder().encode(dto) {
                        proxy.send(kind: .cursorImage, windowID: windowID, payload: data)
                    }
                }
            }
        }
    }

    // MARK: - 锁屏

    /// 那台 Mac 锁着屏时窗口上显示什么。锁着时系统不让提窗，点击、按键全落在登录界面上，而窗口的画面照常在出——
    /// 不说出来就是「点了没反应」。
    nonisolated static func lockNotice(for prompt: RemoteDesktopLockPrompt, macName: String, unlocking: Bool,
                                       error: String?, hint: String? = nil) -> WindowProxyWire.LockNotice? {
        let title = String(localized: "\(macName) 已锁定")
        switch prompt {
        case .none:
            return nil
        case .caption(let text):
            return WindowProxyWire.LockNotice(title: title, message: text, form: nil)
        case .unlock:
            return WindowProxyWire.LockNotice(
                title: title,
                message: [error ?? String(localized: "输入那台 Mac 的登录密码。解锁后进入帘幕，密码不会保存。"), hint]
                    .compactMap(\.self).joined(separator: "\n"),
                form: .init(placeholder: String(localized: "登录密码"),
                            button: String(localized: "解锁", comment: "按钮：解锁那台 Mac")),
                working: unlocking)
        }
    }

    /// 远端出现系统验证框（`SecurityAgent` / `coreautha`）时独立窗口底部显示的验证条。
    /// 不压暗画面以便看清远端提示，同时带 `form` 接管键鼠焦点，让密码走 `answerAuthPrompt` 一并解封 SEP Keybag。
    nonisolated static func authNotice(for banner: RemoteDesktopAuthPromptBanner, working: Bool,
                                       error: String?) -> WindowProxyWire.LockNotice? {
        switch banner {
        case .none:
            return nil
        case .caption(let text):
            return WindowProxyWire.LockNotice(title: "", message: text, form: nil, dimsScreen: false)
        case .actionable(_, let title, let message):
            return WindowProxyWire.LockNotice(
                title: title,
                message: error ?? message,
                form: .init(
                    placeholder: String(localized: "登录密码"),
                    button: String(localized: "填入密码"),
                    cancelButton: String(localized: "取消请求")
                ),
                working: working,
                dimsScreen: false
            )
        }
    }

    /// 松开键照发（锁上那一刻按着的键要能松开）。
    /// 盖着解锁或验证入口时键鼠不发过去：不然打的字进了登录界面或未解封 Keybag 的 `coreautha` 密码框。
    nonisolated static func forwardsInput(lock: WindowProxyWire.LockNotice?) -> Bool { lock?.form == nil }

    private func refreshLock(of binding: WindowBinding, in proxy: ActiveAppProxy) -> WindowProxyWire.LockNotice? {
        let prompt = binding.session.lockPrompt(macName: proxy.mac.name)
        if prompt != .unlock { binding.unlockError = nil }
        if let lock = Self.lockNotice(for: prompt, macName: proxy.mac.name, unlocking: binding.unlocking, error: binding.unlockError,
                                      hint: binding.session.autoUnlockHint(macName: proxy.mac.name)) {
            binding.activeAuthPrompt = nil
            binding.authError = nil
            binding.lock = lock
            return lock
        }
        let banner = binding.session.authPromptBanner(macName: proxy.mac.name)
        if case .actionable(let authPrompt, _, _) = banner {
            if binding.activeAuthPrompt?.id != authPrompt.id {
                binding.authError = nil
            }
            binding.activeAuthPrompt = authPrompt
        } else {
            binding.activeAuthPrompt = nil
            binding.authError = nil
        }
        binding.lock = Self.authNotice(for: banner, working: binding.authWorking, error: binding.authError)
        return binding.lock
    }

    private func unlock(_ binding: WindowBinding, in proxy: ActiveAppProxy, password: String) {
        guard !binding.unlocking, !password.isEmpty else { return }
        binding.unlocking = true
        binding.unlockError = nil
        pushMetadata(for: binding, in: proxy)
        Task { [weak self, weak binding, weak proxy] in
            guard let binding else { return }
            let outcome = await binding.session.unlock(password: password)
            binding.unlocking = false
            binding.unlockError = outcome.failureMessage
            if let self, let proxy, !proxy.closed, !binding.closed { self.pushMetadata(for: binding, in: proxy) }
        }
    }

    private func answerAuthPrompt(_ binding: WindowBinding, in proxy: ActiveAppProxy,
                                  action: RemoteDesktopAuthPromptRequest.Action, password: String?) {
        guard !binding.authWorking, let prompt = binding.activeAuthPrompt else { return }
        if action == .fill, (password?.isEmpty ?? true) { return }
        binding.authWorking = true
        binding.authError = nil
        pushMetadata(for: binding, in: proxy)
        Task { [weak self, weak binding, weak proxy] in
            guard let binding else { return }
            let outcome = await binding.session.answerAuthPrompt(prompt, action: action, password: password)
            binding.authWorking = false
            binding.authError = outcome.failureMessage
            if let self, let proxy, !proxy.closed, !binding.closed { self.pushMetadata(for: binding, in: proxy) }
        }
    }

    // MARK: - 声音

    /// 一个 App 的声音只放一路：由它的一扇窗口带着，那扇关了换另一扇。默认开着，按 App 记住关没关。
    private func syncSound(of proxy: ActiveAppProxy) {
        let streaming = proxy.windows.values.filter { !$0.closed && $0.session.state == .streaming && $0.session.supportsAudio }
        let carrier = Self.isMuted(proxy) ? nil : streaming.first { $0.session.isAudioOn } ?? streaming.min { $0.windowID < $1.windowID }
        for binding in streaming where binding !== carrier && binding.session.isAudioOn { binding.session.setAudio(false) }
        if let carrier, !carrier.session.isAudioOn { carrier.session.setAudio(true) }
    }

    private static func soundKey(_ proxy: ActiveAppProxy) -> String { proxy.remoteBundleID ?? proxy.appName }

    private static func isMuted(_ proxy: ActiveAppProxy) -> Bool {
        (UserDefaults.standard.stringArray(forKey: DefaultsKey.remoteWindowMutedApps) ?? []).contains(soundKey(proxy))
    }

    private func toggleSound(of proxy: ActiveAppProxy) {
        var muted = Set(UserDefaults.standard.stringArray(forKey: DefaultsKey.remoteWindowMutedApps) ?? [])
        muted.formSymmetricDifference([Self.soundKey(proxy)])
        UserDefaults.standard.set(muted.sorted(), forKey: DefaultsKey.remoteWindowMutedApps)
        syncSound(of: proxy)
        for binding in proxy.windows.values { pushMetadata(for: binding, in: proxy) }
    }

    private func pushMetadata(for binding: WindowBinding, in proxy: ActiveAppProxy) {
        guard let info = binding.session.info else { return }
        let meta = WindowProxyWire.Metadata(
            appName: proxy.appName,
            macName: proxy.mac.name,
            windowTitle: info.windowTitle ?? binding.lastTitle,
            displayWidth: info.displayWidth,
            displayHeight: info.displayHeight,
            iconPNG: proxy.appIconPNG ?? info.appIconPNG,
            isRDMA: binding.session.isUsingRDMA,
            rdmaLinkGbps: proxy.client.rdmaLinkGbps,
            canControl: binding.session.canControl,
            canToggleFullScreen: binding.session.supportsWindowAction,
            soundOn: binding.session.supportsAudio ? !Self.isMuted(proxy) : nil,
            lock: refreshLock(of: binding, in: proxy)
        )
        if let data = try? JSONEncoder().encode(meta) {
            proxy.send(kind: .metadata, windowID: binding.windowID, payload: data)
        }
    }

    // MARK: - 融合模式窗口拓扑自动同步

    private func ensureTopologySubscription(macID: String, client: RemoteMacClient) {
        if topologyWatchedClients[macID] === client { return }
        topologyWatchedClients[macID] = client
        client.onWindowTopologyUpdate = { [weak self] update in
            self?.handleTopologyUpdate(macID: macID, update: update)
        }
        client.onLinkClosed = { [weak self] in
            self?.handleClientDisconnected(macID: macID)
        }
        client.setWindowTopologySubscribed(true)
    }

    private func releaseTopologySubscriptionIfUnused(macID: String) {
        let stillHasProxy = proxies.values.contains { $0.key.macID == macID && !$0.closed }
        guard !stillHasProxy, let client = topologyWatchedClients.removeValue(forKey: macID) else { return }
        client.setWindowTopologySubscribed(false)
        client.onWindowTopologyUpdate = nil
        client.onLinkClosed = nil
    }

    /// 处理被控端推送的窗口拓扑变更：自动回收已退出 App、同步窗口新建/关闭/最小化/标题与尺寸变化。
    func handleTopologyUpdate(macID: String, update: RemoteDesktopWindowTopologyUpdate) {
        let activeProxies = proxies.values.filter { $0.key.macID == macID && !$0.closed }
        guard !activeProxies.isEmpty else { return }

        // 1. 远端 App 已退出：立即关闭并回收对应代理进程
        let termPIDs = Set(update.terminatedPIDs ?? [])
        let termBundles = Set((update.terminatedBundleIDs ?? []).map { $0.lowercased() })
        if !termPIDs.isEmpty || !termBundles.isEmpty {
            for proxy in activeProxies where proxy.matchesTerminated(pids: termPIDs, bundleIDs: termBundles) {
                teardown(proxy)
            }
        }

        // 2. 逐个活跃 App 代理同步多窗拓扑
        let remainingProxies = proxies.values.filter { $0.key.macID == macID && !$0.closed }
        for proxy in remainingProxies {
            let matchingWindows = update.windows.filter { proxy.matches(window: $0) }
            let liveIDs = Set(matchingWindows.map(\.id))

            // 清理已从远端彻底消失的 userClosed 记录
            proxy.userClosedWindowIDs = proxy.userClosedWindowIDs.intersection(liveIDs)

            // 更新 App 图标（若首次从拓扑拿到高分图标）
            if proxy.appIconPNG == nil, let icon = update.icons?[proxy.appName], !icon.isEmpty {
                proxy.appIconPNG = icon
                if let firstBinding = proxy.windows.values.first {
                    pushMetadata(for: firstBinding, in: proxy)
                }
            }

            // 2a. 远端已关闭的窗口 -> 同步关闭对应代理窗
            for wid in Array(proxy.windows.keys) where !liveIDs.contains(wid) {
                removeWindow(windowID: wid, from: proxy, notifyProxy: true)
            }
            guard !proxy.closed else { continue }

            // 2b. 同步已有窗口的标题、尺寸、最小化态，并自动挂载该远端 App 新建出的窗口
            for win in matchingWindows {
                let isMin = win.minimized == true
                if let binding = proxy.windows[win.id] {
                    var stateDTO = WindowProxyWire.WindowStateDTO()
                    var changed = false
                    if !win.title.isEmpty && win.title != binding.lastTitle {
                        binding.lastTitle = win.title
                        stateDTO.title = win.title
                        changed = true
                    }
                    if abs(Double(binding.lastSize.width) - win.width) >= 2 ||
                       abs(Double(binding.lastSize.height) - win.height) >= 2 {
                        binding.lastSize = CGSize(width: win.width, height: win.height)
                        stateDTO.displayWidth = win.width
                        stateDTO.displayHeight = win.height
                        changed = true
                    }
                    if binding.isMinimizedRemotely != isMin {
                        binding.isMinimizedRemotely = isMin
                        binding.applyEffectivePause()
                        stateDTO.minimized = isMin
                        changed = true
                    }
                    if changed, let data = try? JSONEncoder().encode(stateDTO) {
                        proxy.send(kind: .windowState, windowID: win.id, payload: data)
                    }
                } else if !proxy.userClosedWindowIDs.contains(win.id) && !isMin {
                    // 同一远端 App 新建了窗口（例如用户在远端 App 内按 ⌘N）：自动在当前 App 代理进程内开新窗。
                    let isProxyFront = NSRunningApplication(processIdentifier: proxy.pid)?.isActive == true
                    Task { [weak self, weak proxy] in
                        guard let self, let proxy, !proxy.closed else { return }
                        _ = await self.addWindow(
                            to: proxy,
                            windowID: win.id,
                            titleHint: win.menuTitle,
                            initialSize: win.size,
                            minimized: false,
                            activate: isProxyFront,
                            onBringBack: proxy.defaultBringBack
                        )
                    }
                }
            }
        }
    }

    // MARK: - 代理进程回传事件路由

    private func startReadLoop(for proxy: ActiveAppProxy) {
        let frameFlows = proxy.frameFlows
        let surfaceLedger = proxy.surfaceLedger
        proxy.channel.startReading(onFrame: { [weak self, weak proxy] kind, windowID, payload in
            switch kind {
            case .frameDone:
                // 读线程上直接放行，不经主线程。
                if let gen = WindowProxyWire.decodeGeneration(payload) {
                    surfaceLedger.proxyShowedFrame()
                    frameFlows.withLock { $0[windowID] }?.acknowledge(gen)
                }
            case .surfaceMissing:
                if let gen = WindowProxyWire.decodeGeneration(payload) {
                    surfaceLedger.proxyMissedSurface()
                    frameFlows.withLock { $0[windowID] }?.resend(gen)
                }
            case .unlock:
                let password = String(decoding: payload, as: UTF8.self)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let proxy, !proxy.closed, let binding = proxy.windows[windowID] else { return }
                        if binding.session.lockPrompt(macName: proxy.mac.name) == .none, binding.activeAuthPrompt != nil {
                            self.answerAuthPrompt(binding, in: proxy, action: .fill, password: password)
                        } else {
                            self.unlock(binding, in: proxy, password: password)
                        }
                    }
                }
            case .cancelAuthPrompt:
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let proxy, !proxy.closed, let binding = proxy.windows[windowID] else { return }
                        self.answerAuthPrompt(binding, in: proxy, action: .cancel, password: nil)
                    }
                }
            case .toggleSound:
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let proxy, !proxy.closed else { return }
                        self.toggleSound(of: proxy)
                    }
                }
            case .toggleFullScreen:
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let session = proxy?.windows[windowID]?.session else { return }
                        session.toggleWindowFullScreen()
                    }
                }
            case .input:
                if let ev = try? JSONDecoder().decode(WindowProxyWire.InputEvent.self, from: payload) {
                    let mapped = Self.toDesktopInput(ev)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let binding = proxy?.windows[windowID], Self.forwardsInput(lock: binding.lock) || ev.isRelease else { return }
                            binding.session.send(mapped)
                        }
                    }
                }
            case .refit:
                if let geom = try? JSONDecoder().decode(WindowProxyWire.Geometry.self, from: payload) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let session = proxy?.windows[windowID]?.session else { return }
                            let isLive = geom.live == true
                            Task {
                                await session.refitWindow(
                                    to: CGSize(width: geom.displayWidth, height: geom.displayHeight),
                                    allowInitialFit: true,
                                    live: isLive
                                )
                            }
                        }
                    }
                }
            case .menuRequest:
                if let req = try? JSONDecoder().decode(WindowProxyWire.MenuRequestDTO.self, from: payload) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            let target = proxy?.windows[windowID] ?? proxy?.windows.values.first
                            target?.session.requestWindowMenu(path: req.path)
                        }
                    }
                }
            case .menuInvoke:
                if let inv = try? JSONDecoder().decode(WindowProxyWire.MenuInvokeDTO.self, from: payload) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            let target = proxy?.windows[windowID] ?? proxy?.windows.values.first
                            target?.session.invokeWindowMenu(path: inv.path, expectedTitle: inv.expectedTitle)
                        }
                    }
                }
            case .pasteTrigger:
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let session = proxy?.windows[windowID]?.session else { return }
                        Task {
                            if let content = try? await RemoteDesktopMacPasteSource.read() {
                                session.paste(content)
                            } else {
                                session.send(.key(code: 9, down: true, modifiers: .command))
                                session.send(.key(code: 9, down: false, modifiers: .command))
                            }
                        }
                    }
                }
            case .focusChanged:
                if let focus = try? JSONDecoder().decode(WindowProxyWire.FocusDTO.self, from: payload) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let proxy, !proxy.closed else { return }
                            if focus.isKey {
                                proxy.activeWindowID = windowID
                                if let binding = proxy.windows[windowID] {
                                    if let snap = binding.session.menuSnapshot {
                                        let dto = WindowProxyWire.MenuSnapshotDTO(
                                            appName: snap.appName.isEmpty ? proxy.appName : snap.appName,
                                            path: nil,
                                            items: snap.items.map(Self.toDTO)
                                        )
                                        if let data = try? JSONEncoder().encode(dto) {
                                            proxy.send(kind: .menuSnapshot, windowID: 0, payload: data)
                                        }
                                    }
                                    binding.session.requestWindowMenu(path: nil)
                                }
                            }
                        }
                    }
                }
            case .windowVisibility:
                if let vis = try? JSONDecoder().decode(WindowProxyWire.WindowVisibilityDTO.self, from: payload) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let binding = proxy?.windows[windowID], !binding.closed else { return }
                            binding.isHiddenLocally = !vis.visible
                            binding.applyEffectivePause()
                        }
                    }
                }
            case .bringBackToUTerm:
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let proxy, !proxy.closed else { return }
                        let macID = proxy.key.macID
                        let bringBack = proxy.windows[windowID]?.onBringBack ?? proxy.defaultBringBack
                        proxy.userClosedWindowIDs.insert(windowID)
                        self.removeWindow(windowID: windowID, from: proxy, notifyProxy: false)
                        bringBack(RemoteDesktopWindowID(macID: macID, windowID: windowID))
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
            case .windowClosed:
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let proxy, !proxy.closed else { return }
                        proxy.userClosedWindowIDs.insert(windowID)
                        self.removeWindow(windowID: windowID, from: proxy, notifyProxy: false)
                    }
                }
            default:
                break
            }
        }, onEnd: { [weak self, weak proxy] in
            // socketpair EOF（代理进程退出）-> 回收整个 App 代理记录与全部远端窗口流。
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let proxy else { return }
                    self.teardown(proxy)
                }
            }
        })
    }

    private func removeWindow(windowID: UInt32, from proxy: ActiveAppProxy, notifyProxy: Bool) {
        guard let binding = proxy.windows.removeValue(forKey: windowID), !binding.closed else { return }
        binding.closed = true
        binding.closedFlag.withLock { $0 = true }
        binding.observeTask?.cancel()
        binding.observeTask = nil
        binding.session.onMenuRootUpdate = nil
        binding.session.onMenuSubmenuUpdate = nil
        binding.session.receiver.setHandlers(onImage: nil, onCursor: nil)
        binding.session.stop()
        proxy.frameFlows.withLock { _ = $0.removeValue(forKey: windowID) }
        windowIndex.removeValue(forKey: WindowLookupKey(macID: proxy.key.macID, windowID: windowID))
        if proxy.activeWindowID == windowID {
            proxy.activeWindowID = proxy.windows.keys.first
        }
        if notifyProxy && !proxy.closed {
            proxy.send(kind: .closeWindow, windowID: windowID)
        }
        syncSound(of: proxy)
        if proxy.windows.isEmpty {
            teardown(proxy)
        }
    }

    /// 收掉一个代理进程：停掉它所有窗口的远端流、还掉连接计数，再关通道（代理进程读到 EOF 自己退出）。
    /// 字典里只摘掉它自己（同一个键已换成别的代理时不误摘）。
    private func teardown(_ proxy: ActiveAppProxy) {
        guard !proxy.closed else { return }
        proxy.closed = true
        if proxies[proxy.key] === proxy { proxies.removeValue(forKey: proxy.key) }
        let macID = proxy.key.macID
        for (wid, binding) in proxy.windows {
            binding.closed = true
            binding.closedFlag.withLock { $0 = true }
            binding.observeTask?.cancel()
            binding.observeTask = nil
            binding.session.onMenuRootUpdate = nil
            binding.session.onMenuSubmenuUpdate = nil
            binding.session.receiver.setHandlers(onImage: nil, onCursor: nil)
            binding.session.stop()
            if windowIndex[WindowLookupKey(macID: macID, windowID: wid)] == proxy.key {
                windowIndex.removeValue(forKey: WindowLookupKey(macID: macID, windowID: wid))
            }
        }
        proxy.windows.removeAll()
        proxy.frameFlows.withLock { $0.removeAll() }
        // 不再单独发 `.close`：关通道就是 EOF，代理进程对两者的处理相同；fd 由通道在读写都收尾后才关。
        proxy.channel.shutdown()
        proxy.directory.releaseClient(macID: macID)
        releaseTopologySubscriptionIfUnused(macID: macID)
    }

    // MARK: - 转换辅助

    private nonisolated static func toDTO(_ item: RemoteDesktopMenuItem) -> WindowProxyWire.MenuItemDTO {
        WindowProxyWire.MenuItemDTO(
            title: item.title,
            path: item.path,
            enabled: item.enabled,
            isSeparator: item.isSeparator,
            checked: item.checked,
            keyEquivalent: item.keyEquivalent,
            modifiers: item.modifiers,
            hasSubmenu: item.hasSubmenu,
            children: item.children?.map(toDTO)
        )
    }

    nonisolated static func toDesktopInput(_ event: WindowProxyWire.InputEvent) -> RemoteDesktopInput {
        switch event {
        case .move(let x, let y):
            return .move(x: x, y: y)
        case .button(let raw, let down, let clicks, let x, let y, let mods):
            let btn = RemoteMouseButton(rawValue: raw) ?? .left
            return .button(btn, down: down, clickCount: clicks, x: x, y: y,
                           modifiers: RemoteKeyModifiers(rawValue: UInt32(mods)))
        case .scroll(let dx, let dy, let precise, let phaseRaw, let momRaw, let timestampNanos):
            let phase: RemoteScrollPhase
            if momRaw == 1 { phase = .momentumBegan }
            else if momRaw == 2 { phase = .momentum }
            else if momRaw == 3 { phase = .momentumEnded }
            else if phaseRaw == 1 { phase = .began }
            else if phaseRaw == 2 { phase = .changed }
            else if phaseRaw == 3 { phase = .ended }
            else { phase = .none }
            return .scroll(dx: dx, dy: dy, phase: phase, precise: precise, timestampNanos: timestampNanos)
        case .key(let code, let down, let mods):
            return .key(code: code, down: down, modifiers: RemoteKeyModifiers(rawValue: UInt32(mods)))
        }
    }

    private nonisolated static func encodeBGRAFallback(image: CVPixelBuffer, context: CIContext) -> Data? {
        let width = CVPixelBufferGetWidth(image)
        let height = CVPixelBufferGetHeight(image)
        guard width > 0, height > 0 else { return nil }
        let bpr = ((width * 4) + 63) & ~63
        let byteCount = bpr * height
        var buf = Data(count: byteCount)
        let ci = CIImage(cvPixelBuffer: image)
        buf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            context.render(ci, toBitmap: base, rowBytes: bpr,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height),
                           format: .BGRA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
        }
        let hdr = WindowProxyWire.BGRAFrameHeader(width: UInt32(width), height: UInt32(height), bytesPerRow: UInt32(bpr))
        return buf.withUnsafeBytes { hdr.encode(pixels: $0) }
    }
}

/// 一个代理窗口的出帧流控：在途（发给代理进程、代理还没回 `frameDone`）最多 `maxInFlight` 帧。
/// 名额满了时只留最新的一帧，一有名额就补发：画面停下来之后不会再有「下一帧」，丢了它，窗口就一直停在滚动到一半的样子。
/// 代理卡住、退出或丢了回执时，在途记录超过 `ackTimeout` 自动作废，主程序不会永远等。
///
/// 在途的表面一直记着「在用」（`WindowProxySurfaceHold`），收画面的那头不会往上写；代理接手后由代理自己记着。
nonisolated final class WindowProxyFrameFlow: @unchecked Sendable {
    static let maxInFlight = 2
    static let ackTimeout: Duration = .milliseconds(250)

    private struct Pending {
        let image: CVPixelBuffer
        let sentAt: ContinuousClock.Instant
        var hold: WindowProxySurfaceHold?
    }

    private let lock = NSLock()
    /// 出帧都在这条串行队列上：收帧线程和读回执的线程都会触发。
    private let queue = DispatchQueue(label: "com.uozi.uTerm.window-proxy.frames", qos: .userInteractive)
    private let send: @Sendable (WindowProxyFrameFlow, UInt32, CVPixelBuffer) -> Void
    private var lastGeneration: UInt32 = 0
    private var pending: [UInt32: Pending] = [:]
    private var waiting: CVPixelBuffer?

    /// `send`：把这一帧发给代理。发不出去就当场 `acknowledge`。
    init(send: @escaping @Sendable (WindowProxyFrameFlow, UInt32, CVPixelBuffer) -> Void) {
        self.send = send
    }

    func offer(_ image: CVPixelBuffer) {
        lock.withLock {
            waiting = image
            sendWaitingLocked()
        }
    }

    private func sendWaitingLocked() {
        let now = ContinuousClock.now
        pending = pending.filter { now - $0.value.sentAt < Self.ackTimeout }
        guard let image = waiting, pending.count < Self.maxInFlight else { return }
        waiting = nil
        lastGeneration &+= 1
        if lastGeneration == 0 { lastGeneration = 1 }
        let generation = lastGeneration
        pending[generation] = Pending(image: image, sentAt: now)
        nonisolated(unsafe) let frame = image
        queue.async { [self] in send(self, generation, frame) }
    }

    /// 这帧画在哪块表面上：回执之前那块不能再写。
    func hold(_ surface: IOSurfaceRef, for generation: UInt32) {
        lock.withLock { pending[generation]?.hold = WindowProxySurfaceHold(surface) }
    }

    /// 代理回了 `frameDone`，或这帧根本没发出去。
    func acknowledge(_ generation: UInt32) {
        lock.withLock {
            pending[generation] = nil
            sendWaitingLocked()
        }
    }

    /// 代理没画成这一帧：没有更新的就再发一次它。
    func resend(_ generation: UInt32) {
        lock.withLock {
            let failed = pending.removeValue(forKey: generation)
            if waiting == nil { waiting = failed?.image }
            sendWaitingLocked()
        }
    }
}

/// 同一个键同时只跑一份异步工作；工作进行中再来的调用不另起，等同一个结果。
@MainActor
final class RemoteSingleFlight<Key: Hashable, Value: Sendable> {
    private var running: [Key: (token: UUID, task: Task<Value, Never>)] = [:]

    func run(_ key: Key, _ work: @escaping @MainActor () async -> Value) async -> Value {
        if let entry = running[key] { return await entry.task.value }
        let token = UUID()
        let task = Task { @MainActor in await work() }
        running[key] = (token, task)
        let value = await task.value
        if running[key]?.token == token { running[key] = nil }
        return value
    }
}
#endif

extension OpenWindowAction {
    /// 把那台 Mac 上的一个窗口打开成独立的一扇：优先走独立 Dock / ⌘Tab 代理壳，开不起来或关了这个偏好时用 uTerm 自己的窗口。
    ///
    /// - Parameter forcesDockApp: 用户指名要代理壳，不看偏好。
    @MainActor
    func openRemoteWindow(_ window: RemoteDesktopWindowSummary, macID: String, directory: RemoteMacDirectory?, forcesDockApp: Bool = false) {
        let prefersDockApp = UserDefaults.standard.object(forKey: DefaultsKey.remoteDesktopIndependentDockApp) as? Bool ?? true
        Task {
            if forcesDockApp || prefersDockApp, let directory,
               await RemoteWindowProxyHub.shared.openProxy(window, macID: macID, directory: directory, onBringBack: { self(value: $0) }) { return }
            self(value: RemoteDesktopWindowID(macID: macID, windowID: window.id))
        }
    }
}
