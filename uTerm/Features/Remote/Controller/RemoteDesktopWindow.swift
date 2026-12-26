import AppKit
import Observation
import SwiftUI
import UDesignKit

/// 远程 Mac 屏幕窗口的身份：`windowID == nil && !virtualDisplay` 为整屏（一台 Mac 最多一个）；
/// `windowID != nil` 为独立投射的单窗口；`virtualDisplay == true` 为独立虚拟扩展屏窗口。
nonisolated struct RemoteDesktopWindowID: Codable, Hashable, Sendable {
    /// `RemoteMacDirectory.Mac.id`。
    let macID: String
    /// 非 nil 时该窗口独立投射远端这个窗口。
    var windowID: UInt32? = nil
    /// true 时该窗口以独立 2× HiDPI 虚拟扩展屏模式打开。
    var virtualDisplay: Bool = false

    init(macID: String, windowID: UInt32? = nil, virtualDisplay: Bool = false) {
        self.macID = macID
        self.windowID = windowID
        self.virtualDisplay = virtualDisplay && windowID == nil
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        macID = try c.decode(String.self, forKey: .macID)
        windowID = try c.decodeIfPresent(UInt32.self, forKey: .windowID)
        virtualDisplay = (try c.decodeIfPresent(Bool.self, forKey: .virtualDisplay) ?? false) && windowID == nil
    }
}

/// 屏幕窗口的状态：连那台 Mac（与它的终端窗口共用一条连接），连上后开一路画面。
@MainActor
@Observable
final class RemoteDesktopWindowModel {
    let client: RemoteMacClient
    let session: RemoteDesktopSession
    /// 是否是以独立单窗口模式打开（从窗口选择器弹出独立窗口）。
    let isStandaloneWindow: Bool
    /// 是否是以独立虚拟扩展屏模式打开。
    let isStandaloneVirtualDisplay: Bool
    @ObservationIgnored private var closed = false

    init(client: RemoteMacClient, session: RemoteDesktopSession? = nil,
         virtualDisplay: Bool = false,
         windowID: UInt32? = nil, windowFit: CGSize? = nil,
         windowIndependentInput: Bool = true) {
        self.client = client
        self.isStandaloneWindow = windowID != nil
        self.isStandaloneVirtualDisplay = virtualDisplay && windowID == nil
        let size = (windowID == nil && !virtualDisplay)
            ? Self.initialRequestedPixels(defaultWindowCanvas: CGSize(width: 1280, height: 802))
            : Self.requestedPixels()
        let maxFPS = NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60
        self.session = session ?? RemoteDesktopSession(
            client: client, maxWidth: size.width, maxHeight: size.height,
            pointScale: size.scale, displayTextScale: RemoteDesktopTextScale.stored(),
            maxFrameRate: maxFPS,
            virtualDisplay: virtualDisplay,
            windowID: windowID, windowFit: windowFit,
            windowIndependentInput: windowIndependentInput,
            autoRestoreAudio: windowID == nil && !virtualDisplay, cursorImages: true)
    }

    /// 连上（第一次时在那台 Mac 上核对配对数字），再开流。已经在放就什么也不做。
    func start() async {
        closed = false
        // 外部画面源的会话没有要连的 Mac；原生 Provider 会话由 `session.start()` 自己建连以便在握手完成瞬间触发预解锁。
        if !session.isExternal, session.nativeLifecycle == nil { await client.connect() }
        await startStreamIfConnected()
    }

    /// 连接状态变了（核对完配对、断线重连上）：还没在放就开流。
    func startStreamIfConnected() async {
        guard !closed, session.isExternal || client.state == .connected else { return }
        switch session.state {
        case .idle, .failed, .ended: await session.start()
        case .connecting, .streaming, .reconnecting, .unsupported: break
        }
    }

    /// 旁观时点了「接管」（`RemoteDesktopWatchRouter.tookOver`）。
    @ObservationIgnored var onTakeOver: (() -> Void)?

    /// 旁观（「允许并观看」开的窗口）时点了「接管」：变成普通的远程桌面，之后授权结束也不关这扇窗口。
    func takeOver() async {
        guard session.watchOnly else { return }
        onTakeOver?()
        await session.takeOver()
    }

    /// 别的设备正看着那台 Mac，人还是要旁观：把它挤掉。
    func watchAnyway() async {
        guard session.watchOnly, !closed else { return }
        await session.watchAnyway()
    }

