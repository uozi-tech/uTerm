import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Observation

/// 采集源的色度与帧率参数（由开流协商决定）。
nonisolated struct RemoteCaptureOptions: Equatable, Sendable {
    var tenBit: Bool
    var chroma444: Bool = false
    /// 主流跑低延迟 10-bit 4:2:0 时，静止旁路精修是否从原始 BGRA 采集重出 10-bit 4:4:4 全色度画面。
    var stillChroma444: Bool = false
    var frameRate: Int = 60
    /// 雷电 RDMA 零编码数据面就绪时，优先直接输出原生 `BGRA8` `IOSurface` 供 RDMA 零拷贝直传；
    /// 超出单 MR 大小上限或 RDMA 拆除时由编码器无缝接手 HEVC。
    var preferRawBGRA: Bool = false
    /// 单窗采集全程保持 `desktopIndependentWindow`（不切 `fixedCapture` 显示器裁切），供跨屏拖拽与屏外停泊窗口零黑块采集。
    var preferFollowWindowCapture: Bool = false
}

/// 远程桌面在 Mac 上依赖的外部能力：开关、授权、显示器、采集、注入。
///
/// 生产用 `live`（ScreenCaptureKit + CGEvent + 设置开关）；测试换成合成画面与记录器，
/// 其余（服务端、连接、发送端、编码、链路）与生产完全同一份代码。
struct RemoteDesktopEnvironment {
    var isEnabled: @MainActor () -> Bool
    var thermalState: @MainActor () -> ProcessInfo.ThermalState = { .nominal }
    /// 两项授权查询是 async：系统要同步问 tccd，各 15–40 ms，`live` 放到后台线程跑。
    var screenCaptureAuthorized: @MainActor () async -> Bool
    var canPostEvents: @MainActor () async -> Bool
    /// 要看的显示器（nil = 主显示器）。
    var display: @MainActor (_ requested: UInt32?) -> RemoteDesktopDisplay?
    /// 同步主控端期望的最高刷新率给无头虚拟屏与窗口模式虚拟屏（`RemoteHeadlessDisplay` / `RemoteWindowStage` 共用 120Hz/60Hz 建屏逻辑）。
    var setPreferredRefreshRate: @MainActor (_ maxFrameRate: Int?) -> Void = { _ in }
    var setPreferredTextScale: @MainActor (_ textScale: Double?) -> Void = { _ in }
    /// 开流前整理显示器：无显示器的 Mac 建一块按看的设备像素（与方向无关）和它的像素倍数来的 2 倍虚拟屏
    ///（`RemoteHeadlessDisplay`）。`pointScale` 为 nil 是老的主控端没报。
    var prepareDisplays: @MainActor (_ viewerPixels: (width: Int, height: Int), _ pointScale: Double?) async -> Void
        = { _, _ in }
    /// 提前把硬件编码器热好（`RemoteVideoEncoder.prewarm`）。测试里缺省什么都不做。
    var prewarmEncoder: @Sendable () async -> Void = {}
    /// 看过屏幕的设备连上来时先把显示器准备好（无显示器的 Mac 预建虚拟屏，见 `RemoteHeadlessDisplay.prewarm`）。
    var prewarmDisplays: @MainActor (_ viewerPixels: (width: Int, height: Int), _ pointScale: Double?) async -> Void
        = { _, _ in }
    /// 有没有人在看桌面：没人了虚拟屏过一会儿拆掉，又有人来就留着。
    var displaysInUse: @MainActor (_ inUse: Bool) -> Void = { _ in }
    /// 按需创建/获取独立虚拟扩展屏（`RemoteExtendedVirtualDisplay`），返回显示器 ID；不支持或失败返回 nil。
    var acquireVirtualDisplay: @MainActor (_ owner: UUID, _ viewerPixels: (width: Int, height: Int),
                                           _ pointScale: Double?, _ refreshRate: Int) async -> CGDirectDisplayID?
        = { _, _, _, _ in nil }
    /// 释放一个独立虚拟扩展屏使用者引用。
    var releaseVirtualDisplay: @MainActor (_ owner: UUID) -> Void = { _ in }
    /// 此刻接着的全部显示器（主显示器在前）。
    var listDisplays: @MainActor () -> [RemoteDesktopDisplaySummary] = { [] }
    /// 此刻能单独看的窗口，最前面的在前。
    var listWindows: @MainActor (RemoteDesktopWindows.Scope) -> [RemoteDesktopWindowSummary] = { _ in [] }
    /// 这些窗口所属 App 的图标（PNG），键是 App 名。只在主控端要图标时才调。
    var listWindowIcons: @MainActor ([RemoteDesktopWindowSummary]) -> [String: Data] = { _ in [:] }
    /// 装着的 App（不含图标）。扫盘在后台线程做。
    var listApps: @MainActor () async -> [RemoteDesktopApp] = { [] }
    /// 这几个 App 的图标（PNG），键是 `RemoteDesktopApp.id`。
    var appIcons: @MainActor (_ ids: [String]) async -> [String: Data] = { _ in [:] }
    /// 打开一个 App 并等它的窗口出来；打开了但没有窗口返回 nil，打不开抛错。
    var launchApp: @MainActor (_ id: String, _ activate: Bool) async throws -> RemoteDesktopWindowSummary?
        = { _, _ in nil }
    /// 只看一个窗口时的采集目标（把窗口当成一块「显示器」，`windowID` 不为 nil）和窗口标题。窗口没了返回 nil。
    var window: @MainActor (_ id: UInt32) -> (display: RemoteDesktopDisplay, title: String)? = { _ in nil }
    /// 把窗口提到最前（要「辅助功能」授权）。点击只会落到最上面的窗口上，被盖住的窗口点不到。
    var raiseWindow: @MainActor (_ id: UInt32) async -> Void = { _ in }
    /// 输入按进程投递时开流前用：同一个 App 有别的窗口叠在它上面才提，而且不激活 App（见 `RemoteDesktopWindows.surface`）。
    var surfaceWindow: @MainActor (_ id: UInt32) async -> Void = { _ in }
    /// 这个窗口的 App 此刻是不是当前 App。窗口已经没了也算是（没有可提的东西）。
    var windowAppIsFront: @MainActor (_ id: UInt32) -> Bool = { _ in true }
    /// 把窗口调成这么大（点，要「辅助功能」授权）。返回改之前的位置，没改返回 nil。
    var fitWindow: @MainActor (_ id: UInt32, _ size: CGSize) async -> CGRect? = { _, _ in nil }
    /// 同 `fitWindow`，但总是放到窗口模式的虚拟屏上（`RemoteWindowStage.fit` 的 `alwaysStages`）：在原来的屏幕上被盖住、
    /// 人切走了桌面，App 就不画了。nil = 没有虚拟屏可用，照 `fitWindow` 来。
    var stageWindow: (@MainActor (_ id: UInt32, _ size: CGSize) async -> CGRect?)? = nil
    /// 窗口此刻够不够得着（见 `RemoteDesktopWindows.isWithinReach`）：停在别的桌面上时调不了大小，也搬不动。
    var isWindowWithinReach: @MainActor (_ id: UInt32) async -> Bool = { _ in true }
    /// 拖拽改尺寸进行中的零休眠快调路径（单次 AXSize，不等待动画停稳也不触发采集重配）；nil 时回退 `fitWindow`。
    var liveFitWindow: (@MainActor (_ id: UInt32, _ size: CGSize) async -> CGRect?)? = nil
    /// 把调过大小的窗口放回原来的位置和大小。放回去了（或窗口没了）返回 true，改不动返回 false。
    var restoreWindow: @MainActor (_ id: UInt32, _ frame: CGRect) async -> Bool = { _, _ in true }
    /// 不再试着把这个窗口放回去了（解锁后还是改不动）：为它留着的虚拟屏可以拆了。
    var abandonWindow: @MainActor (_ id: UInt32) -> Void = { _ in }
    /// 只看一个窗口时取其所属 App 名称、远端 PID 与 128px PNG 图标（供主控端原生菜单栏与独立 Dock 代理进程用）。
    var windowOwner: @MainActor (_ id: UInt32) -> (app: String, pid: pid_t, iconPNG: Data?)? = { _ in nil }
    /// 根据远端进程 PID 取其 Bundle ID（如 `com.apple.Safari`），供融合模式按 App 维度聚合多窗。
    var windowBundleID: @MainActor (_ pid: pid_t) -> String? = { _ in nil }
    /// 创建融合模式窗口拓扑监控器（被控端按需订阅；测试里可注入假实现）。
    var makeWindowTopologyMonitor: (@MainActor (_ includeIcons: Bool, _ onUpdate: @escaping @MainActor (RemoteDesktopWindowTopologyUpdate) -> Void) -> any RemoteDesktopWindowTopologyMonitoring)? = nil
    /// 抓取该窗口所属 App 的顶部系统菜单栏快照（`path == nil` 顶层 + 一级子菜单；`path != nil` 按需懒加载子菜单）。
    var readWindowMenu: @MainActor (_ windowID: UInt32, _ path: [Int]?) async -> RemoteDesktopMenuSnapshot? = { _, _ in nil }
    /// 在远端原地触发对应路径的菜单项（`AXPress`，不移动远端鼠标）。
    var invokeWindowMenu: @MainActor (_ windowID: UInt32, _ path: [Int], _ expectedTitle: String) async -> Bool = { _, _, _ in false }
    var makeSource: @MainActor (_ display: RemoteDesktopDisplay, _ width: Int, _ height: Int, _ tenBit: Bool)
        -> any RemoteDesktopFrameSource
    /// 带完整协商参数（4:4:4 色度、120 fps 帧率）的采集源构造入口；未设置时退回 `makeSource`（兼容既有测试假件）。
    var makeStreamSource: (@MainActor (_ display: RemoteDesktopDisplay, _ width: Int, _ height: Int,
                                       _ options: RemoteCaptureOptions) -> any RemoteDesktopFrameSource)? = nil
    /// `independent`：只看一个窗口时主控端要了「独立键鼠」——输入直接投给窗口所在的进程，不动 Mac 上的指针。
    var makeInjector: @MainActor (_ display: RemoteDesktopDisplay, _ independent: Bool) -> any RemoteDesktopInputSink
    /// Mac 光标的全局坐标（在连接队列上轮询）。
    var cursorLocation: (@Sendable () -> CGPoint?)?
    /// 光标形状的指纹（便宜，每 100 ms 调一次）与图（贵，指纹变了才调）。nil = 不发形状。
    var cursorSignature: (@MainActor () -> Int?)? = nil
    var cursorImage: (@MainActor () -> RemoteDesktopCursorImage?)? = nil
    /// Mac 的系统剪贴板（拷贝的文字回传手机）。nil = 不回传。
    var clipboard: (any RemoteDesktopClipboardSource)? = nil
    /// 另一台 Mac 送来的文件、截图放进哪块剪贴板。nil = 不做互传（也就不声明 `desktop-share-v1`）。
    var shareBoard: (any RemoteShareBoard)? = nil
    /// 拖进来的东西落在什么上面（全局坐标；给了进程号就只在那个 App 里找）。在后台线程上调。
    var dropTarget: @Sendable (_ point: CGPoint, _ pid: pid_t?) -> RemoteShareDropTarget = { _, _ in .content }
    /// 锁屏状态、唤醒、远程解锁与帘幕。nil = 这台 Mac 不支持远程解锁（不声明 `desktop-unlock` 能力）。
    var makeScreenController: (@MainActor () -> any RemoteScreenController)? = nil
    /// 用户是否打开了「允许远程解锁」。关着时不声明 `desktop-unlock` 能力、也拒绝解锁请求。
    var isUnlockEnabled: @MainActor () -> Bool = { false }
    /// 开流前点亮显示器并等它醒来：息屏时 ScreenCaptureKit 列不出睡着的显示器，采集会起不来。测试里不做事。
    var wakeDisplay: @MainActor (_ id: CGDirectDisplayID) async -> Void = { _ in }
    /// Mac 此刻停在锁屏界面。窗口模式靠它判断「窗口调不动大小是不是因为锁着屏」（见
    /// `RemoteHostConnection.awaitWindowFit`）。和 `makeScreenController` 分开：那个只在支持远程解锁时才有。
    var isScreenLocked: @MainActor () -> Bool = { false }
    /// 这块显示器顶上此刻显示着的菜单栏多高（点）；没显示返回 nil。
    var menuBarHeight: @MainActor (_ displayID: UInt32) -> Double? = { _ in nil }
    /// 调度中心、聚焦搜索这些系统操作此刻绑着的快捷键（见 `RemoteSystemHotKeys`）。
    var systemShortcuts: @MainActor () -> [String: RemoteSystemShortcut]? = { nil }
    /// 这块屏上此刻能单独挪的窗口；正拖着东西、屏不在了返回 nil（见 `RemoteWindowCornerKeeper`）。
    var cornerScene: @MainActor (_ displayID: UInt32) async -> RemoteCornerScene? = { _ in nil }
    /// 把窗口挪到（必要时缩到）这里，返回它实际到的位置；改不动返回 nil。
    var placeWindow: @MainActor (_ id: UInt32, _ frame: CGRect) async -> CGRect? = { _, _ in nil }
    /// 登录这台 Mac 自己的屏幕共享，借它送原生触摸；不带密码时只看能不能用。nil = 系统不支持。
    var openNativeTouch: (@MainActor (_ password: String?, _ onClosed: @escaping @Sendable () -> Void) async
        -> RemoteNativeTouchOpening)? = nil
    /// 用户是否打开了「允许传输声音」。
    var isAudioEnabled: @MainActor () -> Bool = { false }
    /// 系统声音的来源。nil = 这台 Mac 不送声音。
    /// `windowAppOnly`：看的是一扇窗口，只要它所属 App 的声音。
    var makeAudioSource: (@MainActor (_ display: RemoteDesktopDisplay, _ windowAppOnly: Bool) -> any RemoteAudioSource)? = nil
    /// 窗口自己的原生全屏状态与红绿灯位置（见 `RemoteDesktopWindows.chromeState`）。在后台队列上调。
    var windowChromeState: @Sendable (_ id: UInt32) -> RemoteDesktopWindows.ChromeState? = { _ in nil }
    /// 切换目标窗口的 macOS 原生全屏（不支持原生全屏时回退缩放）。
    var toggleWindowFullScreen: @MainActor (_ id: UInt32) async -> Bool = { _ in false }
    /// 这几个窗口此刻的缩略图（JPEG，长边约 `pixels` 像素），键是窗口号。截不到的不在里面。
    var windowThumbnails: @Sendable (_ ids: [UInt32], _ pixels: Int) async -> [UInt32: Data] = { _, _ in [:] }

