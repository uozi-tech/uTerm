import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// 融合模式被控端窗口拓扑监控协议（便于测试替换）。
@MainActor
protocol RemoteDesktopWindowTopologyMonitoring: AnyObject {
    func start()
    func stop()
}

/// 融合模式被控端窗口拓扑实时监控器：
/// - 监听 `NSWorkspace`（App 启动 / 退出 / 激活 / 隐藏 / 取消隐藏）；
/// - 对已运行的前台/活跃 GUI App 挂载 `AXObserver`（新建窗口 / 销毁 / 最小化 / 恢复 / 标题与尺寸变化）；
/// - 辅以 750 ms 轻量 `CGWindowList` diff（仅订阅期间运行，无订阅零开销），确保无辅助功能授权或 AX 漏报时同样一致；
/// - 仅在拓扑真实变化（新建 / 关闭 / 最小化 / 标题或尺寸变化 ≥ 2pt / App 退出）时发增量更新，图标按 App 去重随新 App 带一次。
@MainActor
final class RemoteDesktopWindowTopologyMonitor: RemoteDesktopWindowTopologyMonitoring {
    private let onUpdate: @MainActor (RemoteDesktopWindowTopologyUpdate) -> Void
    private let includeIcons: Bool
    private var running = false
    private var pollTimer: Timer?
    private var debounceWork: DispatchWorkItem?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var axObservers: [pid_t: AXObserver] = [:]
    private var lastWindows: [RemoteDesktopWindowSummary] = []
    private var hasEmittedInitial = false
    private var pendingTerminatedPIDs: Set<Int32> = []
    private var pendingTerminatedBundleIDs: Set<String> = []
    private var sentIconApps: Set<String> = []
    private let maxAXObservers = 24
    /// 取快照在后台做（里面对最小化的窗口逐个查辅助功能，卡住的 App 会拖住调用的线程）：一次只做一个，
    /// 做的时候又要了就记下，做完再来一次。
    private var snapshotInFlight = false
    private var snapshotRequested: (pending: Bool, force: Bool) = (false, false)
    /// 每次 `stop` +1：停了之后才回来的快照丢掉。
    private var runGeneration: UInt64 = 0

    init(includeIcons: Bool, onUpdate: @escaping @MainActor (RemoteDesktopWindowTopologyUpdate) -> Void) {
        self.includeIcons = includeIcons
        self.onUpdate = onUpdate
    }