    /// 关窗口：停掉这一路画面（那台 Mac 停止采集，帘幕随之撤掉）。连接由目录按窗口计数决定断不断。
    func close() {
        closed = true
        session.stop()
        session.endLifecycle()
    }

    /// 要多大的画面：按本机最大那块屏幕的像素（见 `RemoteDesktopSession.requestedSize`）。那台 Mac 会按自己
    /// 显示器的比例套进这个框里；它没接显示器时按这些像素除以 `scale` 的点数建虚拟屏（和这块屏一样大）。
    /// `scale` 取像素最多的那块屏的。
    /// 首次打开整屏桌面窗口时的请求像素：开启「适应窗口」时直接按默认窗口画布尺寸起步，免去首帧后再重配一次虚拟屏。
    static func initialRequestedPixels(defaultWindowCanvas: CGSize = CGSize(width: 1180, height: 742),
                                       defaults: UserDefaults = RemoteLocalState.defaults) -> (width: Int, height: Int, scale: Double) {
        if defaults.bool(forKey: DefaultsKey.remoteDesktopFitCanvas),
           defaultWindowCanvas.width >= 320, defaultWindowCanvas.height >= 240 {
            let backing = NSScreen.main?.backingScaleFactor ?? 2.0
            let w = max(640, Int((defaultWindowCanvas.width * backing).rounded()) & ~1)
            let h = max(480, Int((defaultWindowCanvas.height * backing).rounded()) & ~1)
            return (w, h, RemoteDesktopRequestSize.pointScale(displayScale: backing))
        }
        return requestedPixels()
    }

    static func requestedPixels(screens: [NSScreen] = NSScreen.screens) -> (width: Int, height: Int, scale: Double) {
        requestedPixels(screens: screens.map { (size: $0.frame.size, scale: $0.backingScaleFactor) })
    }

    static func requestedPixels(screens: [(size: CGSize, scale: CGFloat)]) -> (width: Int, height: Int, scale: Double) {
        var long = 0, short = 0, scale = 2.0
        for screen in screens {
            let w = Int(screen.size.width * screen.scale), h = Int(screen.size.height * screen.scale)
            if max(w, h) > long { scale = Double(screen.scale) }
            long = max(long, max(w, h))
            short = max(short, min(w, h))
        }
        let size = RemoteDesktopSession.requestedSize(longPixels: long, shortPixels: short)
        return (size.width, size.height, scale)
    }
}

/// 一台远程 Mac 的屏幕窗口：整窗黑底，顶上一条细栏（居中是名字与状态点，右边是声音、读数、帘幕、全屏），
/// 下面全是画面，和手机上的远程桌面一样。画面上按状态盖遮罩（连接中 / 核对配对 / 失败 / 锁屏…）。
struct RemoteDesktopWindowView: View {
    let windowID: RemoteDesktopWindowID?

    @Environment(RemoteMacDirectory.self) private var directory
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var model: RemoteDesktopWindowModel?
    @State private var missing = false
    /// 在 `RemoteDesktopWatchRouter` 登记时拿到的令牌（关窗口时交回）。
    @State private var watchToken: UUID?
    @AppStorage(DefaultsKey.remoteDesktopNativeWindowMode) private var nativeWindowModePref = true

    private var usesNativeWindowChrome: Bool {
        windowID?.windowID != nil && nativeWindowModePref
    }

    var body: some View {
        Group {
            if let model {
                RemoteDesktopContent(model: model, macID: windowID?.macID,
                                     nativeWindowMode: usesNativeWindowChrome,
                                     onToggleNativeMode: { nativeWindowModePref.toggle() },
                                     onDismissWindow: { dismiss() },
                                     onDiagnose: windowID.map { id in
                    { openWindow(value: RemoteDiagnosticsWindowID(macID: id.macID)) }
                })
            } else {
                RemoteDesktopEmptyWindow(title: missing ? String(localized: "找不到这台 Mac") : "",
                                         message: missing ? String(localized: "它可能已被忘记。在「我的 Mac」里重新配对。") : nil)
            }
        }
        .remoteDesktopWindowChrome(
            title: windowTitle,
            minWidth: usesNativeWindowChrome ? RemoteNativeWindowGeometry.minimumContentSize.width : 640,
            minHeight: usesNativeWindowChrome ? RemoteNativeWindowGeometry.minimumContentSize.height : 420,
            nativeBorderless: usesNativeWindowChrome
        )
        .task { await start() }
        .onDisappear {
            if let windowID, let watchToken {
                RemoteDesktopWatchRouter.shared.windowClosed(macID: windowID.macID, token: watchToken)
                self.watchToken = nil
            }
            guard let model else { return }
            model.close()
            if let windowID { directory.releaseClient(macID: windowID.macID) }
        }
    }