    // 给程序用的屏幕会话（computer use，`RemoteComputerUseSession`）。缺省值让只测远程桌面的用例不用管它们。
    /// 截一张图（显示器或窗口），按 `shot` 的尺寸与格式编好。nil = 这台 Mac 截不了，回 `capture_failed`。
    var captureScreenshot: (@MainActor (_ target: RemoteDesktopDisplay, _ shot: RemoteComputerUseShot) async throws
        -> RemoteComputerUseCapture)? = nil
    /// 安全输入开着（密码框、终端的「安全键盘输入」）：这时不替程序打字。任何线程。
    var secureInputActive: @Sendable () -> Bool = { false }
    /// 屏上有系统验证框（SecurityAgent / coreautha）：这时不替程序点或打字。
    var authPromptOnScreen: @MainActor () -> Bool = { false }
    /// 屏上系统隐私授权框（`RemoteConsentPromptDetector`）的全局坐标范围；没有为 nil。在屏上时程序的输入动作要主控端的人确认。
    var consentPromptBounds: @MainActor () -> CGRect? = { nil }
    /// 程序用的注入器。nil = 用 `makeInjector(display, false)`（全局通道）。生产里另取一段按键编号，免得和人的
    /// 远程桌面同时注入时被系统配错组。
    var makeAgentInjector: (@MainActor (_ display: RemoteDesktopDisplay) -> any RemoteDesktopInputSink)? = nil

