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

/// `RemoteWindowProxyHub` 的跨屏部分要外面给的东西。测试换成假的。
struct RemoteWindowProxyBridge {
    var store: @MainActor () -> RemoteScreenBridgeStore
    var screens: @MainActor () -> [RemoteScreenBounds]
    /// 真正动本机指针、注入键鼠的那一端。
    var server: @MainActor () -> RemoteHostServer?
    var spawnProxy: @MainActor (_ app: String, _ mac: String, _ icon: Data?) async throws -> (handle: FileHandle, pid: Int32)
    /// 拖着文件过来时在本机起拖放的面板。
    var makeDragStage: @MainActor () -> any RemoteBridgeDragStaging = { RemoteBridgeDragStage() }

    static let live = RemoteWindowProxyBridge(
        store: { .shared },
        screens: { RemoteScreenBridgeGeometry.physicalScreens() },
        server: { RemoteScreenBridgeCoordinator.shared.server },
        spawnProxy: { try await LocalShellService.shared.client.spawnWindowProxy(appName: $0, macName: $1, iconPNG: $2) })
}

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

    /// 一扇代理窗与跨屏借窗的关系。
    enum Loan {
        /// 用户自己打开的，或已经还回去了：接缝那头的事件都不碰它。
        case none
        /// 对端把窗口拖到接缝附近，先开着备用；对端撤回就收掉。
        case preheated
        /// 对端松手交过来了，它那头的窗口停在屏幕外：这扇不管怎么关，都要告诉对端放回去。
        case lent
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
        /// 经跨屏拖拽从对端借过来的窗口（启用进程级独立键鼠以免抢占源 Mac 光标 / Universal Control）。
        var isBridgedFromPeer = false
        var loan = Loan.none
        /// 预热/露头阶段收到 `.cancelOutbound` 后的延时回收任务（保留热窗与 RDMA 流 5 秒避免反复冷启闪烁）。
        var uncommittedCleanupTask: Task<Void, Never>?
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
            // 跨屏靠边预热期间窗口暂以 alpha=0 隐藏，或尚未拿到首帧前不能暂停拉流，否则会丢掉唯一一张静态首帧导致黑屏等待。
            let isWarmPreheating = loan == .preheated && uncommittedCleanupTask == nil
            let shouldPause = isMinimizedRemotely || (isHiddenLocally && !isWarmPreheating && !session.awaitingFirstFrame)
            session.setBackgrounded(shouldPause)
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
        /// 首次收到拓扑时该远端 App 已经在源 Mac 上开着但未被借过来的同族窗口：避免把源 Mac 的其它同 App 窗口一并劫持过来。
        var hasCapturedBaselineTopology = false
        var baselineUntrackedWindowIDs: Set<UInt32> = []
        /// 默认回调，用于拓扑自动创建新窗口时也能支持「回 uTerm」。
        let defaultBringBack: @MainActor (RemoteDesktopWindowID) -> Void
        var lastSentSeamConfig: WindowProxyWire.SeamConfigDTO?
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

    /// 跨屏拖拽预热 / 异步开窗期间的最新坐标缓存，避免 `.approach` 还在建流时丢失紧随其后的 `.peek`/`.handoffCommit`/`.cancelOutbound`。
    private final class PendingBridgeDrag {
        var phase: RemoteScreenBridgeDragEvent.Phase
        var globalCGFrame: CGRect
        var sequence: UInt64
        var cancelled = false

        init(phase: RemoteScreenBridgeDragEvent.Phase, globalCGFrame: CGRect, sequence: UInt64) {
            self.phase = phase
            self.globalCGFrame = globalCGFrame
            self.sequence = sequence
        }
    }
    private var pendingBridgeDrags: [WindowLookupKey: PendingBridgeDrag] = [:]

    /// 对端的键鼠正操作着本机，或正在问远控进程能不能接。
    private struct PointerDrive {
        let session: UInt32
        let macID: String
        let peerID: UUID
        let client: RemoteMacClient
        /// 逐事件的处理，跑在链路队列上。还在问的时候是 nil。
        var receiver: RemoteScreenBridgePointerReceiver?
        /// 左键按着、拖着那台 Mac 的文件过来的。
        var files: RemoteBridgeFileDrop?
        /// uTerm 这时多半不在前台，别让系统压低它的优先级。
        let activity = WorkActivity("uTerm 跨屏键鼠")
    }
    private var pointerDrive: PointerDrive?
    /// 本机的键鼠在那台 Mac 上拖着它的文件，推回本机来了。
    private var fileReturn: (session: UInt32, macID: String, client: RemoteMacClient, point: CGPoint, drop: RemoteBridgeFileDrop)?
    private var showsPeekPointer = false
    private var peekRoute: RemoteScreenBridgePeekRoute?
    private weak var peekClient: RemoteMacClient?
    private let bridge: RemoteWindowProxyBridge

    init(bridge: RemoteWindowProxyBridge = .live) { self.bridge = bridge }

    /// 若该远端窗口已托管在某个独立代理进程内，直接激活该窗口并返回 true。
    func focusIfOpen(macID: String, windowID: UInt32) -> Bool {
        guard let key = windowIndex[WindowLookupKey(macID: macID, windowID: windowID)],
              let proxy = proxies[key], !proxy.closed,
              proxy.windows[windowID] != nil else {
            return false
        }
        proxy.send(kind: .focusWindow, windowID: windowID)
        NSRunningApplication(processIdentifier: proxy.pid)?.activate(options: RemoteDesktopWindows.forceActivateOptions)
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
            spawned = try await bridge.spawnProxy(appName, mac.name, icon)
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

    nonisolated static func prefersIndependentInput(defaults: UserDefaults = RemoteLocalState.defaults) -> Bool {
        defaults.object(forKey: DefaultsKey.remoteDesktopWindowIndependentInput) as? Bool ?? true
    }

    /// 切换「独立键鼠」偏好时实时同步已打开的独立代理窗口。
    func applyIndependentInputPreference(_ independent: Bool) {
        let clearCursor = independent ? (try? JSONEncoder().encode(WindowProxyWire.Cursor(png: Data(), width: 0, height: 0, hotX: 0, hotY: 0))) : nil
        for proxy in proxies.values where !proxy.closed {
            for binding in proxy.windows.values where !binding.closed {
                let effectiveIndependent = binding.isBridgedFromPeer || independent
                if effectiveIndependent, let clearCursor {
                    proxy.send(kind: .cursorImage, windowID: binding.windowID, payload: clearCursor)
                }
                Task { [session = binding.session, windowID = binding.windowID] in
                    await session.switchWindow(to: windowID, fit: session.windowFit, independentInput: effectiveIndependent)
                }
            }
        }
    }

    func closeAll() {
        stopPointerDrive(tellsPeer: true)
        RemoteScreenBridgeCursorPanel.shared.hide()
        for proxy in Array(proxies.values) {
            teardown(proxy)
        }
    }

    /// 远端 Mac 断连时自动清理该 Mac 对应的全部代理进程，防止 Dock 残留假死/僵尸图标。
    func handleClientDisconnected(macID: String) {
        handleBridgeLinkClosed(macID: macID)
        for proxy in proxies.values where proxy.key.macID == macID {
            teardown(proxy)
        }
    }

    // MARK: - 跨屏拖拽窗口（接收对端拖入 & 回拖归还）

    /// 和这台 Mac 的连接此刻断开会打断人：它的键鼠正操作着本机，或者开着它的窗口。
    func usesLink(macID: String) -> Bool {
        pointerDrive?.macID == macID || fileReturn?.macID == macID || proxies.values.contains { $0.key.macID == macID && !$0.closed }
    }

    /// 与 `macID` 的桥接连接断了：对端的键鼠放开，还没落位的窗口不等了。
    func handleBridgeLinkClosed(macID: String) {
        dropPeekRoute(macID: macID)
        if pointerDrive?.macID == macID { stopPointerDrive(tellsPeer: false) }
        if fileReturn?.macID == macID { fileReturn?.drop.cancel() }
        RemoteScreenBridgeCursorPanel.shared.hide()
        abandonPendingDrags(of: macID)
    }

    /// 跨屏布局变更或屏幕热插拔时刷新指定 Mac 下所有已打开代理进程的接缝几何。
    func updateSeamConfig(for macID: String, peerID: UUID) {
        for proxy in proxies.values where proxy.key.macID == macID && !proxy.closed { syncSeamConfig(of: proxy) }
        if pointerDrive?.macID == macID { pointerDrive?.receiver?.updateScreens(bridge.screens().map(\.frame)) }
    }

    /// 只有装着借来的窗口的代理进程才需要接缝：普通代理窗拖过屏幕边上，对端的真窗口不该跟着动。
    private func syncSeamConfig(of proxy: ActiveAppProxy) {
        guard !proxy.closed else { return }
        let holdsLent = proxy.client.supportsScreenBridge && proxy.windows.values.contains { $0.loan == .lent }
        let dto = (holdsLent ? peerID(of: proxy).flatMap(seam(for:)) : nil).map { seam in
            WindowProxyWire.SeamConfigDTO(
                bridgedEdge: seam.config.peerEdge.rawValue, seamScreenCGFrame: seam.screen.frame,
                seamVisibleCGFrame: seam.screen.visibleFrame, peerScreenSize: seam.config.effectivePeerBounds.frame.size,
                alignmentOffset: seam.config.alignmentOffset)
        } ?? WindowProxyWire.SeamConfigDTO()
        // 代理进程一开始就没有接缝：没发过、也不用设的不发。
        guard (proxy.lastSentSeamConfig ?? WindowProxyWire.SeamConfigDTO()) != dto else { return }
        proxy.lastSentSeamConfig = dto
        if let data = try? JSONEncoder().encode(dto) { proxy.send(kind: .seamConfig, windowID: 0, payload: data) }
    }

    private func peerID(of proxy: ActiveAppProxy) -> UUID? { proxy.client.knownDeviceID ?? UUID(uuidString: proxy.key.macID) }

    /// 和这台 Mac 的接缝。跨屏关着（哪边关的都算）时是 nil。
    private func seam(for peerID: UUID) -> (config: RemoteScreenBridgeConfig, screen: RemoteScreenBounds)? {
        let config = bridge.store().config(for: peerID.uuidString)
        guard config.isActive, let screen = RemoteScreenBridgeGeometry.seamScreen(for: config.peerEdge, in: bridge.screens())
        else { return nil }
        return (config, screen)
    }

    private func hideAndScheduleWarmCleanup(windowID: UInt32, binding: WindowBinding, in proxy: ActiveAppProxy) {
        sendSeamPlacement(
            to: proxy,
            windowID: windowID,
            dto: .init(
                cgFrame: CGRect(x: -10_000, y: -10_000,
                                width: max(240, binding.lastSize.width),
                                height: max(180, binding.lastSize.height)),
                unconstrained: true, hidden: true, animateSettle: false
            )
        )
        binding.uncommittedCleanupTask?.cancel()
        binding.uncommittedCleanupTask = Task { [weak self, weak proxy, weak binding] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, let proxy, !proxy.closed,
                  let binding, !binding.closed, binding.loan == .preheated else { return }
            self.removeWindow(windowID: windowID, from: proxy, notifyProxy: true)
        }
        binding.applyEffectivePause()
    }

    /// 关闭并回收指定 Mac 借到本机的代理窗口（`windowID` 为 nil = 全部）。源 Mac 那头自己放回去，这里不回发归还消息。
    func recallLocalBridgedWindows(for macID: String, windowID: UInt32? = nil) {
        abandonPendingDrags(of: macID, windowID: windowID)
        for proxy in Array(proxies.values) where proxy.key.macID == macID && !proxy.closed {
            for binding in Array(proxy.windows.values) where binding.isBridgedFromPeer && (windowID == nil || binding.windowID == windowID) {
                binding.loan = .none
                removeWindow(windowID: binding.windowID, from: proxy, notifyProxy: true)
            }
        }
    }

    /// 正在开的窗口不要了：开好也收掉，源 Mac 不用等回话。
    private func abandonPendingDrags(of macID: String, windowID: UInt32? = nil) {
        for (key, pending) in pendingBridgeDrags where key.macID == macID && (windowID == nil || key.windowID == windowID) {
            pending.cancelled = true
            pendingBridgeDrags[key] = nil
        }
    }

    /// 请源 Mac 把借来的窗口放回原位。代理窗不管因为什么关掉（用户关的、流断了、代理进程没了）都经这里，只发一次。
    private func returnIfLent(_ binding: WindowBinding, in proxy: ActiveAppProxy) {
        guard binding.loan == .lent else { return }
        binding.loan = .none
        sendReturnHome(windowID: binding.windowID, to: proxy.client)
    }

    /// 矩形留空 = 放回拖出来之前的位置。
    private func sendReturnHome(windowID: UInt32, to client: RemoteMacClient) {
        client.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: windowID, phase: .returnCommit, projectedFrame: .zero, sequence: 0))
    }

    /// 接收源 Mac 发来的 95 号跨屏拖拽事件（已经过 `sanitized`）。
    func handleIncomingBridgeDrag(macID: String, peerID: UUID, client: RemoteMacClient, directory: RemoteMacDirectory,
                                  event: RemoteScreenBridgeDragEvent) {
        let lookupKey = WindowLookupKey(macID: macID, windowID: event.windowID)
        switch event.phase {
        case .recallAll:
            if event.windowID != 0 { return recallLocalBridgedWindows(for: macID, windowID: event.windowID) }
            if pointerDrive?.macID == macID { stopPointerDrive(tellsPeer: false) }
            RemoteScreenBridgeCursorPanel.shared.hide()
            recallLocalBridgedWindows(for: macID)

        case .pointerRelayStart:
            startPointerDrive(macID: macID, peerID: peerID, client: client, event: event)

        case .pointerRelayStop:
            if let pointerDrive, pointerDrive.macID == macID, event.relaySession == nil || event.relaySession == pointerDrive.session {
                stopPointerDrive(tellsPeer: false)
            }

        case .fileReturnStart:
            startFileReturn(macID: macID, peerID: peerID, client: client, event: event)

        case .fileReturnGo:
            if let fileReturn, fileReturn.macID == macID, fileReturn.session == event.relaySession { takeFilesBack(peerID: peerID) }

        case .fileReturnStop:
            if let fileReturn, fileReturn.macID == macID, fileReturn.session == event.relaySession { fileReturn.drop.cancel() }

        case .cancelOutbound:
            dropPeekRoute(macID: macID)
            showPeekPointer(nil, peerID: peerID)
            pendingBridgeDrags[lookupKey]?.cancelled = true
            if let (proxy, binding) = openWindow(lookupKey), binding.loan == .preheated {
                // 预热/露头阶段暂退回源屏时先 0.1 ms 隐藏并保活 5 秒，避免反复杀死/冷启代理进程造成 400 ms 卡顿与闪烁。
                hideAndScheduleWarmCleanup(windowID: event.windowID, binding: binding, in: proxy)
            }

        case .approach, .peek, .handoffCommit:
            handleInboundWindow(event, lookupKey: lookupKey, peerID: peerID, client: client, directory: directory)

        case .returnPeek, .returnCancel, .returnCommit, .pointerRelayAccept, .pointerRelayAlive, .fileReturnReady:
            // 目标端发给源端的，不经这条路。
            break
        }
    }

    private func openWindow(_ key: WindowLookupKey) -> (ActiveAppProxy, WindowBinding)? {
        guard let proxyKey = windowIndex[key], let proxy = proxies[proxyKey], !proxy.closed,
              let binding = proxy.windows[key.windowID] else { return nil }
        return (proxy, binding)
    }

    private func handleInboundWindow(_ event: RemoteScreenBridgeDragEvent, lookupKey: WindowLookupKey, peerID: UUID,
                                     client: RemoteMacClient, directory: RemoteMacDirectory) {
        guard let (config, screen) = seam(for: peerID) else {
            // 这边关着跨屏（或没有屏幕）还是交过来了：对端已经把窗口推到屏幕外，得让它放回去。
            if event.phase == .handoffCommit { sendReturnHome(windowID: event.windowID, to: client) }
            return
        }
        let origin = screen.frame.origin
        let projected = event.projectedFrame.offsetBy(dx: origin.x, dy: origin.y)
        let target = event.phase == .handoffCommit
            ? RemoteScreenBridgeGeometry.settledLandingFrame(
                projected: projected, enteringFrom: config.peerEdge, targetVisible: screen.visibleFrame)
            : projected
        let pointer = event.cursorOnPeer.map { CGPoint(x: origin.x + $0.x, y: origin.y + $0.y) }
        if event.phase == .approach || event.phase == .peek {
            preparePeekRoute(event, macID: lookupKey.macID, peerID: peerID, client: client, origin: origin)
        }
        if event.phase == .peek {
            if peekRoute?.covers(event.sequence, windowID: event.windowID) == true {
                // 已经在连接队列上挪过了。这里再挪一次就是把指针往回拽。
                showsPeekPointer = pointer != nil
                RemoteScreenBridgeCursorPanel.shared.hide()
            } else {
                showPeekPointer(pointer, peerID: peerID)
            }
        } else if event.phase == .handoffCommit {
            dropPeekRoute(macID: lookupKey.macID)
            RemoteScreenBridgeCursorPanel.shared.hide()
            // 键鼠随窗口落到本机：远控进程据此结束接管。
            if pointerDrive?.macID == lookupKey.macID { stopPointerDrive(tellsPeer: true) }
            bridge.server()?.updateScreenBridgeCursorState(RemoteScreenBridgeCursorStateUpdate(
                action: .localHandoffLanded, peerID: peerID, point: pointer.map {
                    RemoteScreenBridgeGeometry.clampedAwayFromSeamHotZone(
                        CGPoint(x: $0.x + target.minX - projected.minX, y: $0.y + target.minY - projected.minY),
                        in: screen.frame, seamEdge: config.peerEdge, minSeamInset: 4)
                }))
        }

        let pending = pendingBridgeDrags[lookupKey]
        if let pending, event.sequence >= pending.sequence || event.phase == .handoffCommit {
            pending.phase = event.phase
            pending.globalCGFrame = target
            pending.sequence = event.sequence
            pending.cancelled = false
        }
        // 若该窗口已经存在，直接零延迟发送 `.seamPlacement` 实现 120Hz 实时跨缝拼接。
        if let (proxy, binding) = openWindow(lookupKey) {
            switch event.phase {
            case .peek where binding.loan == .preheated:
                binding.uncommittedCleanupTask?.cancel()
                sendSeamPlacement(to: proxy, windowID: event.windowID,
                                  dto: .init(cgFrame: target, unconstrained: true, hidden: false, animateSettle: false))
            case .handoffCommit:
                pendingBridgeDrags[lookupKey] = nil
                landLentWindow(binding, in: proxy, at: target)
            default:
                binding.uncommittedCleanupTask?.cancel()
            }
            return
        }

        // 尚未打开代理窗口：记录最新相位并启动一次异步预热/开窗，期间到达的所有 `.peek`/`.handoffCommit` 自动合流。
        guard pending == nil else { return }
        guard let summary = event.windowSummary else {
            if event.phase == .handoffCommit { sendReturnHome(windowID: event.windowID, to: client) }
            return
        }
        let opening = PendingBridgeDrag(phase: event.phase, globalCGFrame: target, sequence: event.sequence)
        pendingBridgeDrags[lookupKey] = opening
        Task { [weak self] in
            guard let self else { return }
            await self.openBridgedWindow(summary: summary, directory: directory, lookupKey: lookupKey, pending: opening)
            guard self.pendingBridgeDrags[lookupKey] === opening else { return }
            self.pendingBridgeDrags[lookupKey] = nil
            // 交接过来了却没开成（代理进程起不来、流建不起来）：不说一声，窗口在两台 Mac 上都看不见。
            if opening.phase == .handoffCommit, !opening.cancelled, self.openWindow(lookupKey)?.1.loan != .lent {
                self.sendReturnHome(windowID: lookupKey.windowID, to: client)
            }
        }
    }

    private func openBridgedWindow(summary: RemoteDesktopWindowSummary, directory: RemoteMacDirectory,
                                   lookupKey: WindowLookupKey, pending: PendingBridgeDrag) async {
        let macID = lookupKey.macID
        guard let mac = directory.mac(id: macID) else { return }
        let displayAppName = summary.app.isEmpty ? "Remote App" : summary.app
        let appKey = RemoteDesktopAppIdentity.canonicalKey(pid: summary.pid, bundleID: summary.bundleID, appName: displayAppName)
        let targetKey = AppProxyKey(macID: macID, appKey: appKey)
        func existingProxy() -> ActiveAppProxy? {
            findExistingProxy(macID: macID, preferredKey: targetKey,
                              pid: summary.pid, bundleID: summary.bundleID, appName: displayAppName)
        }

        if existingProxy() == nil {
            let spawned = await spawnFlight.run(targetKey) { [weak self] in
                await self?.spawnProxy(key: targetKey, mac: mac, directory: directory, appName: displayAppName,
                                       remotePID: summary.pid, remoteBundleID: summary.bundleID,
                                       defaultBringBack: { _ in }) ?? false
            }
            guard spawned else { return }
        }
        guard let proxy = existingProxy() else { return }
        // 起代理进程的工夫里对端撤回了、断开了：空着的进程收掉。
        guard !pending.cancelled else {
            if proxy.windows.isEmpty { teardown(proxy) }
            return
        }
        proxy.userClosedWindowIDs.remove(summary.id)

        let opened = await addWindow(
            to: proxy,
            windowID: summary.id,
            titleHint: summary.menuTitle,
            initialSize: summary.size,
            minimized: false,
            activate: false,
            isBridgedFromPeer: true,
            loan: .preheated,
            initialCGFrame: pending.globalCGFrame,
            unconstrainedSeam: pending.phase != .handoffCommit,
            hiddenUntilPeek: pending.phase == .approach,
            onBringBack: proxy.defaultBringBack
        )
        guard opened, !proxy.closed, let binding = proxy.windows[summary.id] else {
            if proxy.windows.isEmpty { teardown(proxy) }
            return
        }
        // 建流期间就已经交接、落位了的不用再管。
        guard binding.loan == .preheated else { return }
        if pending.cancelled { return hideAndScheduleWarmCleanup(windowID: summary.id, binding: binding, in: proxy) }
        switch pending.phase {
        case .peek:
            sendSeamPlacement(to: proxy, windowID: summary.id,
                              dto: .init(cgFrame: pending.globalCGFrame, unconstrained: true, hidden: false, animateSettle: false))
        case .handoffCommit:
            landLentWindow(binding, in: proxy, at: pending.globalCGFrame)
        default:
            break
        }
    }

    /// 对端松手交过来了：落位、拿到焦点，从此由本机负责归还。
    private func landLentWindow(_ binding: WindowBinding, in proxy: ActiveAppProxy, at frame: CGRect) {
        binding.uncommittedCleanupTask?.cancel()
        binding.uncommittedCleanupTask = nil
        binding.isBridgedFromPeer = true
        binding.loan = .lent
        binding.isHiddenLocally = false
        binding.applyEffectivePause()
        syncSeamConfig(of: proxy)
        sendSeamPlacement(to: proxy, windowID: binding.windowID,
                          dto: .init(cgFrame: frame, unconstrained: false, hidden: false, animateSettle: true, borrowed: true))
        binding.session.setRemoteWindowFocused(true)
        proxy.activeWindowID = binding.windowID
        proxy.send(kind: .focusWindow, windowID: binding.windowID)
        NSRunningApplication(processIdentifier: proxy.pid)?.activate(options: RemoteDesktopWindows.forceActivateOptions)
    }

    /// 用户在本机把代理窗往接缝那边拖。
    private func handleSeamReturnDrag(_ drag: WindowProxyWire.SeamReturnDragDTO, windowID: UInt32, in proxy: ActiveAppProxy) {
        guard let binding = proxy.windows[windowID], let peerID = peerID(of: proxy) else { return }
        guard binding.loan == .lent, let (config, screen) = seam(for: peerID) else {
            // 和借来的窗口同在一个代理进程里的普通窗口：拖出去松手时代理进程已经把它藏起来等处理，放回本机屏幕上。
            if drag.phase == "commit" { placeBackLocally(drag, windowID: windowID, peerID: peerID, in: proxy) }
            return
        }
        switch drag.phase {
        case "peek":
            proxy.client.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
                windowID: windowID, phase: .returnPeek, projectedFrame: drag.projectedFrameOnHome, sequence: drag.sequence,
                cursorOnPeer: drag.cursorOnHome))
        case "cancel":
            proxy.client.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
                windowID: windowID, phase: .returnCancel, projectedFrame: .zero, sequence: drag.sequence))
        case "commit":
            let projected = drag.projectedFrameOnHome
            let pointer = drag.cursorOnHome
                ?? CGPoint(x: projected.midX, y: projected.minY + min(22, max(12, projected.height * 0.5)))
            proxy.client.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
                windowID: windowID, phase: .returnCommit, projectedFrame: projected, sequence: drag.sequence, cursorOnPeer: pointer))
            binding.loan = .none
            sendPointerHome(after: projected, pointer: pointer, config: config, screen: screen, peerID: peerID, macID: proxy.key.macID)
            proxy.userClosedWindowIDs.insert(windowID)
            removeWindow(windowID: windowID, from: proxy, notifyProxy: true)
        default:
            break
        }
    }

    /// 窗口拖回源 Mac 了，鼠标跟过去。
    private func sendPointerHome(after projected: CGRect, pointer: CGPoint, config: RemoteScreenBridgeConfig,
                                 screen: RemoteScreenBounds, peerID: UUID, macID: String) {
        let home = config.effectivePeerBounds
        let settled = RemoteScreenBridgeGeometry.settledLandingFrame(
            projected: projected, enteringFrom: config.peerEdge.opposite, targetVisible: home.visibleFrame)
        let landed = RemoteScreenBridgeGeometry.clampedAwayFromSeamHotZone(
            CGPoint(x: pointer.x + settled.minX - projected.minX, y: pointer.y + settled.minY - projected.minY),
            in: CGRect(origin: .zero, size: home.frame.size), seamEdge: config.peerEdge.opposite, minSeamInset: 4)
        if pointerDrive?.macID == macID {
            // 原本即由源 Mac 实体鼠标远程驱动：直接结束接收态并将指针归还源 Mac，绝不反向起中继。
            return stopPointerDrive(tellsPeer: true, reenterAt: landed)
        }
        let mouse = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        bridge.server()?.startScreenBridgeReturnRelay(RemoteScreenBridgeReturnRelayStart(
            peerID: peerID, edge: config.peerEdge, seamFrame: screen.frame,
            anchorNear: CGPoint(x: mouse.x, y: primaryHeight - mouse.y), initialCursorOnPeer: landed))
    }

    private func placeBackLocally(_ drag: WindowProxyWire.SeamReturnDragDTO, windowID: UInt32, peerID: UUID, in proxy: ActiveAppProxy) {
        let config = bridge.store().config(for: peerID.uuidString)
        let screens = bridge.screens()
        guard let screen = RemoteScreenBridgeGeometry.seamScreen(for: config.peerEdge, in: screens) else { return }
        let peer = RemoteScreenBridgeGeometry.peerVirtualRect(
            localScreen: screen.frame, peerSize: config.effectivePeerBounds.frame.size, edge: config.peerEdge,
            alignmentOffset: config.alignmentOffset)
        let frame = RemoteScreenBridgeGeometry.settledLandingFrame(
            projected: drag.projectedFrameOnHome.offsetBy(dx: peer.minX, dy: peer.minY), enteringFrom: config.peerEdge,
            targetVisible: screen.visibleFrame)
        sendSeamPlacement(to: proxy, windowID: windowID,
                          dto: .init(cgFrame: frame, unconstrained: false, hidden: false, animateSettle: true))
    }

    private func sendSeamPlacement(to proxy: ActiveAppProxy, windowID: UInt32, dto: WindowProxyWire.SeamPlacementDTO) {
        if let data = try? JSONEncoder().encode(dto) {
            proxy.send(kind: .seamPlacement, windowID: windowID, payload: data)
        }
    }

    // MARK: - 对端的键鼠操作本机（目标端）

    /// 对端想用它的键鼠操作本机：用户允许过它、远控进程也注入得进去才答应。
    private func startPointerDrive(macID: String, peerID: UUID, client: RemoteMacClient, event: RemoteScreenBridgeDragEvent) {
        guard let session = event.relaySession else { return }
        stopPointerDrive(tellsPeer: pointerDrive?.macID != macID)
        func refuse(_ reason: RemoteScreenBridgeRelayRefusal) {
            sendPointerStop(session: session, to: client, refusal: reason)
        }
        guard bridge.store().isPointerControlAllowed(peerID.uuidString) else { return refuse(.notAllowed) }
        guard let (config, screen) = seam(for: peerID), let server = bridge.server() else { return refuse(.unavailable) }
        let landing = RemoteScreenBridgeGeometry.clampedAwayFromSeamHotZone(
            event.cursorOnPeer.map { CGPoint(x: screen.frame.minX + $0.x, y: screen.frame.minY + $0.y) }
                ?? CGPoint(x: screen.frame.midX, y: screen.frame.midY),
            in: screen.frame, seamEdge: config.peerEdge, minSeamInset: 4)
        pointerDrive = PointerDrive(session: session, macID: macID, peerID: peerID, client: client)
        if event.carriesFiles == true, client.macFeatures.contains(RemoteFeature.screenBridgeFiles) {
            let files = makeFileDrop(session: session, client: client) {}
            pointerDrive?.files = files
            // 对端一接管就会按下左键，面板要先在那儿。
            files.present(at: landing)
        }
        Task { [weak self] in
            // 问之前就停了的不再问：停的那声已经发给远控进程，再问就反过来把它打开了。
            guard let self, self.pointerDrive?.session == session else { return }
            let refusal = await server.beginScreenBridgeRemoteDrive(.init(peerID: peerID, point: landing))
            guard self.pointerDrive?.session == session else { return }
            guard refusal == nil, let sink = server.screenBridgeRelaySink(), let link = client.link else {
                self.stopPointerDrive(tellsPeer: false)
                return refuse(refusal ?? .unavailable)
            }
            let receiver = self.makePointerReceiver(
                session: session, sink: sink, link: link, landing: landing, carriesFiles: self.pointerDrive?.files != nil,
                geometry: .init(seamEdge: config.peerEdge, seamFrame: screen.frame, peerSize: config.effectivePeerBounds.frame.size,
                                alignmentOffset: config.alignmentOffset, screens: self.bridge.screens().map(\.frame)))
            self.pointerDrive?.receiver = receiver
            client.screenBridgeRelay.withLock { $0 = .init(receive: { receiver.receive($0) }) }
            client.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
                windowID: 0, phase: .pointerRelayAccept, projectedFrame: .zero, sequence: 0, relaySession: session))
        }
    }

    /// 逐事件的那条路：链路队列 → 这里 → 远控进程，不经主线程。
    private func makePointerReceiver(session: UInt32, sink: any RemoteScreenBridgeRelaySink, link: RemoteLink, landing: CGPoint,
                                     carriesFiles: Bool, geometry: RemoteScreenBridgePointerReceiver.Geometry) -> RemoteScreenBridgePointerReceiver {
        let stop: @Sendable (CGPoint?, RemoteScreenBridgeRelayRefusal?) -> Void = { [weak self] reenterAt, refusal in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.pointerDrive?.session == session else { return }
                    self.stopPointerDrive(tellsPeer: true, reenterAt: reenterAt, refusal: refusal)
                }
            }
        }
        let overlay = RemoteScreenBridgePointerOverlay()
        return RemoteScreenBridgePointerReceiver(session: session, geometry: geometry, cursor: landing, carriesFiles: carriesFiles, inject: { injection, ack in
            guard let ack else { return sink.deliver(injection) }
            sink.deliver(injection) { injected in
                // 注入不进去（授权被关掉、远控进程那头已经不认这次接管）：明说，对端才知道该放开键鼠。
                guard injected else { return stop(nil, .noAccessibility) }
                link.send(RemoteMessage(.screenBridgeDrag, payload: RemoteJSON.encode(RemoteScreenBridgeDragEvent(
                    windowID: 0, phase: .pointerRelayAlive, projectedFrame: .zero, sequence: UInt64(ack), relaySession: session))))
            }
        }, onExit: { stop($0, nil) }, onMove: { overlay.pointerMoved(to: $0) })
    }

    /// 坐在本机前的人动了键鼠，或者用户收回了授权、关掉了远程桌面。
    func endPointerDrive() { stopPointerDrive(tellsPeer: true) }

    /// `reenterAt`：指针推回了源端，从它那块屏的哪里进去。
    private func stopPointerDrive(tellsPeer: Bool, reenterAt: CGPoint? = nil, refusal: RemoteScreenBridgeRelayRefusal? = nil) {
        guard let drive = pointerDrive else { return }
        pointerDrive = nil
        drive.files?.cancel()
        drive.client.screenBridgeRelay.withLock { $0 = nil }
        drive.receiver?.stop()
        RemoteScreenBridgeCursorPanel.shared.hide()
        bridge.server()?.updateScreenBridgeCursorState(RemoteScreenBridgeCursorStateUpdate(action: .endRemoteDriven, peerID: drive.peerID))
        if tellsPeer { sendPointerStop(session: drive.session, to: drive.client, reenterAt: reenterAt, refusal: refusal) }
    }

    private func sendPointerStop(session: UInt32, to client: RemoteMacClient, reenterAt: CGPoint? = nil,
                                 refusal: RemoteScreenBridgeRelayRefusal? = nil) {
        client.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: 0, phase: .pointerRelayStop, projectedFrame: .zero, sequence: 0, cursorOnPeer: reenterAt,
            relaySession: session, relayRefusal: refusal?.rawValue))
    }

    private func makeFileDrop(session: UInt32, client: RemoteMacClient, onOver: @escaping @MainActor () -> Void) -> RemoteBridgeFileDrop {
        RemoteBridgeFileDrop(session: session, share: RemoteShareController.attached(to: client), stage: bridge.makeDragStage(), onOver: onOver)
    }

    /// 本机的键鼠在那台 Mac 上拖着文件推回来：先问远控进程键鼠是不是真借在它那儿，再在落点放好面板。
    private func startFileReturn(macID: String, peerID: UUID, client: RemoteMacClient, event: RemoteScreenBridgeDragEvent) {
        guard let session = event.relaySession, let landing = event.cursorOnPeer, let (_, screen) = seam(for: peerID),
              let server = bridge.server() else { return }
        fileReturn?.drop.cancel()
        let inner = screen.frame.insetBy(dx: 3, dy: 3)
        let point = CGPoint(x: min(max(screen.frame.minX + landing.x, inner.minX), inner.maxX),
                            y: min(max(screen.frame.minY + landing.y, inner.minY), inner.maxY))
        Task { [weak self] in
            guard await server.takeBackWithFiles(.init(peerID: peerID, point: point, takesBack: false)), let self else {
                return Self.sendFileReturn(.fileReturnStop, session, to: client)
            }
            let drop = self.makeFileDrop(session: session, client: client) { [weak self] in
                if self?.fileReturn?.session == session { self?.fileReturn = nil }
            }
            self.fileReturn = (session, macID, client, point, drop)
            drop.present(at: point)
            Self.sendFileReturn(.fileReturnReady, session, to: client)
            // 那边没下文：面板不能一直挡在那儿。
            try? await Task.sleep(for: .seconds(3))
            if let held = self.fileReturn, held.session == session, !held.drop.isUnderway { held.drop.cancel() }
        }
    }

    private func takeFilesBack(peerID: UUID) {
        guard let held = fileReturn, let server = bridge.server() else { return }
        Task {
            if await server.takeBackWithFiles(.init(peerID: peerID, point: held.point, takesBack: true)) { return }
            // 手已经松开了：没有放下，东西还在那台 Mac 上。
            held.drop.cancel()
        }
    }

    private static func sendFileReturn(_ phase: RemoteScreenBridgeDragEvent.Phase, _ session: UInt32, to client: RemoteMacClient) {
        client.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: 0, phase: phase, projectedFrame: .zero, sequence: 0, relaySession: session))
    }

    /// 一次拖动开始时把逐帧指针接到连接队列上：窗口快进来时主线程正忙着起代理进程、建流，指针经它走会一顿一顿。
    private func preparePeekRoute(_ event: RemoteScreenBridgeDragEvent, macID: String, peerID: UUID, client: RemoteMacClient, origin: CGPoint) {
        guard peekRoute?.windowID != event.windowID || peekRoute?.macID != macID,
              bridge.store().isPointerControlAllowed(peerID.uuidString),
              let sink = bridge.server()?.screenBridgeCursorSink() else { return }
        if let peekRoute { dropPeekRoute(macID: peekRoute.macID) }
        let route = RemoteScreenBridgePeekRoute(macID: macID, windowID: event.windowID, peerID: peerID, origin: origin, sink: sink)
        peekRoute = route
        peekClient = client
        client.screenBridgePeek.withLock { $0 = .init(receive: { route.receive($0) }) }
    }

    private func dropPeekRoute(macID: String) {
        guard peekRoute?.macID == macID else { return }
        peekClient?.screenBridgePeek.withLock { $0 = nil }
        peekRoute = nil
        peekClient = nil
    }

    /// 对端正把窗口拖进本机屏幕，`point` 是它的指针落在本机哪里。允许它动指针时挪真的，否则画一个。
    private func showPeekPointer(_ point: CGPoint?, peerID: UUID) {
        if point == nil, !showsPeekPointer { return }
        showsPeekPointer = point != nil
        if let point, !bridge.store().isPointerControlAllowed(peerID.uuidString) {
            RemoteScreenBridgeCursorPanel.shared.show(atGlobalCGPoint: point)
        } else {
            RemoteScreenBridgeCursorPanel.shared.hide()
        }
        bridge.server()?.updateScreenBridgeCursorState(
            RemoteScreenBridgeCursorStateUpdate(action: .inboundPeekCursor, peerID: peerID, point: point))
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
                           isBridgedFromPeer: Bool = false,
                           loan: Loan = .none,
                           initialCGFrame: CGRect? = nil,
                           unconstrainedSeam: Bool = false,
                           hiddenUntilPeek: Bool = false,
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
        // 所有独立代理窗口默认走进程级独立键鼠（`windowIndependentInput: true`），
        // 点击/输入不动源 Mac 物理指针，与源 Mac 键鼠及通用控制（Universal Control）互不干扰；
        // 被控端在独立键鼠生效时自动抑制物理光标推送，关闭独立键鼠或回退全局通道时自动同步光标形状。
        let independentInput = isBridgedFromPeer || Self.prefersIndependentInput(defaults: defaults)
        let session = RemoteDesktopSession(
            client: proxy.client,
            maxWidth: reqSize.width,
            maxHeight: reqSize.height,
            pointScale: reqSize.scale,
            maxFrameRate: maxFPS,
            virtualDisplay: false,
            windowID: windowID,
            windowFit: nil,
            windowIndependentInput: independentInput,
            autoRestoreAudio: false,
            cursorImages: true
        )
        session.audioFollowsWindowApp = true
        session.preferFollowWindowCapture = isBridgedFromPeer
        session.onClipboard = { RemoteDesktopMacPasteSource.receive($0) }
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
        binding.isBridgedFromPeer = isBridgedFromPeer
        binding.loan = loan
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
            activate: activate,
            initialCGFrame: initialCGFrame,
            unconstrainedSeam: unconstrainedSeam ? true : nil,
            hiddenUntilPeek: hiddenUntilPeek ? true : nil,
            borrowed: loan == .none ? nil : true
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
            let dto = RemoteDesktopMenuSnapshot(
                appName: snap.appName.isEmpty ? proxy.appName : snap.appName,
                path: nil,
                items: snap.items
            )
            if let data = try? JSONEncoder().encode(dto) {
                proxy.send(kind: .menuSnapshot, windowID: 0, payload: data)
            }
        }

        session.onMenuSubmenuUpdate = { [weak proxy] path, items in
            guard let proxy, !proxy.closed else { return }
            let dto = RemoteDesktopMenuSnapshot(appName: proxy.appName, path: path, items: items)
            if let data = try? JSONEncoder().encode(dto) {
                proxy.send(kind: .menuSnapshot, windowID: 0, payload: data)
            }
        }

        session.onCursorImageUpdate = { [weak self, weak proxy] cur in
            guard let proxy, !proxy.closed else { return }
            if let data = try? JSONEncoder().encode(cur) {
                proxy.send(kind: .cursorImage, windowID: windowID, payload: data)
            }
            if let self, self.pointerDrive?.macID == proxy.key.macID {
                let cursor: NSCursor?
                if cur.png.isEmpty {
                    cursor = nil
                } else if let img = NSImage(data: cur.png) {
                    img.size = NSSize(width: cur.width, height: cur.height)
                    cursor = NSCursor(image: img, hotSpot: NSPoint(x: cur.hotX, y: cur.hotY))
                } else {
                    cursor = nil
                }
                RemoteScreenBridgeCursorPanel.shared.setCursor(cursor)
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
            if activate && !hiddenUntilPeek {
                session.setRemoteWindowFocused(true)
            }
            if minimized || binding.isHiddenLocally { binding.applyEffectivePause() }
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
            var wasAwaitingFirstFrame = binding?.session.awaitingFirstFrame ?? true

            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                guard let self, let proxy, let binding, !proxy.closed, !binding.closed else { return }
                let s = binding.session
                if wasAwaitingFirstFrame, !s.awaitingFirstFrame {
                    wasAwaitingFirstFrame = false
                    if binding.isHiddenLocally { binding.applyEffectivePause() }
                }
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
                        if s.canControl { _ = RemoteShareController.attached(to: s) }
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
                    if let data = try? JSONEncoder().encode(snap) {
                        proxy.send(kind: .menuSnapshot, windowID: 0, payload: data)
                    }
                }
                if let cur = s.cursorImage, cur != lastCursor {
                    lastCursor = cur
                    if let data = try? JSONEncoder().encode(cur) {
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

            // 清理已从远端彻底消失的 userClosed 与基线未跟踪窗口记录
            proxy.userClosedWindowIDs = proxy.userClosedWindowIDs.intersection(liveIDs)
            if !proxy.hasCapturedBaselineTopology {
                proxy.hasCapturedBaselineTopology = true
                proxy.baselineUntrackedWindowIDs = Set(matchingWindows.map(\.id)).subtracting(proxy.windows.keys)
            } else {
                proxy.baselineUntrackedWindowIDs = proxy.baselineUntrackedWindowIDs.intersection(liveIDs)
            }

            // 更新 App 图标（若首次从拓扑拿到高分图标）
            if proxy.appIconPNG == nil, let icon = update.icons?[proxy.appName], !icon.isEmpty {
                proxy.appIconPNG = icon
                if let firstBinding = proxy.windows.values.first {
                    pushMetadata(for: firstBinding, in: proxy)
                }
            }

            // 2a. 远端已关闭的窗口 -> 同步关闭对应代理窗（跨屏借出的停泊窗生命周期由独立 SCStream 与进程退出事件管理，不受瞬时 onScreen 拓扑缺口误杀）
            for wid in Array(proxy.windows.keys) where !liveIDs.contains(wid) {
                if proxy.windows[wid]?.isBridgedFromPeer == true { continue }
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
                } else if !proxy.userClosedWindowIDs.contains(win.id)
                            && !proxy.baselineUntrackedWindowIDs.contains(win.id)
                            && !isMin {
                    // 同一远端 App 在本机代理处于前台时新建了窗口（例如用户在借来的窗口内按 ⌘N）：自动在当前代理进程内开新窗；
                    // 源 Mac 原本就开着的同族窗口已记入 `baselineUntrackedWindowIDs`，不会被一并劫持过来。
                    let isProxyFront = NSRunningApplication(processIdentifier: proxy.pid)?.isActive == true
                    guard isProxyFront else { continue }
                    let inheritBridged = proxy.windows.values.contains(where: \.isBridgedFromPeer)
                    Task { [weak self, weak proxy] in
                        guard let self, let proxy, !proxy.closed else { return }
                        _ = await self.addWindow(
                            to: proxy,
                            windowID: win.id,
                            titleHint: win.menuTitle,
                            initialSize: win.size,
                            minimized: false,
                            activate: true,
                            isBridgedFromPeer: inheritBridged,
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
                        RemoteWindowProxyShare.paste(into: session)
                    }
                }
            case .shareFromProxy:
                if let message = try? JSONDecoder().decode(WindowProxyWire.ShareFromProxy.self, from: payload) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let proxy, let session = proxy.windows[windowID]?.session else { return }
                            RemoteWindowProxyShare.handle(message, session: session, windowID: windowID, channel: proxy.channel)
                        }
                    }
                }
            case .focusChanged:
                if let focus = try? JSONDecoder().decode(WindowProxyWire.FocusDTO.self, from: payload) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let proxy, !proxy.closed else { return }
                            if let binding = proxy.windows[windowID] {
                                binding.session.setRemoteWindowFocused(focus.isKey)
                                if focus.isKey {
                                    RemoteWindowProxyShare.focused(binding.session, windowID: windowID, channel: proxy.channel)
                                }
                            }
                            if focus.isKey {
                                proxy.activeWindowID = windowID
                                for other in proxy.windows.values where other.windowID != windowID {
                                    other.session.setRemoteWindowFocused(false)
                                }
                                if let binding = proxy.windows[windowID] {
                                    if let snap = binding.session.menuSnapshot {
                                        let dto = RemoteDesktopMenuSnapshot(
                                            appName: snap.appName.isEmpty ? proxy.appName : snap.appName,
                                            path: nil,
                                            items: snap.items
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
                        let binding = proxy.windows[windowID]
                        if binding?.isBridgedFromPeer == true {
                            // 跨屏借来的窗口点击「回到」：关掉本机代理窗，`removeWindow` 会请源 Mac 把原窗放回原位。
                            proxy.userClosedWindowIDs.insert(windowID)
                            self.removeWindow(windowID: windowID, from: proxy, notifyProxy: true)
                            return
                        }
                        let bringBack = binding?.onBringBack ?? proxy.defaultBringBack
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
            case .seamReturnDrag:
                if let dto = try? JSONDecoder().decode(WindowProxyWire.SeamReturnDragDTO.self, from: payload) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, let proxy, !proxy.closed else { return }
                            self.handleSeamReturnDrag(dto, windowID: windowID, in: proxy)
                        }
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
        returnIfLent(binding, in: proxy)
        binding.closedFlag.withLock { $0 = true }
        binding.uncommittedCleanupTask?.cancel()
        binding.uncommittedCleanupTask = nil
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
        syncSeamConfig(of: proxy)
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
            returnIfLent(binding, in: proxy)
            binding.closedFlag.withLock { $0 = true }
            binding.uncommittedCleanupTask?.cancel()
            binding.uncommittedCleanupTask = nil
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
        case .text(let text):
            return .text(text)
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

/// 系统指针此刻不可见（通用控制切走了）时，在屏幕上画一个。看不看得见要问系统，隔一会儿问一次。
nonisolated final class RemoteScreenBridgePointerOverlay: @unchecked Sendable {
    private static let checkInterval: Duration = .milliseconds(100)
    private let lock = NSLock()
    private var isNeeded = false
    private var checkedAt: ContinuousClock.Instant?

    func pointerMoved(to point: CGPoint) {
        let (needed, changed) = lock.withLock { () -> (Bool, Bool) in
            let now = ContinuousClock.now
            if let checkedAt, now - checkedAt < Self.checkInterval { return (isNeeded, false) }
            checkedAt = now
            let previous = isNeeded
            isNeeded = !RemoteScreenBridgeCursor.isSystemCursorVisible()
            return (isNeeded, isNeeded != previous)
        }
        guard needed || changed else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if needed {
                    // 不再动了就收起：停下接管时到得晚的这一次不会把它留在屏幕上。
                    RemoteScreenBridgeCursorPanel.shared.show(atGlobalCGPoint: point, autoHideAfter: 2)
                } else {
                    RemoteScreenBridgeCursorPanel.shared.hide()
                }
            }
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