    func start() {
        guard !running else { return }
        running = true
        installWorkspaceObservers()
        syncAXObservers()
        emitDiffNow(force: true)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.emitDiffNow(force: false)
            }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        runGeneration &+= 1
        snapshotInFlight = false
        snapshotRequested = (false, false)
        pollTimer?.invalidate()
        pollTimer = nil
        debounceWork?.cancel()
        debounceWork = nil
        let ws = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { ws.removeObserver(obs) }
        workspaceObservers.removeAll()
        removeAllAXObservers()
        lastWindows.removeAll()
        hasEmittedInitial = false
        pendingTerminatedPIDs.removeAll()
        pendingTerminatedBundleIDs.removeAll()
        sentIconApps.removeAll()
    }

    // MARK: - NSWorkspace

    private func installWorkspaceObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        let refreshNames: [NSNotification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
        ]
        for name in refreshNames {
            workspaceObservers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let pid = app?.processIdentifier
                MainActor.assumeIsolated {
                    if let pid, pid > 0 { self?.attachAXObserverIfNeeded(pid: pid) }
                    self?.scheduleDebouncedDiff()
                }
            })
        }
        workspaceObservers.append(ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                 object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            let bundleID = app?.bundleIdentifier
            MainActor.assumeIsolated {
                guard let self else { return }
                if let pid, pid > 0 {
                    self.removeAXObserver(pid: pid)
                    self.pendingTerminatedPIDs.insert(pid)
                }
                if let bundleID, !bundleID.isEmpty {
                    self.pendingTerminatedBundleIDs.insert(bundleID)
                }
                self.emitDiffNow(force: true)
            }
        })
    }

    // MARK: - AXObserver

    private static let axNotifications: [CFString] = [
        kAXWindowCreatedNotification as CFString,
        kAXUIElementDestroyedNotification as CFString,
        kAXWindowMiniaturizedNotification as CFString,
        kAXWindowDeminiaturizedNotification as CFString,
        kAXTitleChangedNotification as CFString,
        kAXWindowResizedNotification as CFString,
        kAXFocusedWindowChangedNotification as CFString,
    ]

    private static let axCallback: AXObserverCallback = { _, _, _, refcon in
        guard let refcon else { return }
        let monitor = Unmanaged<RemoteDesktopWindowTopologyMonitor>.fromOpaque(refcon).takeUnretainedValue()
        DispatchQueue.main.async {
            MainActor.assumeIsolated { monitor.scheduleDebouncedDiff() }
        }
    }

    private func syncAXObservers() {
        guard AXIsProcessTrusted() else { return }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            let pid = app.processIdentifier
            guard pid > 0, pid != selfPID else { continue }
            attachAXObserverIfNeeded(pid: pid)
            if axObservers.count >= maxAXObservers { break }
        }
    }

    private func attachAXObserverIfNeeded(pid: pid_t) {
        guard running, AXIsProcessTrusted(), axObservers[pid] == nil,
              axObservers.count < maxAXObservers,
              pid != ProcessInfo.processInfo.processIdentifier else { return }
        var observer: AXObserver?
        guard AXObserverCreate(pid, Self.axCallback, &observer) == .success, let observer else { return }
        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in Self.axNotifications {
            AXObserverAddNotification(observer, appElement, name, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        axObservers[pid] = observer
    }

    private func removeAXObserver(pid: pid_t) {
        guard let observer = axObservers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    private func removeAllAXObservers() {
        for (_, observer) in axObservers {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        axObservers.removeAll()
    }

    // MARK: - 轻量 CGWindowList Diff

    private func scheduleDebouncedDiff() {
        guard running else { return }
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.emitDiffNow(force: false) }
        }
        debounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80), execute: work)
    }

    private func emitDiffNow(force: Bool) {
        guard running else { return }
        guard !snapshotInFlight else {
            snapshotRequested = (true, snapshotRequested.force || force)
            return
        }
        snapshotInFlight = true
        let previousByID = Dictionary(lastWindows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let generation = runGeneration
        // `CGWindowList` 与对最小化窗口的辅助功能查询都放到后台：别占着主线程（远控的消息都在主线程上处理）。
        // 闭包是 detached 的、不带主线程隔离，回主线程只经 `await` 调主线程上的方法。
        Task.detached(priority: .utility) { [weak self] in
            let snapshot = RemoteDesktopWindows.topologySnapshot(previousByID: previousByID)
            await self?.finishDiff(snapshot, force: force, generation: generation)
        }
    }

    private func finishDiff(_ snapshot: [RemoteDesktopWindowSummary], force: Bool, generation: UInt64) {
        guard running, generation == runGeneration else { return }
        snapshotInFlight = false
        defer {
            if snapshotRequested.pending {
                let again = snapshotRequested.force
                snapshotRequested = (false, false)
                emitDiffNow(force: again)
            }
        }
        let termPIDs = Array(pendingTerminatedPIDs)
        let termBundles = Array(pendingTerminatedBundleIDs)
        pendingTerminatedPIDs.removeAll()
        pendingTerminatedBundleIDs.removeAll()

        // 顺手给新出现的 GUI 进程补挂 AXObserver。
        if AXIsProcessTrusted() {
            for win in snapshot {
                if let pid = win.pid, pid > 0 {
                    attachAXObserverIfNeeded(pid: pid)
                }
            }
        }

        let changed = force || !hasEmittedInitial || !termPIDs.isEmpty || !termBundles.isEmpty
            || Self.hasMeaningfulChange(previous: lastWindows, current: snapshot)
        guard changed else { return }

        lastWindows = snapshot
        hasEmittedInitial = true

        var newIcons: [String: Data]?
        if includeIcons {
            var collected: [String: Data] = [:]
            for win in snapshot where !win.app.isEmpty && !sentIconApps.contains(win.app) {
                guard let pid = win.pid, pid > 0,
                      let icon = NSRunningApplication(processIdentifier: pid)?.icon,
                      let png = RemoteDesktopWindows.png(of: icon, pixels: 128) else { continue }
                collected[win.app] = png
                sentIconApps.insert(win.app)
            }
            if !collected.isEmpty { newIcons = collected }
        }

        let update = RemoteDesktopWindowTopologyUpdate(
            windows: snapshot,
            terminatedPIDs: termPIDs.isEmpty ? nil : termPIDs,
            terminatedBundleIDs: termBundles.isEmpty ? nil : termBundles,
            icons: newIcons
        )
        onUpdate(update)
    }

    /// 纯比较规则：窗口集合、最小化态、标题或尺寸变化 ≥ 2 pt 时触发推送，过滤 1 pt 亚像素抖动。
    nonisolated static func hasMeaningfulChange(previous: [RemoteDesktopWindowSummary],
                                                current: [RemoteDesktopWindowSummary]) -> Bool {
        guard previous.count == current.count else { return true }
        let prevMap = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        for win in current {
            guard let old = prevMap[win.id] else { return true }
            if old.app != win.app || old.title != win.title || old.pid != win.pid
                || old.bundleID != win.bundleID || (old.minimized ?? false) != (win.minimized ?? false) {
                return true
            }
            if abs(old.width - win.width) >= 2 || abs(old.height - win.height) >= 2 {
                return true
            }
        }
        return false
    }
}