    /// 没接入设置时（测试里只测终端的那些用例）：桌面一律关闭。
    static let disabled = RemoteDesktopEnvironment(
        isEnabled: { false }, screenCaptureAuthorized: { false }, canPostEvents: { false }, display: { _ in nil },
        makeSource: { _, _, _, _ in fatalError("远程桌面未启用") }, makeInjector: { _, _ in fatalError("远程桌面未启用") },
        cursorLocation: nil)

    static func live(settings: RemoteControlSettings) -> RemoteDesktopEnvironment {
        RemoteDesktopEnvironment(
            isEnabled: { settings.isDesktopEnabled },
            thermalState: { ProcessInfo.processInfo.thermalState },
            screenCaptureAuthorized: { await RemoteDesktopPermissions.screenCaptureGranted() },
            canPostEvents: { await RemoteDesktopPermissions.postEventsGranted() },
            display: { requested in RemoteDesktopEnvironment.display(id: requested ?? CGMainDisplayID()) },
            setPreferredRefreshRate: { maxFrameRate in
                RemoteHeadlessDisplay.setPreferredFrameRate(maxFrameRate)
            },
            setPreferredTextScale: { textScale in
                RemoteHeadlessDisplay.setPreferredTextScale(textScale)
            },
            prepareDisplays: { viewer, scale in
                await RemoteHeadlessDisplay.ensureHiDPI(viewerPixels: viewer, pointScale: scale)
            },
            prewarmEncoder: { await RemoteVideoEncoder.prewarm() },
            prewarmDisplays: { viewer, scale in
                await RemoteHeadlessDisplay.prewarm(viewerPixels: viewer, pointScale: scale)
            },
            displaysInUse: { inUse in
                if inUse { RemoteHeadlessDisplay.cancelRelease() } else { RemoteHeadlessDisplay.scheduleRelease() }
            },
            acquireVirtualDisplay: { owner, viewer, scale, refreshRate in
                await RemoteExtendedVirtualDisplay.acquire(owner: owner, viewerPixels: viewer,
                                                           pointScale: scale, refreshRate: refreshRate)
            },
            releaseVirtualDisplay: { owner in
                RemoteExtendedVirtualDisplay.release(owner: owner)
            },
            listDisplays: { RemoteDesktopEnvironment.activeDisplays() },
            listWindows: { RemoteDesktopWindows.list($0) },
            listWindowIcons: { RemoteDesktopWindows.appIcons(for: $0) },
            listApps: { await RemoteDesktopApps.list() },
            appIcons: { ids in await RemoteDesktopApps.icons(for: ids) },
            launchApp: { id, activate in try await RemoteDesktopApps.launch(id: id, activate: activate) },
            window: { id in
                RemoteDesktopWindows.target(id: id).map { ($0.display, $0.entry.title.isEmpty ? $0.entry.app : $0.entry.title) }
            },
            raiseWindow: { id in
                // 同步等辅助功能接口（对方卡住时最多 1 秒），不占主线程。
                _ = await Task.detached { RemoteDesktopWindows.raise(id: id) }.value
            },
            surfaceWindow: { id in
                await Task.detached { RemoteDesktopWindows.surface(id: id) }.value
            },
            windowAppIsFront: { id in RemoteDesktopWindows.appIsFront(id: id) },
            // 屏幕放得下就原地调；放不下先挪到虚拟屏上（`RemoteWindowStage`）。还原时放回原处，虚拟屏随后拆掉。
            fitWindow: { id, size in await RemoteWindowStage.fit(id: id, size: size) },
            stageWindow: { id, size in await RemoteWindowStage.fit(id: id, size: size, alwaysStages: true) },
            isWindowWithinReach: { id in await Task.detached { RemoteDesktopWindows.isWithinReach(id: id) }.value },
            liveFitWindow: { id, size in await RemoteWindowStage.quickFit(id: id, size: size) },
            restoreWindow: { id, frame in
                let done = await Task.detached { RemoteDesktopWindows.restore(id: id, frame: frame) }.value
                RemoteWindowStage.restoreAttempted(id: id, done: done)
                return done
            },
            abandonWindow: { id in RemoteWindowStage.restored(id: id) },
            windowOwner: { id in
                guard let entry = RemoteDesktopWindows.viewed(id: id)?.entry else { return nil }
                let iconPNG = NSRunningApplication(processIdentifier: entry.pid)?.icon
                    .flatMap { RemoteDesktopWindows.png(of: $0, pixels: 128) }
                return (entry.app, entry.pid, iconPNG)
            },
            windowBundleID: { pid in
                NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            },
            makeWindowTopologyMonitor: { includeIcons, onUpdate in
                RemoteDesktopWindowTopologyMonitor(includeIcons: includeIcons, onUpdate: onUpdate)
            },
            readWindowMenu: { id, path in
                await Task.detached { RemoteWindowMenuMirror.snapshot(windowID: id, path: path) }.value
            },
            invokeWindowMenu: { id, path, expectedTitle in
                await Task.detached { RemoteWindowMenuMirror.invoke(windowID: id, path: path, expectedTitle: expectedTitle) }.value
            },
            makeSource: { display, width, height, tenBit in
                ScreenCaptureFrameSource(display: display, width: width, height: height, tenBit: tenBit)
            },
            makeStreamSource: { display, width, height, options in
                ScreenCaptureFrameSource(display: display, width: width, height: height, tenBit: options.tenBit,
                                         chroma444: options.chroma444, stillChroma444: options.stillChroma444,
                                         frameRate: options.frameRate, preferRawBGRA: options.preferRawBGRA,
                                         preferFollowWindowCapture: options.preferFollowWindowCapture)
            },
            makeInjector: { display, independent in RemoteEventInjector.live(display: display, independent: independent) },
            cursorLocation: { CGEvent(source: nil)?.location },
            cursorSignature: { RemoteSystemCursor.signature() },
            cursorImage: { RemoteSystemCursor.image() },
            clipboard: RemoteSystemClipboard(),
            shareBoard: RemoteSystemShareBoard.shared,
            dropTarget: { RemoteShareDropTarget.probe($0, pid: $1) },
            makeScreenController: { LiveRemoteScreenController() },
            isUnlockEnabled: { settings.isDesktopEnabled },
            wakeDisplay: { id in await RemoteDisplayWake.wake(display: id) },
            isScreenLocked: { RemoteScreenLock.isLocked() },
            menuBarHeight: { id in RemoteDesktopWindows.menuBarHeight(displayID: id) },
            systemShortcuts: { RemoteSystemHotKeys.current() },
            cornerScene: { id in await RemoteDesktopWindows.cornerScene(displayID: id) },
            placeWindow: { id, frame in await RemoteDesktopWindows.placed(id: id, at: frame) },
            openNativeTouch: liveNativeTouch,
            isAudioEnabled: { settings.isDesktopAudioEnabled },
            makeAudioSource: { display, windowAppOnly in
                ScreenCaptureAudioSource(displayID: display.id, windowID: windowAppOnly ? display.windowID : nil)
            },
            windowChromeState: { RemoteDesktopWindows.chromeState(id: $0) },
            toggleWindowFullScreen: { id in
                await Task.detached { RemoteDesktopWindows.toggleFullScreen(id: id) }.value
            },
            windowThumbnails: { await RemoteWindowThumbnail.capture($0, pixels: $1) },
            captureScreenshot: { target, shot in try await RemoteComputerUseCapture.capture(target, shot: shot) },
            secureInputActive: { RemoteSecureInput.isEnabled() },
            authPromptOnScreen: { RemoteAuthPromptDetector.current() != nil },
            consentPromptBounds: { RemoteConsentPromptDetector.current() },
            makeAgentInjector: { display in
                RemoteEventInjector.live(display: display, independent: false,
                                         numberBand: .computerUse)
            })
    }

