import AppKit
import Carbon.HIToolbox
@preconcurrency import CoreFoundation
import CoreGraphics
import Foundation
import os

/// 帘幕模式：手机或另一台 Mac 远程控制这台 Mac 时，在物理屏上铺一层全屏暗色遮罩（「×× 正在远程控制这台 Mac · 点击屏幕或按任意键以解锁」），
/// 并暂停本机物理键鼠与本机扬声器，使走到 Mac 跟前的人既看不到桌面、也不会打断远端操作。
///
/// 远端画面不受影响：
/// - 整屏采集与 Computer Use 在 `SCContentFilter(display:excludingWindows:)` 里排除这些幕帘窗口；单窗口采集天然不含它们。
/// - 幕帘窗口设 `ignoresMouseEvents = true`，远端注入的事件（带 `RemoteInjectedEvent.userDataTag`）由事件钩子放行后直接穿透到底层 App。
///
/// 走到 Mac 跟前的人点一下鼠标或按任意键：
/// - 物理事件先被事件钩子吞掉（不碰底层 App），立即调用 `SACLockScreenImmediate()` 锁屏，等系统真正进入锁屏后再撤掉幕帘，
///   全程零桌面闪露，眼前直接是系统原生 Touch ID / 密码解锁界面。
///
/// UI 与状态在主线程维护；本机输入拦截运行在专用 `.userInteractive` 后台线程的 RunLoop 上，
/// `excludedWindowIDs` 线程安全，供采集线程随时读取。
@MainActor
final class RemoteCurtain {
    static let shared = RemoteCurtain()

    /// 幕帘窗口列表变化（开启、关闭、显示器热插拔重建）时发出，供正在运行的整屏 `SCStream` 实时刷新 `excludingWindows`。
    nonisolated static let windowsDidChangeNotification = Notification.Name("com.uozi.uTerm.RemoteCurtain.windowsDidChange")

    private nonisolated static let excludedIDsLock = OSAllocatedUnfairLock<Set<UInt32>>(initialState: [])
    private nonisolated static let blockingLocalInputLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// 当前挂在物理屏上的所有幕帘窗口编号（供 ScreenCaptureKit 排除）。
    nonisolated static var excludedWindowIDs: Set<UInt32> {
        excludedIDsLock.withLock { $0 }
    }

    private nonisolated static let coveredDisplaysLock = OSAllocatedUnfairLock<Set<CGDirectDisplayID>>(initialState: [])

    /// 这块屏上此刻盖着幕帘窗口。没盖时远端的触摸能直接落到 App 上；触摸不经过本机输入拦截，不会被当成本机的点击。
    nonisolated static func covers(_ display: CGDirectDisplayID) -> Bool {
        coveredDisplaysLock.withLock { $0.contains(display) }
    }

    /// 当前是否处于隐私幕帘本机输入拦截期（供同进程跨屏键鼠注入器直接短路拦截并响应点击/按键解除幕帘）。
    nonisolated static var isBlockingLocalInput: Bool {
        blockingLocalInputLock.withLock { $0 }
    }