    private var windowTitle: String {
        guard let model else { return String(localized: "屏幕") }
        if model.isStandaloneWindow, let title = model.session.info?.windowTitle, !title.isEmpty {
            return "\(title) · \(model.client.macName)"
        }
        if model.isStandaloneVirtualDisplay || model.session.isVirtualDisplay {
            return String(localized: "\(model.client.macName) 的虚拟扩展屏")
        }
        return model.session.watchOnly
            ? String(localized: "\(model.client.macName) 的屏幕（旁观）")
            : String(localized: "\(model.client.macName) 的屏幕")
    }

    private func start() async {
        guard let windowID else {
            dismiss()
            return
        }
        guard model == nil else { return }
        if !directory.isActivated { directory.activate() }
        guard let mac = directory.mac(id: windowID.macID) else {
            missing = true
            return
        }
        let acquired = directory.acquireClient(for: mac)
        if let targetWindowID = windowID.windowID {
            let defaults = UserDefaults.standard
            let independent = RemoteWindowProxyHub.prefersIndependentInput(defaults: defaults)
            let model = RemoteDesktopWindowModel(client: acquired, windowID: targetWindowID,
                                                 windowIndependentInput: independent)
            self.model = model
            await model.start()
        } else if windowID.virtualDisplay {
            let model = RemoteDesktopWindowModel(client: acquired, virtualDisplay: true)
            self.model = model
            await model.start()
        } else {
            // 授权面板上点「允许并观看」开的：从旁观起步；授权结束时由 router 关掉（还在旁观的话）。
            let dismiss = self.dismiss
            let registered = RemoteDesktopWatchRouter.shared.windowOpened(macID: windowID.macID) { dismiss() }
            watchToken = registered.token
            let model = RemoteDesktopWindowModel(client: acquired)
            model.session.setWatchOnly(registered.watching)
            model.onTakeOver = { RemoteDesktopWatchRouter.shared.tookOver(macID: windowID.macID) }
            self.model = model
            await model.start()
        }
    }
}

/// 还没有画面可放时的整扇窗口（找不到要看的那台、打不开）：顶栏上一个标题，黑底上一句说明。
struct RemoteDesktopEmptyWindow: View {
    let title: String
    var message: String?

    var body: some View {
        VStack(spacing: 0) {
            RemoteDesktopTitleBar { Text(verbatim: title).foregroundStyle(.white.opacity(0.9)) }
            Color.black.overlay {
                if let message {
                    Text(verbatim: message)
                        .font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .padding(24)
                }
            }
        }
    }
}

extension View {
    /// 屏幕窗口的外框：整窗黑底、固定深色、内容顶到标题栏里、⌘W 只关这扇窗口。
    /// `nativeBorderless` 为 true 时隐藏本机红绿灯与背景黑底，让远端独立 App 窗口以 1:1 原生圆角窗口直接长在本机桌面上。
    func remoteDesktopWindowChrome(title: String, minWidth: CGFloat = 640, minHeight: CGFloat = 420,
                                   nativeBorderless: Bool = false) -> some View {
        ignoresSafeArea(.container, edges: .top)
            .background(nativeBorderless ? Color.clear : Color.black)
            .environment(\.colorScheme, .dark)
            .background { RemoteDesktopDarkWindowAppearance() }
            .background { WorkspaceWindowChrome(serverName: "", background: nativeBorderless ? .clear : .black) }
            .background { RemoteNativeWindowChromeBridge(enabled: nativeBorderless) }
            .background { WindowTitleBinding(title: title) }
            // 「发送系统快捷键」关闭或旁观/临时释放捕获时，⌘W 关本机窗口；开启且画布可控聚焦时放行给画布发往远端。
            .background {
                WorkspaceCloseShortcutInstaller(
                    shouldIntercept: { window in
                        guard let canvas = RemoteDesktopCanvasNSView.activeCanvas(in: window) else { return true }
                        return !canvas.interceptsCloseShortcut
                    },
                    onCloseShortcut: { window in window.performClose(nil) }
                )
            }
            .frame(minWidth: minWidth, minHeight: minHeight)
    }
}