    private static var liveNativeTouch: (@MainActor (String?, @escaping @Sendable () -> Void) async -> RemoteNativeTouchOpening)? {
        guard #available(macOS 27.3, *) else { return nil }
        return { password, onClosed in
            await RemoteScreenSharingTouch.open(user: NSUserName(), password: password, onClosed: onClosed)
        }
    }

    var supportsChroma444: Bool { makeStreamSource != nil }

    /// 紧急休眠时系统可能只报告找不到采集目标。保留原原因，按故障发生时被控 Mac 的热状态补充提示。
    @MainActor
    func captureFailureMessage(_ reason: String) -> String {
        guard thermalState() == .critical else { return reason }
        let hint = String(localized: "Mac 温度过高，系统可能会让显示器休眠。请保持通风，等 Mac 降温后重试。")
        return reason + "\n\n" + hint
    }

    @MainActor
    func buildSource(display: RemoteDesktopDisplay, width: Int, height: Int,
                     options: RemoteCaptureOptions) -> any RemoteDesktopFrameSource {
        if let makeStreamSource {
            return makeStreamSource(display, width, height, options)
        }
        return makeSource(display, width, height, options.tenBit)
    }

    /// 接着的显示器，主显示器在前。名字取系统给的（「内建视网膜显示器」、外接显示器的型号）。
    static func activeDisplays() -> [RemoteDesktopDisplaySummary] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let names = Dictionary(NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, String)? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            return (CGDirectDisplayID(number.uint32Value), screen.localizedName)
        }, uniquingKeysWith: { first, _ in first })
        let main = CGMainDisplayID()
        let extendedVirtual = RemoteExtendedVirtualDisplay.activeDisplayID
        return ids.prefix(Int(count)).compactMap { id in
            // 独立虚拟扩展屏由主控端「虚拟扩展屏」专用入口管理，不混在物理显示器列表里重复展示。
            guard id != extendedVirtual else { return nil }
            let bounds = CGDisplayBounds(id)
            return RemoteDesktopDisplaySummary(id: id, name: names[id] ?? String(localized: "显示器 \(String(id))"),
                                               width: bounds.width, height: bounds.height, isMain: id == main)
        }
        .sorted { $0.isMain && !$1.isMain }
    }

    /// 显示器的全局点坐标与原生像素尺寸。
    static func display(id: CGDirectDisplayID) -> RemoteDesktopDisplay? {
        let bounds = CGDisplayBounds(id)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let mode = CGDisplayCopyDisplayMode(id)
        let pixelWidth = mode?.pixelWidth ?? Int(bounds.width)
        let pixelHeight = mode?.pixelHeight ?? Int(bounds.height)
        return RemoteDesktopDisplay(id: id, bounds: bounds, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }
}