    /// 供同进程跨屏键鼠注入器在幕帘期间收到点击或按键时请求锁屏并解除幕帘。
    nonisolated static func requestLocalUnlock() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                RemoteCurtain.shared.handleLocalUnlockTrigger()
            }
        }
    }

    /// 收到一个 HID 事件时幕帘该怎么处理（纯规则，便于单测）。
    nonisolated enum InputDecision: Equatable, Sendable {
        /// 远端注入的事件或非本机硬件事件：原样放行。
        case passThrough
        /// 本机物理移动/滚轮/抬起/修饰键：静默吞掉，不打断远控。
        case swallow
        /// 本机物理点击或按键（或安全输入态下的明显物理鼠标移动/滚轮）：吞掉事件，并立即锁屏走正常系统解锁。
        case triggerLocalUnlock
    }

    nonisolated static func classifyInput(
        type: CGEventType,
        userData: Int64,
        sourceStateID: Int64,
        secureInputActive: Bool = false,
        significantMotion: Bool = false
    ) -> InputDecision {
        if userData == RemoteInjectedEvent.userDataTag { return .passThrough }
        guard sourceStateID == Int64(CGEventSourceStateID.hidSystemState.rawValue) else { return .passThrough }
        switch type {
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return .triggerLocalUnlock
        case .scrollWheel:
            return secureInputActive ? .triggerLocalUnlock : .swallow
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return (secureInputActive && significantMotion) ? .triggerLocalUnlock : .swallow
        default:
            return .swallow
        }
    }

    /// 纯规则：一块显示器是不是 uTerm 自己建的无头屏 / 窗口舞台屏（虚拟屏没有物理屏幕，不铺幕帘）。
    nonisolated static func isVirtualDisplay(vendor: UInt32, model: UInt32) -> Bool {
        vendor == RemoteHeadlessDisplay.virtualVendor
            && (model == RemoteHeadlessDisplay.virtualModel || model == RemoteWindowStage.model)
    }

    /// 纯规则：给定在线显示器集合，判断 `displayID` 所属的镜像组内是否包含任意非虚拟物理显示器。
    /// 虚拟屏与物理屏镜像且虚拟屏为主屏时，`NSScreen.screens` 只报告虚拟屏 ID，此时仍必须铺幕帘以遮住镜像的物理屏。
    nonisolated static func mirrorGroupContainsPhysicalDisplay(
        displayID: CGDirectDisplayID,
        onlineDisplays: [(id: CGDirectDisplayID, isVirtual: Bool, mirrors: CGDirectDisplayID)]
    ) -> Bool {
        var mirrorsByID: [CGDirectDisplayID: CGDirectDisplayID] = [:]
        var virtualByID: [CGDirectDisplayID: Bool] = [:]
        for display in onlineDisplays {
            mirrorsByID[display.id] = display.mirrors
            virtualByID[display.id] = display.isVirtual
        }
        func rootMaster(of id: CGDirectDisplayID) -> CGDirectDisplayID {
            var current = id
            var visited: Set<CGDirectDisplayID> = [id]
            while let master = mirrorsByID[current], master != kCGNullDirectDisplay, !visited.contains(master) {
                visited.insert(master)
                current = master
            }
            return current
        }
        let targetRoot = rootMaster(of: displayID)
        var foundInGroup = false
        for display in onlineDisplays where rootMaster(of: display.id) == targetRoot {
            foundInGroup = true
            if !display.isVirtual { return true }
        }
        if !foundInGroup {
            return !(virtualByID[displayID] ?? false)
        }
        return false
    }

    private struct PanelEntry {
        let panel: NSPanel
        var controllerName: String?
    }

    /// 供专用后台事件钩子线程与 C 回调共享的轻量上下文。
    private nonisolated final class TapContext: @unchecked Sendable {
        struct State: @unchecked Sendable {
            var tap: CFMachPort?
            var runLoop: CFRunLoop?
            var stopped = false
        }

        struct SecureMotionState: Sendable {
            var accumulated: Double = 0
            var lastNanos: UInt64 = 0
        }

        let lock = OSAllocatedUnfairLock<State>(initialState: State())
        private let motionLock = OSAllocatedUnfairLock<SecureMotionState>(initialState: SecureMotionState())
        let readySemaphore = DispatchSemaphore(value: 0)
        let exitSemaphore = DispatchSemaphore(value: 0)
        let createdFlag = OSAllocatedUnfairLock<Bool>(initialState: false)

        func recordSecureMotion(delta: Double, now: UInt64, windowNanos: UInt64, threshold: Double) -> Bool {
            motionLock.withLock { state in
                if state.lastNanos == 0 || now &- state.lastNanos > windowNanos {
                    state.accumulated = delta
                } else {
                    state.accumulated += delta
                }
                state.lastNanos = now
                return state.accumulated >= threshold
            }
        }

        func resetSecureMotion() {
            motionLock.withLock { state in
                state.accumulated = 0
                state.lastNanos = 0
            }
        }
    }

    private nonisolated static let secureMoveUnlockThreshold: Double = 24
    private nonisolated static let secureMoveWindowNanos: UInt64 = 1_500_000_000

    private(set) var isActive = false
    /// 本机物理点击或按键要求解除幕帘时回调（调用方结束远控流并保持锁屏）。
    var onLocalRelease: (() -> Void)?

    private var controllerName: String?
    private var panels: [CGDirectDisplayID: PanelEntry] = [:]
    private var tapContext: TapContext?
    private var screenObserver: NSObjectProtocol?
    private var pendingLockTeardown: Task<Void, Never>?
    private var followUpNotifyTask: Task<Void, Never>?
    private var localReleaseTriggered = false

    @discardableResult
    func enable(controllerName: String? = nil) -> Bool {
        pendingLockTeardown?.cancel()
        pendingLockTeardown = nil
        localReleaseTriggered = false
        if isActive {
            if tapContext == nil, !startInputBlock() {
                isActive = false
                teardownImmediately()
                return false
            }
            self.controllerName = controllerName
            refreshPanels()
            return true
        }
        // 必须先成功建立本机输入拦截，失败时绝不铺穿透遮罩、不解绑光标也不静音。
        guard startInputBlock() else {
            if !panels.isEmpty || screenObserver != nil {
                teardownImmediately()
            }
            isActive = false
            return false
        }
        self.controllerName = controllerName
        isActive = true
        installScreenObservers()
        refreshPanels()
        CGAssociateMouseAndMouseCursorPosition(0)
        // 屏幕盖上幕帘后，Mac 本机扬声器不再出声（传到远端的声音不受影响）。
        RemoteCurtainMute.shared.engage()
        AppLogger.info("远程桌面：帘幕已开启", category: RemoteLog.category)
        return true
    }

    /// 立即撤掉幕帘（如主控端手动点了「关闭帘幕」，或在解锁失败时恢复原状）。
    func disable() {
        pendingLockTeardown?.cancel()
        pendingLockTeardown = nil
        localReleaseTriggered = false
        guard isActive || !panels.isEmpty || tapContext != nil || screenObserver != nil else { return }
        isActive = false
        teardownImmediately()
        AppLogger.info("远程桌面：帘幕已关闭", category: RemoteLog.category)
    }

    /// 收到外部 `com.apple.screenIsLocked`（例如本机按实体 Touch ID 锁屏键）时立刻安全撤掉残留幕帘。
    func teardownIfAlreadyLocked() {
        guard RemoteScreenLock.isLocked() else { return }
        pendingLockTeardown?.cancel()
        pendingLockTeardown = nil
        localReleaseTriggered = false
        guard isActive || !panels.isEmpty || tapContext != nil || screenObserver != nil else { return }
        isActive = false
        teardownImmediately()
        AppLogger.info("远程桌面：系统已锁屏，撤掉残留帘幕", category: RemoteLog.category)
    }

    /// 先锁屏，等系统真正进入锁屏界面后再撤幕帘，确保物理屏零桌面闪露。
    /// 若在超时内仍未锁住，绝不撤幕帘裸露桌面，记错误日志并保留遮罩直到系统锁屏或显式 `disable()`。
    func lockAndDisable(lockScreen: @escaping @MainActor () -> Void = { RemoteScreenLock.lock() },
                        isLocked: @escaping @Sendable () -> Bool = { RemoteScreenLock.isLocked() },
                        timeout: Duration = .seconds(5),
                        retryInterval: Duration = .milliseconds(1500),
                        maxLockAttempts: Int = 3,
                        settleDelay: Duration = .milliseconds(100)) {
        isActive = false
        localReleaseTriggered = false
        let maxAttempts = max(1, maxLockAttempts)
        lockScreen()
        guard !panels.isEmpty || tapContext != nil || screenObserver != nil else { return }
        pendingLockTeardown?.cancel()
        pendingLockTeardown = Task { [weak self] in
            let clock = ContinuousClock()
            let started = clock.now
            let deadline = started + timeout
            var attempts = 1
            var nextRetry = started + retryInterval
            while !Task.isCancelled && !isLocked() && clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(25))
                guard !Task.isCancelled, let self, !self.isActive else { return }
                if !isLocked(), attempts < maxAttempts, clock.now >= nextRetry {
                    attempts += 1
                    AppLogger.notice("远程桌面：锁屏尚未生效，第 \(attempts) 次重试锁屏", category: RemoteLog.category)
                    lockScreen()
                    nextRetry = clock.now + retryInterval
                }
            }
            guard !Task.isCancelled, let self, !self.isActive else { return }
            guard isLocked() else {
                AppLogger.error("远程桌面：锁屏在超时内未生效（已尝试 \(attempts) 次），保持帘幕遮罩以防桌面裸露",
                                category: RemoteLog.category)
                self.pendingLockTeardown = nil
                return
            }
            // 一旦确认进入锁屏，立刻停止事件拦截并恢复光标关联，放行本机人紧接着盲输的密码首字符。
            self.stopInputBlock()
            CGAssociateMouseAndMouseCursorPosition(1)
            // 等待 loginwindow 在所有物理屏（含外接副屏）完成锁屏帧合成后再撤掉幕帘面板，杜绝副屏闪露。
            if settleDelay > .zero {
                try? await Task.sleep(for: settleDelay)
            }
            guard !Task.isCancelled, !self.isActive else { return }
            self.followUpNotifyTask?.cancel()
            self.followUpNotifyTask = nil
            self.removeScreenObservers()
            self.closeAllPanels()
            RemoteCurtainMute.shared.release()
            self.pendingLockTeardown = nil
            AppLogger.info("远程桌面：已锁屏并撤掉帘幕", category: RemoteLog.category)
        }
    }

    private func teardownImmediately() {
        followUpNotifyTask?.cancel()
        followUpNotifyTask = nil
        removeScreenObservers()
        stopInputBlock()
        CGAssociateMouseAndMouseCursorPosition(1)
        closeAllPanels()
        RemoteCurtainMute.shared.release()
    }

    // MARK: - 幕帘窗口

    private func installScreenObservers() {
        CGDisplayRegisterReconfigurationCallback(Self.reconfigured, nil)
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.reapplyAfterReconfigure() }
            }
        }
    }

    private func removeScreenObservers() {
        CGDisplayRemoveReconfigurationCallback(Self.reconfigured, nil)
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
    }

    private static func onlineDisplaySnapshot() -> [(id: CGDirectDisplayID, isVirtual: Bool, mirrors: CGDirectDisplayID)] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { id in
            let isVirtual = isVirtualDisplay(vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id))
            let mirrors = CGDisplayMirrorsDisplay(id)
            return (id: id, isVirtual: isVirtual, mirrors: mirrors)
        }
    }

    private func refreshPanels() {
        let onlineDisplays = Self.onlineDisplaySnapshot()
        var activeIDs: Set<CGDirectDisplayID> = []
        for screen in NSScreen.screens {
            guard let displayID = Self.displayID(of: screen) else { continue }
            let isVirtual = Self.isVirtualDisplay(vendor: CGDisplayVendorNumber(displayID),
                                                  model: CGDisplayModelNumber(displayID))
            let needsCurtain = !isVirtual || Self.mirrorGroupContainsPhysicalDisplay(
                displayID: displayID,
                onlineDisplays: onlineDisplays
            )
            guard needsCurtain else { continue }
            activeIDs.insert(displayID)
            let panel: NSPanel
            if var existing = panels[displayID] {
                panel = existing.panel
                if existing.controllerName != controllerName || panel.contentView == nil {
                    panel.contentView = RemoteCurtainOverlayView(controllerName: controllerName)
                    existing.controllerName = controllerName
                    panels[displayID] = existing
                }
            } else {
                let created = Self.makePanel(frame: screen.frame)
                created.contentView = RemoteCurtainOverlayView(controllerName: controllerName)
                panel = created
                panels[displayID] = PanelEntry(panel: created, controllerName: controllerName)
            }
            panel.setFrame(screen.frame, display: true)
            panel.ignoresMouseEvents = true
            panel.orderFrontRegardless()
        }
        for (id, entry) in panels where !activeIDs.contains(id) {
            entry.panel.orderOut(nil)
            entry.panel.close()
            panels.removeValue(forKey: id)
        }
        publishExcludedWindowIDs()
        // 新窗口注册到 WindowServer 与 ScreenCaptureKit 列表可能有 1–2 帧延迟，补推一次确保整屏流及时刷新 filter。
        followUpNotifyTask?.cancel()
        followUpNotifyTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, let self, !self.panels.isEmpty else { return }
            self.publishExcludedWindowIDs()
        }
    }

    private func closeAllPanels() {
        guard !panels.isEmpty else {
            publishExcludedWindowIDs()
            return
        }
        for entry in panels.values {
            entry.panel.orderOut(nil)
            entry.panel.close()
        }
        panels.removeAll()
        publishExcludedWindowIDs()
    }

    private func publishExcludedWindowIDs() {
        let ids = Set(panels.values.compactMap { entry -> UInt32? in
            let num = entry.panel.windowNumber
            return num > 0 ? UInt32(num) : nil
        })
        Self.excludedIDsLock.withLock { $0 = ids }
        let displays = Set(panels.keys)
        Self.coveredDisplaysLock.withLock { $0 = displays }
        NotificationCenter.default.post(name: Self.windowsDidChangeNotification, object: nil)
    }

    private static func makePanel(frame: NSRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = true
        panel.backgroundColor = NSColor(srgbRed: 0.05, green: 0.055, blue: 0.065, alpha: 1.0)
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        return panel
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// 显示器热插拔 / 分辨率变化 / 镜像切换后重建或调整幕帘窗口，确保每块物理屏都被完整盖住。
    fileprivate func reapplyAfterReconfigure() {
        guard isActive || !panels.isEmpty else { return }
        refreshPanels()
    }

    private nonisolated static let reconfigured: CGDisplayReconfigurationCallBack = { _, flags, _ in
        guard !flags.contains(.beginConfigurationFlag) else { return }
        let relevant: CGDisplayChangeSummaryFlags = [
            .setModeFlag, .addFlag, .removeFlag, .mirrorFlag, .unMirrorFlag,
            .movedFlag, .setMainFlag, .enabledFlag, .disabledFlag, .desktopShapeChangedFlag
        ]
        guard !flags.intersection(relevant).isEmpty else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { RemoteCurtain.shared.reapplyAfterReconfigure() } }
    }

    // MARK: - 本机输入拦截（专用高优先级线程 RunLoop + 点击/按键走系统正常解锁）

    private func startInputBlock() -> Bool {
        if tapContext != nil {
            Self.blockingLocalInputLock.withLock { $0 = true }
            return true
        }
        let context = TapContext()
        Self.spawnTapThread(context: context)
        context.readySemaphore.wait()
        guard context.createdFlag.withLock({ $0 }) else {
            context.exitSemaphore.wait()
            AppLogger.notice("远程桌面：本机输入暂停未能建立（没有「辅助功能」授权？）", category: RemoteLog.category)
            return false
        }
        tapContext = context
        Self.blockingLocalInputLock.withLock { $0 = true }
        return true
    }

    private nonisolated static func spawnTapThread(context: TapContext) {
        let thread = Thread {
            defer { context.exitSemaphore.signal() }
            let mask: CGEventMask =
                (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
                | (1 << CGEventType.flagsChanged.rawValue)
                | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue)
                | (1 << CGEventType.rightMouseDown.rawValue) | (1 << CGEventType.rightMouseUp.rawValue)
                | (1 << CGEventType.otherMouseDown.rawValue) | (1 << CGEventType.otherMouseUp.rawValue)
                | (1 << CGEventType.mouseMoved.rawValue)
                | (1 << CGEventType.leftMouseDragged.rawValue) | (1 << CGEventType.rightMouseDragged.rawValue)
                | (1 << CGEventType.otherMouseDragged.rawValue)
                | (1 << CGEventType.scrollWheel.rawValue)
            let userInfo = Unmanaged.passRetained(context).toOpaque()
            guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
                                              options: .defaultTap, eventsOfInterest: mask,
                                              callback: Self.tapCallback, userInfo: userInfo) else {
                Unmanaged<TapContext>.fromOpaque(userInfo).release()
                context.createdFlag.withLock { $0 = false }
                context.readySemaphore.signal()
                return
            }
            guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
                CFMachPortInvalidate(tap)
                Unmanaged<TapContext>.fromOpaque(userInfo).release()
                context.createdFlag.withLock { $0 = false }
                context.readySemaphore.signal()
                return
            }
            let runLoop = CFRunLoopGetCurrent()
            let alreadyStopped = context.lock.withLock { state -> Bool in
                if state.stopped { return true }
                state.tap = tap
                state.runLoop = runLoop
                return false
            }
            if alreadyStopped {
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
                Unmanaged<TapContext>.fromOpaque(userInfo).release()
                context.createdFlag.withLock { $0 = false }
                context.readySemaphore.signal()
                return
            }
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            context.createdFlag.withLock { $0 = true }
            context.readySemaphore.signal()

            while !context.lock.withLock({ $0.stopped }) {
                CFRunLoopRunInMode(.defaultMode, 1.0, false)
            }

            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFMachPortInvalidate(tap)
            context.lock.withLock { state in
                state.tap = nil
                state.runLoop = nil
            }
            Unmanaged<TapContext>.fromOpaque(userInfo).release()
        }
        thread.name = "com.uozi.uTerm.RemoteCurtain.inputTap"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func stopInputBlock() {
        Self.blockingLocalInputLock.withLock { $0 = false }
        guard let context = tapContext else { return }
        tapContext = nil
        Self.stopTapThread(context: context)
    }

    private nonisolated static func stopTapThread(context: TapContext) {
        let snapshot = context.lock.withLock { state -> TapContext.State in
            state.stopped = true
            return state
        }
        if let tap = snapshot.tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoop = snapshot.runLoop {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
            CFRunLoopStop(runLoop)
            CFRunLoopWakeUp(runLoop)
        }
        context.exitSemaphore.wait()
    }

    private nonisolated static let tapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        let context = userInfo.map { Unmanaged<TapContext>.fromOpaque($0).takeUnretainedValue() }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let snapshot = context?.lock.withLock { $0 }
            if let snapshot, !snapshot.stopped, let tap = snapshot.tap {
                CGEvent.tapEnable(tap: tap, enable: true)
                let reason = type == .tapDisabledByTimeout ? "处理超时" : "安全输入等用户输入"
                AppLogger.notice("远程桌面：帘幕的本机输入拦截被系统停了（\(reason)），已在回调内同步重开", category: RemoteLog.category)
            }
            return Unmanaged.passUnretained(event)
        }
        let userData = event.getIntegerValueField(.eventSourceUserData)
        let sourceStateID = event.getIntegerValueField(.eventSourceStateID)
        var secureInputActive = false
        var significantMotion = false
        // 安全输入态（如密码框 / sudo）下非 root tap 收不到物理按键，改由本机物理鼠标明显移动/滚动兜底交回控制权；
        // 远端注入事件带 userDataTag，直接短路跳过安全输入查询。
        if userData != RemoteInjectedEvent.userDataTag,
           sourceStateID == Int64(CGEventSourceStateID.hidSystemState.rawValue),
           type == .scrollWheel || type == .mouseMoved || type == .leftMouseDragged
               || type == .rightMouseDragged || type == .otherMouseDragged {
            secureInputActive = IsSecureEventInputEnabled()
            if secureInputActive {
                if type != .scrollWheel, let context {
                    let dx = event.getDoubleValueField(.mouseEventDeltaX)
                    let dy = event.getDoubleValueField(.mouseEventDeltaY)
                    let delta = hypot(dx, dy)
                    if delta > 0 {
                        significantMotion = context.recordSecureMotion(
                            delta: delta,
                            now: DispatchTime.now().uptimeNanoseconds,
                            windowNanos: RemoteCurtain.secureMoveWindowNanos,
                            threshold: RemoteCurtain.secureMoveUnlockThreshold
                        )
                    }
                }
            } else {
                context?.resetSecureMotion()
            }
        }
        let decision = classifyInput(
            type: type,
            userData: userData,
            sourceStateID: sourceStateID,
            secureInputActive: secureInputActive,
            significantMotion: significantMotion
        )
        switch decision {
        case .passThrough:
            return Unmanaged.passUnretained(event)
        case .swallow:
            return nil
        case .triggerLocalUnlock:
            context?.resetSecureMotion()
            DispatchQueue.main.async { MainActor.assumeIsolated { RemoteCurtain.shared.handleLocalUnlockTrigger() } }
            return nil
        }
    }

    /// 走到 Mac 跟前的人点了鼠标或按了任意键：立刻锁屏（零闪露），并通知连接结束远控进入正常系统解锁。
    fileprivate func handleLocalUnlockTrigger() {
        if isActive {
            guard !localReleaseTriggered else { return }
            localReleaseTriggered = true
            AppLogger.info("远程桌面：本机点击或按键解除帘幕，立即锁屏并交回正常解锁", category: RemoteLog.category)
            // 先发起锁屏与延迟撤幕帘，再通知远控端断开，确保任何一帧都不露桌面。
            lockAndDisable()
            onLocalRelease?()
            return
        }
        // 若此前锁屏超时仍保底盖着幕帘且已无在途锁屏轮询，本机再次触发输入时重试锁屏。
        if (!panels.isEmpty || tapContext != nil), pendingLockTeardown == nil {
            AppLogger.notice("远程桌面：帘幕保底期间再次收到本机输入，重试锁屏", category: RemoteLog.category)
            lockAndDisable()
        }
    }
}

