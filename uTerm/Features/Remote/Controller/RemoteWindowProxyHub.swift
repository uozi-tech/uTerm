#if os(macOS)
import AppKit
import CoreImage
import CoreVideo
import Foundation
import IOSurface
import Observation
import os

/// 阶段 3 主进程侧「独立 Dock / ⌘Tab 窗口代理」总控中心：
/// - 复用 uTerm 主进程已建立的 `RemoteMacClient` 与 40 Gbps 雷电 RDMA 会话（零额外硬件 QP）；
/// - 经 `uTermShellAgent.spawnWindowProxy` 拉起签名内置的 `uTermWindowProxy.app` 实例，拿到直连匿名 `socketpair`；
/// - 将 RDMA 零拷贝 `IOSurfaceID`（20 字节定长头）直接推给代理进程渲染，并桥接键鼠、剪贴板、菜单栏与实时 Resize。
@MainActor
final class RemoteWindowProxyHub {
    static let shared = RemoteWindowProxyHub()

    struct ProxyKey: Hashable, Sendable {
        let macID: String
        let windowID: UInt32
    }

    private final class ActiveProxy {
        let key: ProxyKey
        let mac: RemoteMacDirectory.Mac
        let directory: RemoteMacDirectory
        let client: RemoteMacClient
        let session: RemoteDesktopSession
        let handle: FileHandle
        let pid: Int32
        let sendQueue = DispatchQueue(label: "com.uozi.uTerm.WindowProxyHub.tx", qos: .userInteractive)
        let onBringBack: @MainActor (RemoteDesktopWindowID) -> Void
        var observeTask: Task<Void, Never>?
        var closed = false

        init(key: ProxyKey, mac: RemoteMacDirectory.Mac, directory: RemoteMacDirectory,
             client: RemoteMacClient, session: RemoteDesktopSession,
             handle: FileHandle, pid: Int32,
             onBringBack: @escaping @MainActor (RemoteDesktopWindowID) -> Void) {
            self.key = key
            self.mac = mac
            self.directory = directory
            self.client = client
            self.session = session
            self.handle = handle
            self.pid = pid
            self.onBringBack = onBringBack
        }

        func send(kind: WindowProxyWire.Kind, payload: Data = Data()) {
            let fd = handle.fileDescriptor
            guard fd >= 0 else { return }
            sendQueue.async {
                _ = WindowProxyWire.writeFrame(fd: fd, kind: kind, payload: payload)
            }
        }
    }

    private var proxies: [ProxyKey: ActiveProxy] = [:]
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private init() {}

    /// 若该远端窗口已存在独立代理进程，尝试激活它并返回 true。
    func focusIfOpen(macID: String, windowID: UInt32) -> Bool {
        guard let existing = proxies[ProxyKey(macID: macID, windowID: windowID)], !existing.closed else {
            return false
        }
        NSRunningApplication(processIdentifier: existing.pid)?.activate(options: [.activateAllWindows])
        return true
    }