/// 系统里「控制这台 Mac」（键盘与鼠标）那一项授权，在不同版本的 macOS 上叫法和给法都不一样。
///
/// - macOS 26 及更早叫「辅助功能」，27.0–27.2 叫「设备控制和数据访问」：申请时系统弹框，列表里打开开关即可。
/// - 27.3 起叫「系统与 App 保护覆盖」：申请**不弹框**，只登记进「添加」菜单的「最近请求」（2026-12-24 实测，
///   27.3.1），要用户自己点「添加」、选「覆盖系统保护」。还能只授权部分 App，那样控制不了整台 Mac。
nonisolated enum SystemControlPermission: Equatable, Sendable {
    case accessibility, deviceControl, protectionOverride

    static let current = SystemControlPermission(version: ProcessInfo.processInfo.operatingSystemVersion)

    init(version: OperatingSystemVersion) {
        switch (version.majorVersion, version.minorVersion) {
        case (28..., _), (27, 3...): self = .protectionOverride
        case (27, _): self = .deviceControl
        default: self = .accessibility
        }
    }

    /// 申请之后系统会不会自己弹框带用户去设置。不会的话由 uTerm 打开设置页并给出步骤。
    var promptsOnRequest: Bool { self != .protectionOverride }

    /// 授权后正在跑的进程马上能用、也查得到。更早的系统查到的是进程里的旧值，要换一个新的远控进程来查。
    var takesEffectImmediately: Bool { self == .protectionOverride }

    /// 系统设置里那一页的名称（各语言照抄系统自己的译名）。
    var name: String {
        switch self {
        case .accessibility: String(localized: "辅助功能", comment: "系统权限名称")
        case .deviceControl: String(localized: "设备控制和数据访问", comment: "系统权限名称：macOS 27.0–27.2，照抄系统译名")
        case .protectionOverride: String(localized: "系统与 App 保护覆盖", comment: "系统权限名称：macOS 27.3 起，照抄系统译名")
        }
    }
}