/// 物理屏幕帘 UI：深色隐私遮罩 + 居中锁图标与状态提示（参考 ChatGPT Computer Use 锁屏幕帘）。
private final class RemoteCurtainOverlayView: NSView {
    init(controllerName: String?) {
        super.init(frame: .zero)
        func label(_ text: String, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: size, weight: weight)
            label.textColor = .white.withAlphaComponent(alpha)
            label.alignment = .center
            label.isSelectable = false
            return label
        }
        func symbol(_ name: String, size: CGFloat, alpha: CGFloat) -> NSImageView {
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: .medium))
            let view = NSImageView(image: image ?? NSImage())
            view.contentTintColor = .white.withAlphaComponent(alpha)
            return view
        }
        func capsule(_ content: NSView, radius: CGFloat, fill: CGFloat, stroke: CGFloat) -> NSView {
            let box = NSView()
            box.wantsLayer = true
            box.layer?.backgroundColor = NSColor.white.withAlphaComponent(fill).cgColor
            box.layer?.borderColor = NSColor.white.withAlphaComponent(stroke).cgColor
            box.layer?.borderWidth = 1
            box.layer?.cornerRadius = radius
            content.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(content)
            NSLayoutConstraint.activate([content.centerXAnchor.constraint(equalTo: box.centerXAnchor), content.centerYAnchor.constraint(equalTo: box.centerYAnchor)])
            return box
        }
        let title = if let controllerName, !controllerName.isEmpty {
            String(localized: "\(controllerName) 正在远程控制这台 Mac")
        } else {
            String(localized: "uTerm 正在远程控制这台 Mac")
        }
        let lock = capsule(symbol("lock.fill", size: 26, alpha: 0.92), radius: 34, fill: 0.08, stroke: 0.14).pinned(width: 68, height: 68)
        let hint = NSStackView(views: [symbol("hand.tap.fill", size: 13, alpha: 0.88), label(String(localized: "点击屏幕或按任意键以解锁"), size: 14, weight: .medium, alpha: 0.88)])
        hint.spacing = 8
        let pill = capsule(hint, radius: 19, fill: 0.10, stroke: 0.18).pinned(height: 38)
        pill.widthAnchor.constraint(equalTo: hint.widthAnchor, constant: 40).isActive = true
        let texts = NSStackView(views: [label(title, size: 22, weight: .semibold, alpha: 0.95), label(String(localized: "画面已隐藏以保护隐私"), size: 14, weight: .regular, alpha: 0.6)])
        texts.orientation = .vertical
        texts.spacing = 8
        let stack = NSStackView(views: [lock, texts, pill])
        stack.orientation = .vertical
        stack.spacing = 24
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -80)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.05, green: 0.055, blue: 0.065, alpha: 1).setFill()
        bounds.fill()
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        NSGradient(starting: .white.withAlphaComponent(0.06), ending: .white.withAlphaComponent(0))?
            .draw(fromCenter: center, radius: 20, toCenter: center, radius: 420, options: .drawsBeforeStartingLocation)
    }
}