    /// 以独立 Dock & ⌘Tab 代理 App 打开远端指定窗口。成功返回 true；拉起失败时返回 false，调用方可无缝回退到内嵌原生窗。
    @discardableResult
    func openProxy(macID: String,
                   windowID: UInt32,
                   appNameHint: String,
                   directory: RemoteMacDirectory,
                   onBringBack: @escaping @MainActor (RemoteDesktopWindowID) -> Void) async -> Bool {
        let key = ProxyKey(macID: macID, windowID: windowID)
        if focusIfOpen(macID: macID, windowID: windowID) { return true }
        guard let mac = directory.mac(id: macID) else { return false }

        let spawned: (handle: FileHandle, pid: Int32)
        do {
            spawned = try await LocalShellService.shared.client.spawnWindowProxy(
                appName: appNameHint.isEmpty ? "Remote App" : appNameHint,
                macName: mac.name
            )
        } catch {
            AppLogger.info("独立 Dock 代理启动失败，回退内嵌原生窗口：\(error.localizedDescription)", category: RemoteLog.category)
            return false
        }

        let client = directory.acquireClient(for: mac)
        let reqSize = RemoteDesktopWindowModel.requestedPixels()
        let maxFPS = NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60
        let defaults = UserDefaults.standard
        let keepFront = defaults.bool(forKey: DefaultsKey.remoteDesktopWindowKeepFront)
        let independent = defaults.object(forKey: DefaultsKey.remoteDesktopWindowIndependentInput) as? Bool ?? true

        let session = RemoteDesktopSession(
            client: client,
            maxWidth: reqSize.width,
            maxHeight: reqSize.height,
            pointScale: reqSize.scale,
            maxFrameRate: maxFPS,
            virtualDisplay: false,
            windowID: windowID,
            windowFit: nil,
            windowKeepFront: keepFront,
            windowIndependentInput: independent,
            autoRestoreAudio: false,
            cursorImages: true
        )

        let proxy = ActiveProxy(
            key: key, mac: mac, directory: directory, client: client, session: session,
            handle: spawned.handle, pid: spawned.pid, onBringBack: onBringBack
        )
        proxies[key] = proxy

        // 绑定零拷贝帧推送（RDMA 原始 IOSurface 直接发 20 字节 surfaceID；HEVC 兜底转 BGRA）。
        let frameGeneration = OSAllocatedUnfairLock<UInt32>(initialState: 0)
        let fd = spawned.handle.fileDescriptor
        let txQueue = proxy.sendQueue
        let ciCtx = self.ciContext
        session.receiver.setHandlers(
            onImage: { image, _ in
                let gen = frameGeneration.withLock { value -> UInt32 in
                    value &+= 1
                    return value
                }
                let fmt = CVPixelBufferGetPixelFormatType(image)
                let width = CVPixelBufferGetWidth(image)
                let height = CVPixelBufferGetHeight(image)
                if (fmt == kCVPixelFormatType_ARGB2101010LEPacked || fmt == kCVPixelFormatType_32BGRA),
                   let surf = CVPixelBufferGetIOSurface(image)?.takeUnretainedValue() {
                    let sid = IOSurfaceGetID(surf)
                    if sid != 0 {
                        let hdr = WindowProxyWire.SurfaceFrameHeader(
                            surfaceID: sid, width: UInt32(width), height: UInt32(height),
                            pixelFormat: fmt, generation: gen
                        ).encode()
                        txQueue.async {
                            _ = WindowProxyWire.writeFrame(fd: fd, kind: .frameSurface, payload: hdr)
                        }
                        return
                    }
                }
                // 非全局表面（如 HEVC 软回退）：转紧凑 32BGRA 推送，保证 Wi-Fi 下同样可用。
                if let bgraPayload = Self.encodeBGRAFallback(image: image, context: ciCtx) {
                    txQueue.async {
                        _ = WindowProxyWire.writeFrame(fd: fd, kind: .frameBGRA, payload: bgraPayload)
                    }
                }
            },
            onCursor: { _ in }
        )

        session.onMenuSubmenuUpdate = { [weak proxy] path, items in
            guard let proxy, !proxy.closed else { return }
            let dto = WindowProxyWire.MenuSnapshotDTO(
                appName: proxy.session.info?.appName ?? appNameHint,
                path: path,
                items: items.map(Self.toDTO)
            )
            if let data = try? JSONEncoder().encode(dto) {
                proxy.send(kind: .menuSnapshot, payload: data)
            }
        }

        startReadLoop(for: proxy)
        startStateSync(for: proxy, appNameHint: appNameHint)

        if client.state != .connected {
            await client.connect()
        }
        await session.start()
        if session.state == .streaming {
            pushMetadata(for: proxy, appNameHint: appNameHint)
            session.requestWindowMenu(path: nil)
        } else if session.state.isTerminal {
            teardown(key: key, notifyProxy: true)
            return false
        }
        return true
    }

    func closeAll() {
        for key in Array(proxies.keys) {
            teardown(key: key, notifyProxy: true)
        }
    }

    // MARK: - 双向同步