/// 「控制这台 Mac」授权给到了哪一步。
nonisolated enum RemoteControlGrant: Equatable, Sendable {
    case none
    /// 27.3 起：只授权了部分 App，键鼠事件送不进去。
    case partial
    case full

    /// - Parameter allApps: 「能不能控制所有 App」（27.3 起才问得到，更早的系统为 nil）。
    ///
    /// 27.3 上 `canPost` 在已经跑着的进程里授权后仍是 false，`allApps` 即时准确；`anyApp`（`AXIsProcessTrusted`）
    /// 只授权了一个 App 也是 true，不能当完整授权。更早的系统只认 `canPost`。
    init(canPost: Bool, allApps: Bool?, anyApp: Bool) {
        if canPost || allApps == true {
            self = .full
        } else {
            self = allApps != nil && anyApp ? .partial : .none
        }
    }
}

/// 远程桌面要的两项系统授权：屏幕录制（看）与 PostEvent（控制，见 `SystemControlPermission`）。
///
/// - `CGPreflight…` 的结果**缓存在进程里**：用户在系统设置里打开开关后，本进程查到的仍是旧值。
///   27.3 起注入马上能用，只是这两个查询不变（2026-12-24 实测）；更早的系统我们自己测到过注入也要换新进程。
///   所以控制这一项 27.3 起改问 `AXIsProcessTrustedWithOptions`，屏幕录制靠重启远控进程来重读
///   （`RemoteHostAgentBridge.restartForPermissions`），都不行才提示重启 uTerm。
/// - `CGRequestPostEventAccess()` 一调用，系统自己就会往 TCC 写一条 `PostEvent = Denied`（相当于在
///   列表里登记一个关着的开关），这是正常行为。所以只在用户点「授权」时才调，不在启动时调。
/// - 这些查询每次都同步等 tccd，实测 15–38 ms、不缓存。所以只给 async 版本，在后台线程上跑，
///   免得有人在主线程上（尤其是视图的初值表达式里）直接读。`canPostEventsNow` 留给本来就不在主线程的调用方。
enum RemoteDesktopPermissions {
    static func screenCaptureGranted() async -> Bool {
        await Task.detached { CGPreflightScreenCaptureAccess() }.value
    }

    static func postEventsGranted() async -> Bool {
        await controlGrant() == .full
    }

    static func controlGrant() async -> RemoteControlGrant {
        await Task.detached { currentControlGrant() }.value
    }

    /// 同步查一次「现在能不能注入键鼠」。会等 tccd，别在主线程上调。
    nonisolated static func canPostEventsNow() -> Bool {
        currentControlGrant() == .full
    }

    nonisolated private static func currentControlGrant() -> RemoteControlGrant {
        if CGPreflightPostEventAccess() { return .full }
        var allApps: Bool?
        if #available(macOS 27.3, *) {
            allApps = AXIsProcessTrustedWithOptions(
                [kAXTrustedCheckOptionTargetBundleIdentifier: kAXTrustedCheckTargetAllApplications] as CFDictionary)
        }
        return RemoteControlGrant(canPost: false, allApps: allApps, anyApp: allApps == false && AXIsProcessTrusted())
    }

    /// 本进程此刻的两项授权。
    static func snapshot() async -> RemoteHostAgentPermissions {
        async let screen = screenCaptureGranted()
        async let control = controlGrant()
        let (screenCapture, grant) = await (screen, control)
        return RemoteHostAgentPermissions(screenCapture: screenCapture, postEvents: grant == .full,
                                          postEventsPartial: grant == .partial ? true : nil)
    }

    /// 弹系统授权框（第一次）或什么都不做（已经拒绝过，只能去设置里开）。返回当前进程内的结果。
    ///
    /// 两个 `CGRequest…` 都同步等 tccd 把系统授权框处理完才返回，放在主线程上整个 app 会卡住
    /// （授权引导点「授权」即卡死）。所以和 preflight 一样放到后台线程。
    @discardableResult
    static func requestScreenCapture() async -> Bool {
        await timedRequest("屏幕录制") { CGRequestScreenCaptureAccess() }
    }

    @discardableResult
    static func requestPostEvents() async -> Bool {
        await timedRequest("控制这台 Mac") { CGRequestPostEventAccess() }
    }

    private static func timedRequest(_ name: String, _ body: @escaping @Sendable () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        let granted = await Task.detached(operation: body).value
        let elapsed = ContinuousClock.now - start
        AppLogger.info("授权请求「\(name)」耗时 \(elapsed)，结果 \(granted)", category: "permissions")
        return granted
    }

    /// 没有控制授权时回给主控端的说明。用设置页与授权引导里的叫法，不写系统设置里的名称（主控端那台的叫法可能不同）。
    static var viewOnlyNote: String {
        String(localized: "Mac 未授予「键盘与鼠标」权限，仅可查看。在 Mac 的「设置 › 远程控制」中授权。")
    }

    static func openScreenCaptureSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    static func openAccessibilitySettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    private static func open(_ string: String) {
        guard let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }

    /// 重新启动 uTerm（授权在新进程里才生效）：先拉起一个新实例，再退出自己。
    static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            DispatchQueue.main.async {
                if let error {
                    AppLogger.info("重新启动 uTerm 失败：\(error.localizedDescription)", category: RemoteLog.category)
                    return
                }
                NSApp.terminate(nil)
            }
        }
    }
}

/// 被控端（别的设备看 / 控制这台 Mac）的授权去哪里查、向谁申请。
///
/// 远控进程在服务时（App 里的 `RemoteHostServer.agent` 不为 nil），远程桌面的采集与注入都在它那里做，授权也要按它算：
/// 屏幕录制 tccd 会归到 uTerm 名下，「辅助功能」（PostEvent）却只认远控进程自己的身份——系统设置里另有一项
/// 「uTerm 远程控制」要打开。所以这时问远控进程、由它申请；屏幕录制仍由 App 申请（记在 uTerm 名下，系统框由前台的
/// App 弹更自然）。没有远控进程时问本进程。
enum RemoteHostPermissionSource {
    /// 问一次远控进程最多等多久。它没回话（刚被重启、正在换版本）就按没问到算。
    static let agentReplyTimeout: Duration = .seconds(2)

    /// 被控端此刻的授权。远控进程刚重启、还没连上时隔一会儿再问；一直问不到（远控关着、版本太旧）就退回本进程的结果。
    static func current(agent: (any RemoteHostAgentLink)?,
                        retryDelay: Duration = .milliseconds(500), attempts: Int = 6,
                        replyTimeout: Duration = agentReplyTimeout,
                        local: () async -> RemoteHostAgentPermissions = localPermissions) async -> RemoteHostAgentPermissions {
        if let agent {
            for attempt in 0..<max(attempts, 1) {
                switch await ask(agent, .desktopPermissions, timeout: replyTimeout) {
                case .answered(let permissions):
                    return permissions
                case .unsupported:
                    AppLogger.notice("远控进程不认得授权查询（旧版本），改看 uTerm 本身的授权", category: RemoteLog.category)
                    return await local()
                case .unreachable:
                    if attempt + 1 < attempts { try? await Task.sleep(for: retryDelay) }
                }
            }
            AppLogger.notice("问不到远控进程的授权状态，改看 uTerm 本身的授权", category: RemoteLog.category)
        }
        return await local()
    }

    /// 申请「辅助功能」：有远控进程时由它申请（等系统授权框处理完才回）；问不到时退回本进程。
    static func requestPostEvents(agent: (any RemoteHostAgentLink)?,
                                  local: () async -> Void = { await RemoteDesktopPermissions.requestPostEvents() }) async {
        if let agent, let reply = await agent.send(.requestPostEvents), reply.ok { return }
        await local()
    }

    /// 本进程的授权（没有远控进程，或问不到它时）。
    static func localPermissions() async -> RemoteHostAgentPermissions {
        await RemoteDesktopPermissions.snapshot()
    }