    private func startStateSync(for proxy: ActiveProxy, appNameHint: String) {
        proxy.observeTask = Task { [weak self, weak proxy] in
            var lastMeta: WindowProxyWire.Metadata?
            var lastMenu: RemoteDesktopMenuSnapshot?
            var lastCursor: RemoteDesktopCursorImage?
            var lastGeom: CGSize = .zero

            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                guard let self, let proxy, !proxy.closed else { return }
                let s = proxy.session
                if s.state.isTerminal {
                    self.teardown(key: proxy.key, notifyProxy: true)
                    return
                }
                if let info = s.info {
                    let meta = WindowProxyWire.Metadata(
                        appName: info.appName ?? (appNameHint.isEmpty ? (info.windowTitle ?? "Remote App") : appNameHint),
                        macName: proxy.mac.name,
                        windowTitle: info.windowTitle ?? "",
                        displayWidth: info.displayWidth,
                        displayHeight: info.displayHeight,
                        iconPNG: info.appIconPNG,
                        isRDMA: s.isUsingRDMA,
                        rdmaLinkGbps: proxy.client.rdmaLinkGbps,
                        canControl: s.canControl
                    )
                    if meta != lastMeta {
                        lastMeta = meta
                        if let data = try? JSONEncoder().encode(meta) {
                            proxy.send(kind: .metadata, payload: data)
                        }
                    }
                    let geom = CGSize(width: info.displayWidth, height: info.displayHeight)
                    if geom != lastGeom && geom.width > 0 && geom.height > 0 {
                        lastGeom = geom
                        if let data = try? JSONEncoder().encode(WindowProxyWire.Geometry(displayWidth: geom.width, displayHeight: geom.height)) {
                            proxy.send(kind: .geometry, payload: data)
                        }
                    }
                }
                if let snap = s.menuSnapshot, snap != lastMenu {
                    lastMenu = snap
                    let dto = WindowProxyWire.MenuSnapshotDTO(
                        appName: snap.appName, path: snap.path, items: snap.items.map(Self.toDTO)
                    )
                    if let data = try? JSONEncoder().encode(dto) {
                        proxy.send(kind: .menuSnapshot, payload: data)
                    }
                }
                if let cur = s.cursorImage, cur != lastCursor {
                    lastCursor = cur
                    let dto = WindowProxyWire.Cursor(
                        png: cur.png, width: cur.width, height: cur.height, hotX: cur.hotX, hotY: cur.hotY
                    )
                    if let data = try? JSONEncoder().encode(dto) {
                        proxy.send(kind: .cursorImage, payload: data)
                    }
                }
            }
        }
    }

    private func pushMetadata(for proxy: ActiveProxy, appNameHint: String) {
        guard let info = proxy.session.info else { return }
        let meta = WindowProxyWire.Metadata(
            appName: info.appName ?? (appNameHint.isEmpty ? (info.windowTitle ?? "Remote App") : appNameHint),
            macName: proxy.mac.name,
            windowTitle: info.windowTitle ?? "",
            displayWidth: info.displayWidth,
            displayHeight: info.displayHeight,
            iconPNG: info.appIconPNG,
            isRDMA: proxy.session.isUsingRDMA,
            rdmaLinkGbps: proxy.client.rdmaLinkGbps,
            canControl: proxy.session.canControl
        )
        if let data = try? JSONEncoder().encode(meta) {
            proxy.send(kind: .metadata, payload: data)
        }
    }

    private func startReadLoop(for proxy: ActiveProxy) {
        let fd = proxy.handle.fileDescriptor
        let key = proxy.key
        DispatchQueue.global(qos: .userInteractive).async { [weak self, weak proxy] in
            while let (kind, payload) = WindowProxyWire.readFrame(fd: fd) {
                switch kind {
                case .input:
                    if let ev = try? JSONDecoder().decode(WindowProxyWire.InputEvent.self, from: payload) {
                        let mapped = Self.toDesktopInput(ev)
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { proxy?.session.send(mapped) }
                        }
                    }
                case .refit:
                    if let geom = try? JSONDecoder().decode(WindowProxyWire.Geometry.self, from: payload) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                guard let session = proxy?.session else { return }
                                Task { await session.refitWindow(to: CGSize(width: geom.displayWidth, height: geom.displayHeight), allowInitialFit: true) }
                            }
                        }
                    }
                case .menuRequest:
                    if let req = try? JSONDecoder().decode(WindowProxyWire.MenuRequestDTO.self, from: payload) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { proxy?.session.requestWindowMenu(path: req.path) }
                        }
                    }
                case .menuInvoke:
                    if let inv = try? JSONDecoder().decode(WindowProxyWire.MenuInvokeDTO.self, from: payload) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { proxy?.session.invokeWindowMenu(path: inv.path, expectedTitle: inv.expectedTitle) }
                        }
                    }
                case .pasteTrigger:
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let session = proxy?.session else { return }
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
                case .bringBackToUTerm:
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            let bringBack = proxy?.onBringBack
                            self?.teardown(key: key, notifyProxy: false)
                            bringBack?(RemoteDesktopWindowID(macID: key.macID, windowID: key.windowID))
                            NSApp.activate(ignoringOtherApps: true)
                        }
                    }
                    return
                case .windowClosed:
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.teardown(key: key, notifyProxy: false) }
                    }
                    return
                default:
                    break
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.teardown(key: key, notifyProxy: false) }
            }
        }
    }

    private func teardown(key: ProxyKey, notifyProxy: Bool) {
        guard let proxy = proxies.removeValue(forKey: key), !proxy.closed else { return }
        proxy.closed = true
        proxy.observeTask?.cancel()
        proxy.observeTask = nil
        proxy.session.onMenuSubmenuUpdate = nil
        proxy.session.receiver.setHandlers(onImage: nil, onCursor: nil)
        if notifyProxy {
            proxy.send(kind: .close)
        }
        proxy.session.stop()
        proxy.directory.releaseClient(macID: key.macID)
        try? proxy.handle.close()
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

    private nonisolated static func toDesktopInput(_ event: WindowProxyWire.InputEvent) -> RemoteDesktopInput {
        switch event {
        case .move(let x, let y):
            return .move(x: x, y: y)
        case .button(let raw, let down, let clicks, let x, let y, let mods):
            let btn = RemoteMouseButton(rawValue: raw) ?? .left
            return .button(btn, down: down, clickCount: clicks, x: x, y: y,
                           modifiers: RemoteKeyModifiers(rawValue: UInt32(mods)))
        case .scroll(let dx, let dy, _, let phaseRaw, let momRaw):
            let phase: RemoteScrollPhase
            if momRaw == 1 { phase = .momentumBegan }
            else if momRaw == 2 { phase = .momentum }
            else if momRaw == 3 { phase = .momentumEnded }
            else if phaseRaw == 1 { phase = .began }
            else if phaseRaw == 2 { phase = .changed }
            else if phaseRaw == 3 { phase = .ended }
            else { phase = .none }
            return .scroll(dx: dx, dy: dy, phase: phase)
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
#endif