    private enum Answer: Sendable {
        case answered(RemoteHostAgentPermissions)
        /// 回了话但解不开：远控进程是不认得这条命令的旧版本。
        case unsupported
        /// 没连着，或超时没回。
        case unreachable
    }

    /// `send` 在连接断掉时要等它自己的长超时（130 秒）才回，界面等不了这么久，这里另设一个短的。
    private static func ask(_ agent: any RemoteHostAgentLink, _ command: RemoteHostAgentCommand,
                            timeout: Duration) async -> Answer {
        let reply: RemoteHostAgentCommandReply? = await withCheckedContinuation { continuation in
            let once = RemoteOnce<RemoteHostAgentCommandReply?>(continuation)
            Task { once.resume(await agent.send(command)) }
            Task {
                try? await Task.sleep(for: timeout)
                once.resume(nil)
            }
        }
        guard let reply else { return .unreachable }
        guard reply.ok, let data = reply.data,
              let permissions = RemoteHostAgentJSON.decode(RemoteHostAgentPermissions.self, from: data) else {
            return .unsupported
        }
        return .answered(permissions)
    }
}

/// 设置页与授权引导共用：设置页拿它判断还缺哪些授权，引导拿它装锁屏接入。申请授权一律在授权引导里做
/// （`PermissionGuideModel`），不留第二套申请与重启逻辑。
///
/// 不在 `init` 里查：它是设置页的 `@State` 初值，SwiftUI 每次重建视图都会再跑一遍初值表达式，
/// 在那里等 tccd 会让设置窗口每次刷新都卡几十毫秒。由视图在 `.task` 里调 `refresh()`。
///
/// 查的是被控端的授权（`RemoteHostPermissionSource`）：远控进程在服务时问它，否则问本进程。
@MainActor
@Observable
final class RemoteDesktopPermissionState {
    private(set) var screenCapture = false
    private(set) var postEvents = false
    /// 锁屏接入授权插件（`uTermLockUnlock.bundle`）的安装与版本完整性状态。
    private(set) var lockUnlockState: RemoteLockUnlockInstallState = .notInstalled
    var lockUnlock: Bool { lockUnlockState == .installed }
    var lockUnlockNeedsAttention: Bool { lockUnlockState != .installed }
    private(set) var installingLockUnlock = false
    private(set) var uninstallingLockUnlock = false
    private(set) var lockUnlockError: String?
    /// 第一次查询回来之前不显示授权按钮，免得已授权的用户先看到一闪而过的「授权」。
    private(set) var isLoaded = false
    /// 存在尚未完成的远程桌面授权项（屏幕录制、辅助功能或锁屏接入插件）。
    func needsAttention(desktopEnabled: Bool) -> Bool {
        desktopEnabled && isLoaded && (!screenCapture || !postEvents || lockUnlockNeedsAttention)
    }
    /// 远控进程（没有时为 nil）。由视图在查询前交进来：`RemoteHostServer.agent` 在 App 启动后才接上。
    @ObservationIgnored var agent: (any RemoteHostAgentLink)?
    /// 切回前台和点按钮都会触发查询，可能叠在一起；只认最后一次发起的结果。
    @ObservationIgnored private var generation = 0

    func refresh() async {
        generation += 1
        let current = generation
        let permissions = await RemoteHostPermissionSource.current(agent: agent)
        let pluginState = await RemoteLockUnlockClient.shared.installState()
        guard current == generation else { return }
        // 值没变就不写：`@Observable` 对同值赋值也会通知，整页会白白重算。
        if screenCapture != permissions.screenCapture { screenCapture = permissions.screenCapture }
        if postEvents != permissions.postEvents { postEvents = permissions.postEvents }
        if lockUnlockState != pluginState { lockUnlockState = pluginState }
        if pluginState == .installed { lockUnlockError = nil }
        if !isLoaded { isLoaded = true }
    }

    /// 只查锁屏接入（授权引导用：另两项由引导自己查）。
    func refreshLockUnlock() async {
        let state = await RemoteLockUnlockClient.shared.installState()
        if lockUnlockState != state { lockUnlockState = state }
        if state == .installed { lockUnlockError = nil }
    }

    func requestLockUnlock() {
        guard !installingLockUnlock, !uninstallingLockUnlock else { return }
        installingLockUnlock = true
        lockUnlockError = nil
        Task {
            let (ok, err) = await RemoteLockUnlockClient.shared.install()
            installingLockUnlock = false
            if !ok { lockUnlockError = err }
            await refresh()
            NotificationCenter.default.post(name: .remoteLockUnlockStateDidChange, object: nil)
        }
    }

    func uninstallLockUnlock() {
        guard !installingLockUnlock, !uninstallingLockUnlock else { return }
        uninstallingLockUnlock = true
        lockUnlockError = nil
        Task {
            let (ok, err) = await RemoteLockUnlockClient.shared.uninstall()
            uninstallingLockUnlock = false
            if !ok { lockUnlockError = err }
            await refresh()
            NotificationCenter.default.post(name: .remoteLockUnlockStateDidChange, object: nil)
        }
    }
}

nonisolated extension Notification.Name {
    static let remoteLockUnlockStateDidChange = Notification.Name("com.uozi.uTerm.remoteLockUnlockStateDidChange")
}
