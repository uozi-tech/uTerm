import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import os

/// 远程桌面「只看一个窗口」在被控端要的三件事：列出能看的窗口、取一个窗口此刻在哪儿多大、把它提到最前。
///
/// 列窗口和取位置用 `CGWindowList`（窗口标题要屏幕录制授权，远程桌面本来就要）。提到最前要用辅助功能接口：
/// 授权和注入鼠标键盘是同一项，沙盒里另需 `mach-lookup` 的例外权限（`com.apple.axserver`，写在两份
/// entitlements 里；2026-11-17 探针：没有它时读窗口列表报 `-25204`）。没授权时提不动，流照开。
nonisolated enum RemoteDesktopWindows {
    /// 系统窗口表里的一行。
    struct Entry: Equatable, Sendable {
        var id: UInt32
        var pid: pid_t
        var app: String
        var title: String
        /// 全局坐标（左上角原点，点）。
        var bounds: CGRect
        var layer: Int
        var alpha: Double
    }

    /// 比这小的不列：工具条、浮层、状态栏弹出的小面板。
    static let minimumSize = CGSize(width: 160, height: 120)

    // MARK: - 列表

    /// 此刻在屏幕上的窗口，最前面的在前（系统给的顺序）。
    static func onScreenEntries() -> [Entry] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return raw.compactMap(entry(from:))
    }

    /// 识别 `uTermWindowProxy` 及其按 App 生成的 `ProxyShims` 替身进程，避免把借来的代理窗口当成本机原生窗口再次列举或反向拖出。
    static func isWindowProxyBundle(bundleID: String?, executableName: String? = nil, bundlePath: String? = nil) -> Bool {
        if let bundleID {
            let lower = bundleID.lowercased()
            if lower.contains("window-proxy") || lower.contains("windowproxy") { return true }
        }
        if executableName == "uTermWindowProxy" { return true }
        if let bundlePath, bundlePath.contains("/ProxyShims/") { return true }
        return false
    }

    static func isWindowProxyProcess(pid: pid_t) -> Bool {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return isWindowProxyBundle(
            bundleID: app.bundleIdentifier,
            executableName: app.executableURL?.lastPathComponent,
            bundlePath: app.bundleURL?.path
        )
    }

    /// 普通层级、看得见、不太小。
    private static func isOrdinary(_ entry: Entry) -> Bool {
        entry.layer == 0 && entry.alpha > 0.01
            && entry.bounds.width >= minimumSize.width && entry.bounds.height >= minimumSize.height
    }

    /// 能单独看的那些：普通层级、看得见、不太小；App 自己做的全屏算一扇（见 `OwnFullScreen`）。
    /// 顺序不变；附带远端 PID 与 Bundle ID 供融合模式按 App 聚合。
    static func listable(_ entries: [Entry], otherSpaces: [Entry] = [], screens: [CGRect] = screens(),
                         hiddenWindows: (pid_t) -> [Entry] = { windows(ofPID: $0, onScreenOnly: false) },
                         lookup: (UInt32) -> Entry? = { entry(id: $0) },
                         isRegularApp: (pid_t) -> Bool = { NSRunningApplication(processIdentifier: $0)?.activationPolicy == .regular },
                         bundleIDForPID: (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }) -> [RemoteDesktopWindowSummary] {
        var bundleCache: [pid_t: String?] = [:]
        var pidsWithWindows = Set(entries.lazy.filter(isOrdinary).map(\.pid))
        var listed = entries.enumerated().compactMap { index, entry -> Entry? in
            if isOrdinary(entry) { return isAttachment(entry, behind: entries.dropFirst(index + 1)) ? nil : entry }
            // 只补给一扇普通窗口都不在屏上的 App：平时就铺着透明浮层的工具不会因此多出一扇。
            guard !pidsWithWindows.contains(entry.pid), isFullScreenPiece(entry),
                  let full = ownFullScreen(ofPID: entry.pid, in: entries, screens: screens),
                  isRegularApp(entry.pid) else { return nil }
            pidsWithWindows.insert(entry.pid)
            return full.representative(hidden: hiddenWindows(entry.pid).filter(isOrdinary))
        }
        // 别的桌面可以有坐标完全相同的独立窗口，不能拿当前桌面的前后顺序判断它是不是附属面板。
        // 整张表还包含 App 已 orderOut 的内部窗口。按号仍能查到、能交给 target 的才补进来。
        if !otherSpaces.isEmpty {
            var seen = Set(listed.map(\.id))
            for candidate in otherSpaces where isOrdinary(candidate) && seen.insert(candidate.id).inserted {
                guard let window = lookup(candidate.id), window.pid == candidate.pid, isOrdinary(window) else { continue }
                listed.append(window)
            }
        }
        return listed.compactMap { entry in
            let bid: String?
            if let cached = bundleCache[entry.pid] {
                bid = cached
            } else {
                let resolved = bundleIDForPID(entry.pid)
                bundleCache[entry.pid] = resolved
                bid = resolved
            }
            if isWindowProxyBundle(bundleID: bid) { return nil }
            return RemoteDesktopWindowSummary(
                id: entry.id, app: entry.app, title: entry.title,
                width: entry.bounds.width, height: entry.bounds.height,
                pid: entry.pid > 0 ? entry.pid : nil,
                bundleID: bid,
                minimized: nil
            )
        }
    }

    // MARK: - App 自己做的全屏

    /// 有的 App 的「全屏」不是系统的全屏：把主窗口藏起来，另开几扇高层级的窗口拼成一整屏。只认普通层级的话，窗口列表里找不到
    /// 它；已经在看的那一路还跟着藏起来的主窗口，画面停在最后一帧（2026-12-19 真机，Gemini 1.159：铺满屏幕的底在层级 2，
    /// 对话在 3，侧栏和输入栏在 4，主窗口不在屏上；退出后主窗口回到原处）。
    ///
    /// 这时主窗口照旧代表它：列表里还是原来那个窗口号，看它就采这个 App 在这块屏上的全部窗口，退出全屏自己换回来。
    struct OwnFullScreen: Equatable, Sendable {
        /// 铺满屏幕的那扇（几扇里最底下的）。
        let backdrop: Entry

        /// 在窗口列表里代表它的那一行：藏起来的主窗口（最大的那扇），大小按全屏的算；没有藏起来的就用铺满屏幕的那扇自己。
        func representative(hidden: [Entry]) -> Entry {
            var entry = hidden.max { area($0.bounds) < area($1.bounds) } ?? backdrop
            entry.bounds = backdrop.bounds
            return entry
        }
    }

    /// 全屏拼图里的一扇：比普通窗口高，又不到弹出菜单那么高（菜单、屏保层级的标注工具都不算）。
    private static func isFullScreenPiece(_ entry: Entry) -> Bool {
        entry.layer > 0 && entry.layer < Int(CGWindowLevelForKey(.popUpMenuWindow)) && entry.alpha > 0.01
    }

    /// 纯规则：`entries` 是屏幕上的窗口（最上面的在前）。这个进程有没有拿高层级的窗口铺满哪块屏。进、出的动画里窗口还没铺满，不算。
    static func ownFullScreen(ofPID pid: pid_t, in entries: [Entry], screens: [CGRect]) -> OwnFullScreen? {
        entries.last { entry in
            entry.pid == pid && isFullScreenPiece(entry) && screens.contains { fillsScreen(entry.bounds, screen: $0) }
        }.map(OwnFullScreen.init)
    }

    /// 纯规则：看 `id` 时该看的是不是它的 App 自己做的全屏。`windows` 是这个进程在屏幕上的窗口。
    static func ownFullScreen(replacing id: UInt32, in windows: [Entry], screens: [CGRect]) -> OwnFullScreen? {
        guard let pid = windows.first?.pid, let full = ownFullScreen(ofPID: pid, in: windows, screens: screens),
              full.backdrop.id == id || !windows.contains(where: { $0.id == id }) else { return nil }
        return full
    }

    /// 看 `id` 时要用的：窗口此刻的那一行，它的 App 自己铺满了屏幕时带上那一整屏。
    /// 藏起来（`orderOut`）的窗口按编号查不到、和关掉了一样，只有后一种情况才算还在。
    static func viewed(id: UInt32) -> (entry: Entry, full: OwnFullScreen?)? {
        let shown = entry(id: id)
        guard let entry = shown ?? hiddenEntry(id: id) else { return nil }
        let full = ownFullScreen(replacing: id, in: windows(ofPID: entry.pid), screens: screens())
        return shown == nil && full == nil ? nil : (entry, full)
    }

    /// 藏起来的窗口只在整张表里有。
    private static func hiddenEntry(id: UInt32) -> Entry? {
        (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]])?
            .first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }
            .flatMap(entry(from:))
    }

    /// 每块显示器的范围（全局坐标）。列窗口时屏幕可能还没唤醒，仍要能认出铺满它的窗口。
    static func screens() -> [CGRect] {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map(CGDisplayBounds)
    }

    /// 挂在主窗口上的下拉框、弹出面板（Chrome 地址栏的建议、扩展面板），不是能单独看的窗口：列出来的话，独立窗口模式会把它
    /// 当成「远端新开了窗口」再弹一扇。没有标题、大半压在同一个进程一扇更大的有标题的窗口上面，就算。
    private static func isAttachment(_ entry: Entry, behind others: some Sequence<Entry>) -> Bool {
        guard entry.title.isEmpty else { return false }
        return others.contains { main in
            main.pid == entry.pid && main.layer == 0 && !main.title.isEmpty
                && area(entry.bounds) < area(main.bounds)
                && area(main.bounds.intersection(entry.bounds)) >= area(entry.bounds) / 2
        }
    }

    enum Scope { case onScreen, allSpaces }

    /// 窗口选择器跨显示器、跨桌面。当前桌面的窗口保留原来的层叠顺序和自绘全屏识别。
    static func list(_ scope: Scope = .allSpaces, pids: Set<pid_t>? = nil) -> [RemoteDesktopWindowSummary] {
        // optionAll 返回的顺序和屏幕上的层叠顺序不同，不能用来判断遮挡或附属面板。
        let visible = onScreenEntries().filter { pids?.contains($0.pid) ?? true }
        guard scope == .allSpaces else { return listable(visible) }
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return listable(visible) }
        let others = raw.compactMap { info -> Entry? in
            guard info[kCGWindowIsOnscreen as String] as? Bool != true,
                  let window = entry(from: info), pids?.contains(window.pid) ?? true else { return nil }
            return window
        }
        return listable(visible, otherSpaces: others, hiddenWindows: { pid in others.filter { $0.pid == pid } })
    }

    /// 融合模式拓扑快照：返回所有屏幕可见可投射窗口，同时保留此前已见但此刻最小化的窗口（标记 `minimized = true`），
    /// 以便主控端对最小化窗口走 `desktopPause` 节流而非误判成关闭。
    static func topologySnapshot(previousByID: [UInt32: RemoteDesktopWindowSummary]) -> [RemoteDesktopWindowSummary] {
        let onScreen = list(.onScreen)
        let onScreenIDs = Set(onScreen.map(\.id))
        guard !previousByID.isEmpty else { return onScreen }
        var result = onScreen
        for (wid, prev) in previousByID where !onScreenIDs.contains(wid) {
            guard let existing = entry(id: wid),
                  existing.layer == 0,
                  existing.bounds.width >= minimumSize.width,
                  existing.bounds.height >= minimumSize.height,
                  isWindowMinimized(entry: existing) else { continue }
            var copy = prev
            copy.title = existing.title.isEmpty ? prev.title : existing.title
            copy.width = existing.bounds.width
            copy.height = existing.bounds.height
            copy.minimized = true
            result.append(copy)
        }
        return result
    }

    /// 检测给定窗口是否处于最小化态（依赖辅助功能；无授权时安全返回 false）。
    private static func isWindowMinimized(entry: Entry) -> Bool {
        guard entry.pid > 0, entry.pid != ProcessInfo.processInfo.processIdentifier, AXIsProcessTrusted() else {
            return false
        }
        let app = AXUIElementCreateApplication(entry.pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) == .success,
              let windows = raw as? [AXUIElement] else { return false }
        for win in windows {
            var minVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minVal) == .success,
                  let isMin = minVal as? Bool, isMin else { continue }
            if let wid = axGetWindowID?(win), wid == CGWindowID(entry.id) {
                return true
            }
            if let axBounds = frame(of: win), matches(axBounds, entry.bounds) {
                return true
            }
            var titleVal: CFTypeRef?
            if !entry.title.isEmpty,
               AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleVal) == .success,
               let axTitle = titleVal as? String, axTitle == entry.title {
                return true
            }
        }
        return false
    }

    // MARK: - App 图标

    /// 图标边长（像素）。主控端按 18–20 点画，3 倍屏下约 60 像素。
    static let iconPixels = 64
    /// 最多带多少个 App 的图标（一个约几 KB，整条列表要放进一帧）。
    static let iconLimit = 48

    /// 能单独看的窗口各自所属 App 的图标：按 App 名取（同名的取最前面那个窗口的进程），PNG。取不到的不在结果里。
    @MainActor
    static func appIcons(for listed: [RemoteDesktopWindowSummary]) -> [String: Data] {
        var icons: [String: Data] = [:]
        for entry in listed where icons[entry.app] == nil && !entry.app.isEmpty {
            guard icons.count < iconLimit else { break }
            guard let pid = entry.pid, let image = NSRunningApplication(processIdentifier: pid)?.icon,
                  let png = png(of: image, pixels: iconPixels) else { continue }
            icons[entry.app] = png
        }
        return icons
    }

    /// 把图标画成 `pixels` 见方的 PNG。
    @MainActor
    static func png(of image: NSImage, pixels: Int) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        rep.size = NSSize(width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    /// 一个窗口此刻的那一行；窗口没了返回 nil。
    static func entry(id: UInt32) -> Entry? {
        guard let raw = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) as? [[String: Any]] else {
            return nil
        }
        return raw.compactMap(entry(from:)).first { $0.id == id }
    }

    /// 一个进程此刻在屏幕上的全部窗口，含菜单、浮层这些不是普通层级的，最上面的在前。`onScreenOnly` 为 false 时连藏起来的也算。
    static func windows(ofPID pid: pid_t, onScreenOnly: Bool = true) -> [Entry] {
        let options: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly] : [.optionAll]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return raw.filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid }.compactMap(entry(from:))
    }

    private static func entry(from info: [String: Any]) -> Entry? {
        guard let number = info[kCGWindowNumber as String] as? NSNumber,
              let pid = info[kCGWindowOwnerPID as String] as? NSNumber,
              let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsInfo) else { return nil }
        return Entry(id: number.uint32Value, pid: pid.int32Value,
                     app: info[kCGWindowOwnerName as String] as? String ?? "",
                     title: info[kCGWindowName as String] as? String ?? "",
                     bounds: bounds,
                     layer: (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0,
                     alpha: (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1)
    }

    // MARK: - 采集目标

    /// 把窗口当成一块「显示器」交给采集与注入：`bounds` 是窗口此刻的位置，像素按它所在显示器的倍数算。
    static func target(id: UInt32) -> (display: RemoteDesktopDisplay, entry: Entry)? {
        guard let viewed = viewed(id: id) else { return nil }
        var entry = viewed.entry
        if let full = viewed.full { entry.bounds = full.backdrop.bounds }
        guard entry.bounds.width > 0, entry.bounds.height > 0 else { return nil }
        let displayID = display(containing: entry.bounds)
        let scale = pixelScale(of: displayID)
        let display = RemoteDesktopDisplay(id: displayID, bounds: entry.bounds,
                                           pixelWidth: Int((entry.bounds.width * scale).rounded()),
                                           pixelHeight: Int((entry.bounds.height * scale).rounded()),
                                           windowID: id)
        return (display, entry)
    }

    /// 窗口大半在哪块显示器上；一块都不沾（整个在屏幕外）算主显示器。
    static func display(containing bounds: CGRect) -> CGDirectDisplayID {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        guard CGGetDisplaysWithRect(bounds, UInt32(ids.count), &ids, &count) == .success, count > 0 else {
            return CGMainDisplayID()
        }
        return ids.prefix(Int(count)).max { first, second in
            area(CGDisplayBounds(first).intersection(bounds)) < area(CGDisplayBounds(second).intersection(bounds))
        } ?? CGMainDisplayID()
    }

    private static func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }

    /// 这块显示器每个点几个像素（视网膜屏 2，普通外接屏 1）。
    static func pixelScale(of display: CGDirectDisplayID) -> CGFloat {
        let bounds = CGDisplayBounds(display)
        guard bounds.width > 0, let mode = CGDisplayCopyDisplayMode(display) else { return 1 }
        return max(1, (CGFloat(mode.pixelWidth) / bounds.width).rounded())
    }

    // MARK: - 提到最前

    /// macOS 14–27 协作激活下后台进程（`uTermRemoteHost`）需带 `activateIgnoringOtherApps`（`1 << 1`）才能把目标 App 真正前置到当前前台 App 之上。
    static var forceActivateOptions: NSApplication.ActivationOptions {
        [.activateAllWindows, NSApplication.ActivationOptions(rawValue: 1 << 1)]
    }

    /// 检查指定窗口当前是否位于屏幕上普通窗口（layer 0）Z 序最顶层。
    static func isTopmostStandardWindow(id: UInt32) -> Bool {
        onScreenEntries().first(where: {
            $0.layer == 0 && $0.alpha > 0.01
                && $0.bounds.width >= minimumSize.width
                && $0.bounds.height >= minimumSize.height
        })?.id == id
    }

    /// 把窗口提到最前、它的 App 变成当前 App。点击只会落到最上面的窗口上；开流那一刻被同一个 App 的另一个窗口
    /// 整个盖住时按窗口的流还一帧都不出（2026-11-17 探针），所以开流前先提一次。同步等辅助功能接口，别在主线程上调。
    /// 沙盒里实测能提别的 App 的窗口（同一天，带 `com.apple.axserver` 例外的探针）。
    ///
    /// `activates` 为 false 时只把窗口提到它那个 App 的窗口堆最上面，不把 App 变成当前 App（2026-11-18 探针：
    /// 窗口会排到当前 App 的窗口后面、别的后台窗口前面，前台 App 不变）。
    @discardableResult
    static func raise(id: UInt32, activates: Bool = true) -> Bool {
        guard let (entry, full) = viewed(id: id) else { return false }
        if entry.pid == ProcessInfo.processInfo.processIdentifier {
            // 本进程自己的窗口（服务跑在 uTerm 主程序里、看的正是 uTerm 的窗口）：对自己发辅助功能请求会在
            // 调用线程上直接操作窗口，不在主线程就被 AppKit 中断（2026-11-17 探针崩在这里）。改在主线程上直接提。
            DispatchQueue.main.async {
                if activates {
                    NSApp.window(withWindowNumber: Int(id))?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                } else {
                    NSApp.window(withWindowNumber: Int(id))?.orderFront(nil)
                }
            }
            return true
        }
        let app = AXUIElementCreateApplication(entry.pid)
        // 对方卡住时别跟着卡：默认要等 6 秒。
        AXUIElementSetMessagingTimeout(app, 1)
        if full != nil {
            // 要看的已经铺在最上面，提主窗口反而会把藏起来的它叫出来：只让 App 当上当前 App。
            guard activates else { return true }
            let activated = NSRunningApplication(processIdentifier: entry.pid)?.activate(options: forceActivateOptions) ?? false
            let frontSet = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success
            return activated || frontSet
        }
        var raw: CFTypeRef?
        let listed = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
        guard listed == .success, let windows = raw as? [AXUIElement] else {
            AppLogger.notice("远程桌面：读不到 \(entry.app) 的窗口（辅助功能 \(listed.rawValue)），没法把窗口提到最前",
                             category: RemoteLog.category)
            return false
        }
        // 停在别的桌面上的窗口不在 App 报的列表里：挪动它时记下的元素照样能用。
        guard let window = findAXWindow(id: entry.id, in: windows, fallbackBounds: entry.bounds)
            ?? movedElements.withLock({ $0[entry.id] })?.element else {
            AppLogger.notice("远程桌面：\(entry.app) 的窗口列表里没有要提的那扇（多半在别的桌面上）", category: RemoteLog.category)
            return false
        }
        if activates, !onScreenEntries().contains(where: { $0.id == entry.id }) { switchDesktop(to: entry) }
        if activates {
            _ = NSRunningApplication(processIdentifier: entry.pid)?.activate(options: forceActivateOptions)
            _ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        let raised = AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success
        if activates {
            _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        return raised
    }

    /// 跨屏拖拽把窗口停泊到屏外后，立即让出本机焦点给屏幕上剩余的最前可见窗口（无其它可见窗口时切到访达）：
    /// 防止被借出的 App（尤其是「屏幕共享」/ 远程桌面类 App）继续保持本机前台并劫持本机快捷键。
    @MainActor
    static func yieldFocusFromParkedWindow(id: UInt32, pid: pid_t, excluding excludedIDs: Set<UInt32>) {
        if pid == ProcessInfo.processInfo.processIdentifier {
            if let win = NSApp.window(withWindowNumber: Int(id)) {
                win.makeFirstResponder(nil)
                win.orderBack(nil)
            }
        }
        let screenRects = screens()
        let entries = onScreenEntries()
        if let next = entries.first(where: { entry in
            guard entry.id != id,
                  !excludedIDs.contains(entry.id),
                  entry.layer == 0,
                  entry.alpha > 0.01,
                  entry.bounds.width >= minimumSize.width,
                  entry.bounds.height >= minimumSize.height else { return false }
            return screenRects.contains { screen in
                let inter = screen.intersection(entry.bounds)
                return !inter.isNull && inter.width >= 64 && inter.height >= 64
            }
        }) {
            let nextID = next.id
            let nextPID = next.pid
            NSRunningApplication(processIdentifier: nextPID)?.activate(options: forceActivateOptions)
            Task.detached(priority: .userInitiated) {
                _ = RemoteDesktopWindows.raise(id: nextID, activates: true)
            }
            return
        }
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?
            .activate(options: forceActivateOptions)
    }

    /// 输入按进程投递（不占 Mac 的键鼠）时开流前用：同一个 App 有别的窗口叠在它上面才提，而且不激活 App。
    /// 被别的 App 盖住不用管——流照出、点击照到；只有被自家窗口整个盖住时流一帧都不出（见 `raise`）。
    static func surface(id: UInt32) {
        guard hasSiblingAbove(id: id, in: onScreenEntries()) else { return }
        raise(id: id, activates: false)
    }

    /// 纯规则：`entries` 是屏幕上的窗口（最上面的在前）。同一个进程有没有别的普通窗口叠在这个窗口上面。
    /// 它自己的附属面板不算：ChatGPT 主窗口上一直挂着一扇小面板，以前每次开流都白提一次窗口（2026-12-28 日志）。
    static func hasSiblingAbove(id: UInt32, in entries: [Entry]) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
        let target = entries[index]
        return entries[..<index].contains { other in
            other.pid == target.pid && other.layer == 0 && other.alpha > 0.01 && other.bounds.intersects(target.bounds)
                && !isAttachedPanel(other, to: target)
        }
    }

    /// 纯规则：同一个进程里明显比 `target` 小、中心落在它里面的窗口，算它自己的附属（sheet、弹出面板）。
    static func isAttachedPanel(_ other: Entry, to target: Entry, areaLimit: CGFloat = 0.85) -> Bool {
        other.bounds.width <= target.bounds.width && other.bounds.height <= target.bounds.height
            && other.bounds.width * other.bounds.height <= target.bounds.width * target.bounds.height * areaLimit
            && target.bounds.contains(CGPoint(x: other.bounds.midX, y: other.bounds.midY))
    }

    // MARK: - 红绿灯与原生全屏

    /// 辅助功能属性：窗口是否处于 macOS 原生全屏。
    private static let axFullScreenAttribute = "AXFullScreen"

    /// 窗口经辅助功能查出的原生全屏状态与红绿灯位置（单次 AX IPC 同时读出，避免重复跨进程查询）。
    struct ChromeState: Equatable, Sendable {
        /// 窗口是否处于 macOS 原生全屏（`"AXFullScreen"`）；nil = 读不到该属性，由几何 `fillsScreen` 兜底。
        var isFullScreen: Bool?
        /// 常规窗口内的关闭 / 最小化 / 缩放按钮（点，相对窗口左上角）。全屏或读不到时为 nil。
        var buttons: [CGRect]?
    }

    /// 纯规则：校验窗口内常规红绿灯位置。原生全屏，或任一按钮落在窗口顶边以上 / 跨窗异常坐标（如 `-3213,527`）时返回 nil。
    static func validTitleButtons(_ frames: [CGRect], isFullScreen: Bool?, windowSize: CGSize? = nil) -> [CGRect]? {
        guard isFullScreen != true, frames.count == 3 else { return nil }
        guard frames.allSatisfy({ rect in
            rect.width > 4 && rect.width <= 64
                && rect.height > 4 && rect.height <= 64
                && rect.minX >= 0 && rect.minX <= 320
                && rect.minY >= 0 && rect.minY <= 120
                && (windowSize.map { rect.maxX <= $0.width + 2 && rect.maxY <= $0.height + 2 } ?? true)
        }) else { return nil }
        return frames
    }

    /// 刘海屏全屏兼容：AX 窗口已声明 `AXFullScreen == true` 且水平范围、底边与 `CGWindowBounds` 对上时，
    /// 允许顶边存在刘海黑条高度差（≤ 60pt），避免个别 App 的 AX 与 CGWindow 顶边口径不一致导致匹配失败。
    static func matchesFullScreenNotch(_ axBounds: CGRect, _ cgBounds: CGRect) -> Bool {
        abs(axBounds.minX - cgBounds.minX) <= 1
            && abs(axBounds.width - cgBounds.width) <= 1
            && abs(axBounds.maxY - cgBounds.maxY) <= 1
            && abs(axBounds.minY - cgBounds.minY) <= 60
    }

    /// 一次性经辅助功能查询目标窗口的原生全屏状态与红绿灯位置。无权限或窗口瞬时失配返回 nil。
    /// 同步等辅助功能接口，别在主线程、连接队列上调。
    static func chromeState(id: UInt32) -> ChromeState? {
        guard let (entry, full) = viewed(id: id) else { return nil }
        if entry.pid == ProcessInfo.processInfo.processIdentifier {
            // 本进程窗口不能跨线程对自己发 AX，直接主线程读原生全屏标志；红绿灯沿用原约定返回 nil。
            let fullScreen = DispatchQueue.main.sync {
                NSApp.window(withWindowNumber: Int(id))?.styleMask.contains(.fullScreen)
            }
            return ChromeState(isFullScreen: fullScreen, buttons: nil)
        }
        if full != nil { return ChromeState(isFullScreen: true, buttons: nil) }
        guard let window = axWindow(matching: entry), let origin = frame(of: window)?.origin else { return nil }
        let fullScreen = readFullScreen(of: window)
        if fullScreen == true {
            return ChromeState(isFullScreen: true, buttons: nil)
        }
        var rawFrames: [CGRect] = []
        for attribute in [kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXZoomButtonAttribute] {
            var button: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, attribute as CFString, &button) == .success, let button,
                  CFGetTypeID(button) == AXUIElementGetTypeID(), let rect = frame(of: button as! AXUIElement) else {
                return ChromeState(isFullScreen: fullScreen, buttons: nil)
            }
            rawFrames.append(rect.offsetBy(dx: -origin.x, dy: -origin.y))
        }
        return ChromeState(isFullScreen: fullScreen,
                           buttons: validTitleButtons(rawFrames, isFullScreen: fullScreen, windowSize: entry.bounds.size))
    }

    /// 窗口的关闭 / 最小化 / 缩放按钮（点，相对窗口左上角）。原生全屏、浮层负坐标、读不到、缺哪个都返回 nil。
    /// 同步等辅助功能接口，别在主线程、连接队列上调。
    static func titleButtons(id: UInt32) -> [CGRect]? {
        chromeState(id: id)?.buttons
    }

    /// 切换目标窗口的 macOS 原生全屏：优先经辅助功能写 `"AXFullScreen"` 属性；
    /// 窗口不支持原生全屏或该属性不可写时，回退按压 `kAXZoomButtonAttribute`（`kAXPressAction`）。
    /// 同步等辅助功能接口，别在主线程、连接队列上调。
    @discardableResult
    static func toggleFullScreen(id: UInt32) -> Bool {
        // App 自己铺满了屏幕时主窗口藏着、查不到：系统的全屏开关管不到它，动主窗口只会把它叫出来。
        guard let entry = entry(id: id) else { return false }
        if entry.pid == ProcessInfo.processInfo.processIdentifier {
            DispatchQueue.main.async {
                NSApp.window(withWindowNumber: Int(id))?.toggleFullScreen(nil)
            }
            return true
        }
        guard let window = axWindow(matching: entry) else { return false }
        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(window, axFullScreenAttribute as CFString, &settable) == .success,
           settable.boolValue {
            let current = readFullScreen(of: window) ?? false
            let next: CFBoolean = current ? kCFBooleanFalse : kCFBooleanTrue
            if AXUIElementSetAttributeValue(window, axFullScreenAttribute as CFString, next) == .success {
                return true
            }
        }
        var zoomButton: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXZoomButtonAttribute as CFString, &zoomButton) == .success,
              let zoomButton, CFGetTypeID(zoomButton) == AXUIElementGetTypeID() else {
            return false
        }
        return AXUIElementPerformAction(zoomButton as! AXUIElement, kAXPressAction as CFString) == .success
    }

    /// 通过 `_AXUIElementGetWindow` 精确按 `CGWindowID` 匹配 `AXUIElement`，消除 120Hz 拖动与屏外停泊期 `CGWindowBounds` 滞后 1 帧导致的失配。
    private static let axGetWindowID: (@Sendable (AXUIElement) -> CGWindowID?)? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        typealias Fn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
        let fn = unsafeBitCast(sym, to: Fn.self)
        return { element in
            var wid: CGWindowID = 0
            return fn(element, &wid) == .success && wid != 0 ? wid : nil
        }
    }()

    /// 切到 `entry` 所在的桌面。光激活 App 不够：它在当前桌面上还有别的窗口时，系统不会切过去。
    /// 系统不许别的程序把窗口挪到另一个桌面（2026-12-23 在 27.3 上试过三种接口，都不动），只能人过去。
    private static func switchDesktop(to entry: Entry) {
        typealias ProcessForPID = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
        typealias SetFront = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> CGError
        guard let process = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "GetProcessForPID"),
              let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let front = dlsym(skyLight, "_SLPSSetFrontProcessWithOptions") else { return }
        var serial = ProcessSerialNumber()
        guard unsafeBitCast(process, to: ProcessForPID.self)(entry.pid, &serial) == noErr else { return }
        let userGenerated: UInt32 = 0x200
        _ = unsafeBitCast(front, to: SetFront.self)(&serial, entry.id, userGenerated)
        AppLogger.notice("远程桌面：\(entry.app) 的窗口在别的桌面上，切过去", category: RemoteLog.category)
    }

    /// 纯规则：App 报出来的窗口里哪一扇是 `id`。`numbers` 是各自的编号，读不出来的为 nil。
    /// 编号读得出来、又不是要找的那个，就一定是别的窗口：同一个 App 常有几扇一样大的，按位置大小猜会动错
    /// （停在别的桌面上的窗口不在 App 报的列表里，2026-12-23 实测）。只有读不出编号的才按 `bounds` 猜。
    static func pickWindow(id: UInt32, numbers: [UInt32?], bounds: CGRect,
                           frame: (Int) -> CGRect?, isFullScreen: (Int) -> Bool) -> Int? {
        if let exact = numbers.firstIndex(of: id) { return exact }
        let unnumbered = numbers.indices.filter { numbers[$0] == nil }
        return unnumbered.first { frame($0).map { matches($0, bounds) } ?? false }
            ?? numbers.indices.first { isFullScreen($0) && (frame($0).map { matchesFullScreenNotch($0, bounds) } ?? false) }
            ?? unnumbered.first {
                frame($0).map { abs($0.width - bounds.width) <= 4 && abs($0.height - bounds.height) <= 4 } ?? false
            }
    }

    private static func findAXWindow(id: UInt32, in windows: [AXUIElement], fallbackBounds: CGRect) -> AXUIElement? {
        pickWindow(id: id, numbers: windows.map { axGetWindowID?($0) }, bounds: fallbackBounds,
                   frame: { Self.frame(of: windows[$0]) }, isFullScreen: { readFullScreen(of: windows[$0]) == true })
            .map { windows[$0] }
    }

    /// 供后台虚拟光标解析器快速定位目标窗口的 `AXUIElement` 及其当前几何（50 ms 超时，切勿在主线程调用）。
    static func axWindowForCursorProbe(id: UInt32, pid: pid_t) -> (window: AXUIElement, frame: CGRect)? {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) == .success,
              let windows = raw as? [AXUIElement], !windows.isEmpty else {
            return nil
        }
        let targetWindow: AXUIElement?
        if let getter = axGetWindowID,
           let exactID = windows.first(where: { getter($0) == CGWindowID(id) }) {
            targetWindow = exactID
        } else if let fallback = entry(id: id) {
            targetWindow = findAXWindow(id: id, in: windows, fallbackBounds: fallback.bounds)
        } else {
            targetWindow = nil
        }
        guard let window = targetWindow else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.05)
        guard let bounds = frame(of: window) ?? entry(id: id)?.bounds,
              bounds.width > 0, bounds.height > 0 else {
            return nil
        }
        return (window, bounds)
    }

    /// 读取任意 `AXUIElement` 所属的 `CGWindowID`（经 `_AXUIElementGetWindow`）。
    static func axWindowID(of element: AXUIElement) -> UInt32? {
        axGetWindowID?(element)
    }

    /// 读取任意 `AXUIElement` 的全局坐标矩形（左上角原点，点）。
    static func axElementFrame(_ element: AXUIElement) -> CGRect? {
        frame(of: element)
    }

    private static func axWindow(matching entry: Entry) -> AXUIElement? {
        guard entry.pid > 0, entry.pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(entry.pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) == .success,
              let windows = raw as? [AXUIElement] else { return nil }
        return findAXWindow(id: entry.id, in: windows, fallbackBounds: entry.bounds)
    }

    private static func readFullScreen(of window: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, axFullScreenAttribute as CFString, &value) == .success else { return nil }
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }

    // MARK: - 全屏

    /// 窗口从系统的窗口表里消失多久才算真的关了。进、出全屏的过渡期间（实测约 0.5 秒）表里查不到它。
    static let missingGraceNanos: UInt64 = 1_500_000_000

    /// 纯规则：窗口查不到了，是不是真的关了。它的 App 退了就是；否则要连续查不到超过 `missingGraceNanos`。
    static func isClosedForGood(missingNanos: UInt64, ownerAlive: Bool) -> Bool {
        !ownerAlive || missingNanos >= missingGraceNanos
    }

    /// 纯规则：窗口占满了整块屏（全屏；最大化的上面还留着菜单栏，不算）。
    static func fillsScreen(_ window: CGRect, screen: CGRect) -> Bool {
        !screen.isEmpty && abs(window.minX - screen.minX) < 1 && abs(window.minY - screen.minY) < 1
            && abs(window.width - screen.width) < 1 && abs(window.height - screen.height) < 1
    }

    /// 这块显示器顶上此刻显示着的菜单栏多高（点）；没显示返回 nil。
    static func menuBarHeight(displayID: UInt32) -> Double? {
        // 菜单栏是 WindowServer 自己的窗口，算「桌面元素」以外的，照样在 `onScreenEntries` 里。
        menuBarHeight(on: CGDisplayBounds(displayID), in: onScreenEntries()).map(Double.init)
    }

    /// 纯规则：每块屏一条菜单栏，是 WindowServer 的窗口（层级 24），和屏一样宽、贴着顶边。
    /// App 全屏时它不在屏幕上；自动隐藏的滑出来途中不贴顶，也不算。全屏的窗口上面临时滑出来的那条照样算。
    static func menuBarHeight(on screen: CGRect, in entries: [Entry]) -> CGFloat? {
        entries.first { entry in
            entry.layer == menuBarLayer && entry.app == "Window Server" && entry.alpha > 0.01
                && abs(entry.bounds.minX - screen.minX) < 1 && abs(entry.bounds.minY - screen.minY) < 1
                && abs(entry.bounds.width - screen.width) < 1
                && entry.bounds.height > 0 && entry.bounds.height <= 80
        }?.bounds.height
    }

    /// `CGWindowLevelForKey(.mainMenuWindow)`。
    private static let menuBarLayer = 24

    /// 走全局输入通道、只看一个窗口时，每次按下之前调：这个点上盖着别的 App 的窗口就先把要看的窗口提到最前，
    /// 等它真的排到上面（最多约 0.3 秒）。全局通道的点击只落到最上面的窗口上，不提就点到别人头上
    /// （2026-11-18 user 反馈）。同步等辅助功能接口，别在主线程上调。
    static func uncover(id: UInt32, at point: CGPoint) {
        guard let entry = entry(id: id), obstruction(to: entry.pid, at: point, in: onScreenEntries()) != nil else { return }
        AppLogger.info("远程桌面：要点的位置被别的 App 的窗口盖着，先把看的窗口提到最前", category: RemoteLog.category)
        guard raise(id: id) else { return }
        for _ in 0..<30 {
            usleep(10_000)
            if obstruction(to: entry.pid, at: point, in: onScreenEntries()) == nil { return }
        }
    }

    /// 纯规则：`entries` 是屏幕上的窗口（最上面的在前）。这个点上最上面的普通窗口是别的进程的就返回它。
    /// 别的进程不是普通层级的窗口不算（程序坞、菜单栏、各种工具铺满屏幕的透明浮层：提窗口也盖不过它们）。
    static func obstruction(to pid: pid_t, at point: CGPoint, in entries: [Entry]) -> Entry? {
        let top = entries.first { entry in
            entry.alpha > 0.01 && entry.bounds.contains(point) && (entry.layer == 0 || entry.pid == pid)
        }
        guard let top, top.pid != pid else { return nil }
        return top
    }

    /// 纯规则：`entries` 是屏幕上的窗口（最上面的在前）。同一个进程有没有「非附属」的另一个独立文档窗口叠在目标窗口前面。
    /// 菜单与浮层（`layer != 0`），或明显比目标窗口小且中心落在目标窗口里面的 sheet / 弹出面板，属于目标窗口自己的附属弹层，
    /// 发按键或快捷键时绝不能再提主窗口把这些弹层顶掉。
    static func hasNonAttachmentSiblingAbove(id: UInt32, in entries: [Entry],
                                             attachmentAreaLimit: CGFloat = 0.85) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
        let target = entries[index]
        return entries[..<index].contains { other in
            guard other.pid == target.pid, other.alpha > 0.01, other.layer == 0 else { return false }
            return !isAttachedPanel(other, to: target, areaLimit: attachmentAreaLimit)
        }
    }

    /// 走全局输入通道、只看一个窗口时（如 `uTermWindowProxy` 独立代理窗口），发按键 / 文字 / 粘贴之前调：
    /// 若目标窗口所属 App 此刻不是宿主机前台 App，或同一个 App 的另一扇独立文档窗口排在它前面，先把目标窗口提到最前并激活，
    /// 防止在多窗口切换（`⌘Tab` / `⌘``）后未先点击就直接按快捷键时，快捷键落到宿主机别的 App 或别的窗口上。
    static func ensureKeyboardFocus(id: UInt32) {
        guard let entry = entry(id: id) else { return }
        let frontMatch = NSWorkspace.shared.frontmostApplication?.processIdentifier == entry.pid
        let siblingBlocking = hasNonAttachmentSiblingAbove(id: id, in: onScreenEntries())
        guard !frontMatch || siblingBlocking else { return }
        AppLogger.info("远程桌面：发按键前目标窗口不在宿主机键盘焦点上，先提到最前", category: RemoteLog.category)
        guard raise(id: id, activates: true) else { return }
        for _ in 0..<20 {
            usleep(10_000)
            let nowFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == entry.pid
            if nowFront && !hasNonAttachmentSiblingAbove(id: id, in: onScreenEntries()) {
                return
            }
        }
    }

    /// 这个窗口的 App 此刻是不是当前 App（见 `RemoteDesktopStartRequest.windowKeepFront`）。窗口没了也算是。
    ///
    /// 只看 App 在不在最前，不看它在同一个 App 里是不是最上面的那个窗口：同一个 App 里盖在上面的常常是它自己
    /// 弹出来的面板、浮层，再去提主窗口会把这些东西顶掉。
    static func appIsFront(id: UInt32) -> Bool {
        guard let entry = entry(id: id) else { return true }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == entry.pid
    }

    // MARK: - 改大小

    /// 比这小的尺寸不接受（主控端报错了、或画布还没量出来）。
    static let minimumFit = CGSize(width: 200, height: 150)

    /// 跨屏停泊与实时露头专用的单次直写位移：已在目标位置直接返回 true，不触发 1.5s 多轮 `settle()` 后台重试覆盖后续落位。
    static func quickMove(id: UInt32, frame target: CGRect) -> Bool {
        guard target.width >= minimumSize.width, target.height >= minimumSize.height,
              let entry = entry(id: id) else { return false }
        let rounded = CGRect(x: target.minX.rounded(), y: target.minY.rounded(),
                             width: target.width.rounded(), height: target.height.rounded())
        if matches(entry.bounds, rounded) { return true }
        return setFrame(rounded, of: entry, moves: true)
    }

    /// 拖拽改尺寸进行中的零休眠快调：单次写入 AX 尺寸（必要时连同位置），不等 `settle()` 动画停稳也不重试，
    /// 耗时 ~1–2 ms，由正在跑的 SCStream 下一帧 VSync 直接带出新画面与 `contentFraction`。
    static func quickResize(id: UInt32, frame target: CGRect, moves: Bool) -> CGRect? {
        guard target.width >= minimumFit.width, target.height >= minimumFit.height,
              let entry = entry(id: id) else { return nil }
        let rounded = CGRect(x: target.minX.rounded(), y: target.minY.rounded(),
                             width: target.width.rounded(), height: target.height.rounded())
        guard !matches(entry.bounds, rounded) else { return nil }
        guard setFrame(rounded, of: entry, moves: moves) else { return nil }
        return entry.bounds
    }

    /// 把窗口改成 `size`（点），左上角不动。返回改之前的位置；没改（本来就这么大、提不动、对方不让改）返回 nil。
    /// App 有最小窗口尺寸时得到的可能比要的大。同步等辅助功能接口，别在主线程上调。
    static func resize(id: UInt32, to size: CGSize) -> CGRect? {
        guard size.width >= minimumFit.width, size.height >= minimumFit.height, let entry = entry(id: id) else { return nil }
        let target = CGRect(origin: entry.bounds.origin, size: CGSize(width: size.width.rounded(), height: size.height.rounded()))
        guard !matches(entry.bounds, target) else { return nil }
        guard apply(target, to: entry, moves: false) else { return nil }
        guard let after = self.entry(id: id), !matches(after.bounds, entry.bounds) else { return nil }
        return entry.bounds
    }

    /// 把窗口挪到 `frame`（换一块屏幕放，位置和大小一起改），等它停下来。挪不动返回 false。
    /// 同步等辅助功能接口，别在主线程上调。
    static func place(id: UInt32, frame: CGRect) -> Bool {
        guard let entry = entry(id: id) else { return false }
        return apply(frame, to: entry, moves: true)
    }

    /// 设一次位置 / 大小、等它停下；动了却没到 `target` 就照着现在的位置再设一次（见 `shouldRetry`）。
    private static func apply(_ target: CGRect, to entry: Entry, moves: Bool) -> Bool {
        var current = entry
        var moves = moves
        for attempt in 0..<maximumAttempts {
            guard setFrame(target, of: current, moves: moves) else { return attempt > 0 }
            settle(id: entry.id, target: target)
            guard let after = self.entry(id: entry.id),
                  shouldRetry(before: current.bounds, after: after.bounds, target: target) else { return true }
            AppLogger.info("远程桌面：窗口改到了 \(Int(after.bounds.width))×\(Int(after.bounds.height))，"
                           + "在 (\(Int(after.bounds.minX)), \(Int(after.bounds.minY)))，不是要的 \(Int(target.width))×\(Int(target.height))，再设一次",
                           category: RemoteLog.category)
            current = after
            // 系统把窗口挪开了：第二次连位置一起设回去。
            moves = true
        }
        return true
    }

    /// 一个窗口最多设几次。
    static let maximumAttempts = 3

    /// 纯规则：设了一次之后要不要再设。窗口动了、却没到要的位置和大小时再设。
    ///
    /// 2026-11-27 真机（macOS 27.2，窗口铺满屏幕、是系统平铺的「填满」）：要 1426×1003，第一次设完得到
    /// 2160×1128、还挪到了 (72, 69)——系统先把它从平铺里拿出来，放回平铺前那个居中的大小，要的尺寸没管。
    /// 照着新位置再设一次才调得成。没动（App 不让改、已经是它的最小尺寸）不再设：再设也一样。
    static func shouldRetry(before: CGRect, after: CGRect, target: CGRect) -> Bool {
        !matches(after, target) && !matches(after, before)
    }

    /// 把窗口放回 `frame`（流结束时还原）。放回去了、窗口没了都返回 true；改不动（锁屏时辅助功能改不了
    /// 别的 App 的窗口）返回 false。同步等辅助功能接口，别在主线程上调。
    @discardableResult
    static func restore(id: UInt32, frame: CGRect) -> Bool {
        guard let entry = entry(id: id) else { return true }
        guard !matches(entry.bounds, frame) else { return true }
        guard apply(frame, to: entry, moves: true) else { return false }
        return self.entry(id: id).map { matches($0.bounds, frame) } ?? true
    }

    /// 改过位置、大小的窗口的辅助功能元素。跨屏露头、拖拽改尺寸时每秒要写上百次，每次都向那个 App 要整张窗口列表再逐扇
    /// 对编号，一次就是「窗口数 + 1」趟跨进程来回（2026-12-22 探针，8 扇窗口：13 ms，直接写 1.1 ms）。
    private struct CachedElement: @unchecked Sendable { let element: AXUIElement }
    private static let movedElements = OSAllocatedUnfairLock<[UInt32: CachedElement]>(initialState: [:])

    /// 预热目标窗口的 AX 元素缓存（在跨屏拖拽刚靠近接缝时后台触发，避免松手停泊瞬间做全表 `kAXWindowsAttribute` 扫描）。
    static func prewarmMoveCache(id: UInt32) {
        if movedElements.withLock({ $0[id] != nil }) { return }
        guard let entry = entry(id: id), entry.pid != ProcessInfo.processInfo.processIdentifier else { return }
        let app = AXUIElementCreateApplication(entry.pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) == .success,
              let windows = raw as? [AXUIElement],
              let window = findAXWindow(id: entry.id, in: windows, fallbackBounds: entry.bounds),
              axGetWindowID?(window) == CGWindowID(entry.id) else { return }
        AXUIElementSetMessagingTimeout(window, 1)
        let cached = CachedElement(element: window)
        movedElements.withLock { elements in
            if elements.count >= 64 { elements.removeAll(keepingCapacity: true) }
            elements[entry.id] = cached
        }
    }

    private static func setFrame(_ frame: CGRect, of entry: Entry, moves: Bool) -> Bool {
        if entry.pid == ProcessInfo.processInfo.processIdentifier {
            // 本进程自己的窗口：同 `raise`，不走辅助功能，在主线程上直接改。全局坐标左上角原点 → AppKit 左下角原点。
            DispatchQueue.main.sync {
                guard let window = NSApp.window(withWindowNumber: Int(entry.id)) else { return }
                let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
                window.setFrame(NSRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height),
                                display: true)
            }
            return true
        }
        if let cached = movedElements.withLock({ $0[entry.id] })?.element {
            let result = write(frame, of: entry, to: cached, moves: moves)
            // 只有元素作废了（窗口关了又开、App 重启）才重新找；对方不让改、没响应时再找一遍也一样。
            if result != .invalidUIElement { return result == .success }
            movedElements.withLock { _ = $0.removeValue(forKey: entry.id) }
        }
        guard let window = locate(entry) else { return false }
        // 按位置和大小猜出来的不记：下次位置变了可能就不是它。
        if axGetWindowID?(window) == CGWindowID(entry.id) {
            AXUIElementSetMessagingTimeout(window, 1)
            let cached = CachedElement(element: window)
            movedElements.withLock { elements in
                if elements.count >= 64 { elements.removeAll(keepingCapacity: true) }
                elements[entry.id] = cached
            }
        }
        return write(frame, of: entry, to: window, moves: moves) == .success
    }

    /// 找窗口的辅助功能元素。停在别的桌面上的窗口不在 App 报的窗口列表里，但它是 App 的主窗口 / 焦点窗口时
    /// 能从那两个属性拿到：只认编号完全对得上的。
    private static func locate(_ entry: Entry) -> AXUIElement? {
        let app = AXUIElementCreateApplication(entry.pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var raw: CFTypeRef?
        let listed = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
        if listed == .success, let windows = raw as? [AXUIElement],
           let window = findAXWindow(id: entry.id, in: windows, fallbackBounds: entry.bounds) { return window }
        // App 没响应：再问也是白等。
        guard listed != .cannotComplete else { return nil }
        for attribute in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, attribute as CFString, &value) == .success, let value,
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { continue }
            let window = value as! AXUIElement
            if axGetWindowID?(window) == CGWindowID(entry.id) { return window }
        }
        return nil
    }

    /// 此刻改不改得动它的位置和大小：拿不拿得到它的辅助功能元素。停在别的桌面上时常常拿不到，切过去才行。
    /// 窗口没了也算拿得到（没什么可等的）。同步等辅助功能接口，别在主线程、连接队列上调。
    static func isReachable(id: UInt32) -> Bool {
        guard let entry = entry(id: id), entry.pid != ProcessInfo.processInfo.processIdentifier else { return true }
        if let cached = movedElements.withLock({ $0[id] })?.element, axGetWindowID?(cached) == CGWindowID(id) { return true }
        return locate(entry) != nil
    }

    /// 窗口在眼前的桌面上（没最小化、没停在别的桌面），而且改得动。窗口没了也算。同步等辅助功能接口。
    static func isWithinReach(id: UInt32) -> Bool {
        guard entry(id: id) != nil else { return true }
        return onScreenEntries().contains { $0.id == id } && isReachable(id: id)
    }

    /// 窗口此刻是不是系统的全屏（自己占一个桌面，挪不动）。同步等辅助功能接口。
    static func isNativeFullScreen(id: UInt32) -> Bool {
        guard let entry = entry(id: id), entry.pid != ProcessInfo.processInfo.processIdentifier,
              let window = locate(entry) else { return false }
        return readFullScreen(of: window) == true
    }

    /// 一个 App 自己认为键盘该给哪扇窗口。最多等 50 ms；读不到返回 nil。
    static func focusedWindow(ofPID pid: pid_t) -> UInt32? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return axGetWindowID?(value as! AXUIElement)
    }

    /// 位置、大小有一样写成了就算成功；都没成返回最后一次的错误。
    private static func write(_ frame: CGRect, of entry: Entry, to window: AXUIElement, moves: Bool) -> AXError {
        var size = frame.size, origin = frame.origin
        guard let sizeValue = AXValueCreate(.cgSize, &size), let originValue = AXValueCreate(.cgPoint, &origin) else { return .failure }
        let sizeMatches = abs(entry.bounds.width - frame.width) <= 1 && abs(entry.bounds.height - frame.height) <= 1
        if moves && sizeMatches {
            return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, originValue)
        }
        let moved = moves ? AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, originValue) : .failure
        let resized = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        // 跨显示器还原时，尺寸受窗口当时所在屏幕约束：挪过去之后再设一遍。
        if moves { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue) }
        return moved == .success ? .success : resized
    }

    /// 等窗口的大小停下来（有的 App 改大小带动画）：连着两次读到一样的就算停了，最多约 0.5 秒。
    /// 已经是要的大小就不等：多数 App 在辅助功能调用返回时已经改完，系统窗口表最多晚几毫秒，先快看几眼
    /// （原先每次至少睡 50 ms，转屏、弹键盘时都白等这一下）。
    private static func settle(id: UInt32, target: CGRect) {
        for _ in 0..<4 {
            if let now = entry(id: id)?.bounds, matches(now, target) { return }
            usleep(6_000)
        }
        var last = entry(id: id)?.bounds
        for _ in 0..<10 {
            usleep(50_000)
            let now = entry(id: id)?.bounds
            if now == last { return }
            last = now
        }
    }

    static func matches(_ first: CGRect, _ second: CGRect) -> Bool {
        abs(first.minX - second.minX) <= 1 && abs(first.minY - second.minY) <= 1
            && abs(first.width - second.width) <= 1 && abs(first.height - second.height) <= 1
    }

    private static func frame(of window: AXUIElement) -> CGRect? {
        var position: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size,
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: point, size: extent)
    }
}

/// 按窗口采集时，一帧画面对应屏幕上哪一块、占视频帧多大一部分。
///
/// 2026-11-17 探针（macOS 27.2.1）：按窗口开的流输出尺寸不变；窗口改大小、弹出的菜单伸出窗口时，系统把新的范围
/// 等比缩进同一帧、靠左上角放，每帧带着 `contentRect`（内容在帧里的位置，点）、`contentScale`（缩了多少）、
/// `scaleFactor`（每点几个像素）、`screenRect`（窗口在屏幕上的位置，不含伸出去的菜单）。
nonisolated struct RemoteDesktopFrameGeometry: Equatable, Sendable {
    /// 画面对应的范围（全局坐标，点）。
    var bounds: CGRect
    /// 内容占视频帧的比例（0…1）。
    var contentFraction: CGSize
    /// 内容在视频帧内的左上角起点比例（0…1，通常为 0）。
    var contentOrigin: CGPoint = .zero

    static func whole(_ bounds: CGRect) -> RemoteDesktopFrameGeometry {
        RemoteDesktopFrameGeometry(bounds: bounds, contentFraction: CGSize(width: 1, height: 1), contentOrigin: .zero)
    }

    /// 由一帧附带的几何算出来。算不出（缺字段、尺寸为零）返回 nil。
    ///
    /// - Parameters:
    ///   - contentRect: 内容在帧里的位置（点，帧左上角为原点）。
    ///   - contentScale: 内容相对原大小缩了多少（1 = 没缩）。
    ///   - scaleFactor: 帧里每个点几个像素。
    ///   - screenRect: 窗口在屏幕上的位置（全局坐标，点）。
    ///   - frameSize: 帧的像素尺寸。
    ///   - unionOrigin: 当弹出菜单往窗口左方或上方伸出时，由同进程可见附属窗口算出的真实并集左上角。
    static func make(contentRect: CGRect, contentScale: CGFloat, scaleFactor: CGFloat, screenRect: CGRect,
                     frameSize: CGSize, unionOrigin: CGPoint? = nil) -> RemoteDesktopFrameGeometry? {
        guard contentRect.width > 0, contentRect.height > 0, contentScale > 0, scaleFactor > 0,
              frameSize.width > 0, frameSize.height > 0 else { return nil }
        let originFraction = CGPoint(x: min(1, max(0, contentRect.minX * scaleFactor / frameSize.width)),
                                     y: min(1, max(0, contentRect.minY * scaleFactor / frameSize.height)))
        // 只算完整盖住的像素：最后一行 / 列只盖住一部分时，剩下的是系统补的黑。
        func covered(_ points: CGFloat) -> CGFloat { (points * scaleFactor + 0.01).rounded(.down) }
        let fraction = CGSize(width: min(1 - originFraction.x, covered(contentRect.width) / frameSize.width),
                              height: min(1 - originFraction.y, covered(contentRect.height) / frameSize.height))
        guard fraction.width > 0, fraction.height > 0 else { return nil }
        // 内容原本多大（点）：窗口，或窗口加上伸出去的菜单。
        let size = CGSize(width: contentRect.width / contentScale, height: contentRect.height / contentScale)
        let origin = unionOrigin ?? screenRect.origin
        return RemoteDesktopFrameGeometry(bounds: CGRect(origin: origin, size: size),
                                          contentFraction: fraction,
                                          contentOrigin: originFraction)
    }

    /// 纯规则：当采集到的内容尺寸比主窗口 `screenRect` 大（有菜单、浮层或面板伸出窗口外）时，
    /// 结合同进程在屏幕上的附属窗口（`layer != 0` 的菜单/气泡，或挂在主窗口上的小面板）算出并集的真实左上角。
    /// 菜单往左或往上伸出时，`minX < screenRect.minX` 或 `minY < screenRect.minY`，修正后鼠标点击与裁剪不再错位。
    static func resolveUnionOrigin(screenRect: CGRect, capturedSize: CGSize,
                                   windowID: UInt32, siblings: [RemoteDesktopWindows.Entry]) -> CGPoint {
        guard capturedSize.width > screenRect.width + 1 || capturedSize.height > screenRect.height + 1 else {
            return screenRect.origin
        }
        var union = screenRect
        if let mainBounds = siblings.first(where: { $0.id == windowID })?.bounds,
           mainBounds.width <= capturedSize.width + 4, mainBounds.height <= capturedSize.height + 4 {
            union = mainBounds
        }
        let searchZone = union.insetBy(dx: -(capturedSize.width - union.width + 32),
                                       dy: -(capturedSize.height - union.height + 32))
        for other in siblings where other.id != windowID && other.alpha > 0.01 {
            let isPopup = other.layer != 0
            let isSmallSheet = other.layer == 0
                && other.bounds.width <= union.width && other.bounds.height <= union.height
                && other.bounds.width * other.bounds.height <= union.width * union.height * 0.85
                && union.intersects(other.bounds)
            guard (isPopup || isSmallSheet), searchZone.intersects(other.bounds) else { continue }
            let candidate = union.union(other.bounds)
            // 只纳入不会让并集超出 SCK 实际采集范围（留 4 点取整余量）的附属窗口，排除同进程无关的悬浮窗。
            if candidate.width <= capturedSize.width + 4, candidate.height <= capturedSize.height + 4 {
                union = candidate
            }
        }
        return union.origin
    }

    /// 取数版的 `resolveUnionOrigin`。采到的就是整扇窗口、只是系统报的可见范围缺了一截（停泊在屏外只露 1 点、
    /// 露头途中一半在屏外）时，起点就是窗口自己的左上角，只查它那一行；真有菜单、浮层伸出去才要整张窗口表。
    /// 露头途中可见范围每帧都变、缓存用不上，而整张表含所有藏起来的窗口（2026-12-22 探针：四百多扇，CPU 2.7 ms，
    /// 单查一扇 0.13 ms；系统忙时整张表要等近 20 ms，一帧都赶不上）。
    static func unionOrigin(screenRect: CGRect, capturedSize: CGSize, windowID: UInt32, ownerPID: pid_t?,
                            window: RemoteDesktopWindows.Entry?,
                            siblings: (pid_t) -> [RemoteDesktopWindows.Entry]) -> CGPoint {
        if let bounds = window?.bounds,
           abs(bounds.width - capturedSize.width) <= 1, abs(bounds.height - capturedSize.height) <= 1 {
            return bounds.origin
        }
        guard let pid = ownerPID ?? window?.pid else { return screenRect.origin }
        return resolveUnionOrigin(screenRect: screenRect, capturedSize: capturedSize, windowID: windowID, siblings: siblings(pid))
    }

    /// 和另一份差得够不够多、值得告诉主控端：位置只管注入，但尺寸差 1 点、占比差一行像素、起点差千分之二以上要通知主控端。
    /// 占比差一行也要说：没盖住的地方是黑的，主控端不知道就会在边上露出一条黑线。
    func differsVisibly(from other: RemoteDesktopFrameGeometry) -> Bool {
        abs(bounds.width - other.bounds.width) >= 1 || abs(bounds.height - other.bounds.height) >= 1
            || abs(contentFraction.width - other.contentFraction.width) >= 0.0001
            || abs(contentFraction.height - other.contentFraction.height) >= 0.0001
            || abs(contentOrigin.x - other.contentOrigin.x) >= 0.002
            || abs(contentOrigin.y - other.contentOrigin.y) >= 0.002
    }

    var update: RemoteDesktopGeometryUpdate {
        RemoteDesktopGeometryUpdate(width: bounds.width, height: bounds.height,
                                    contentWidth: contentFraction.width, contentHeight: contentFraction.height,
                                    contentX: contentOrigin.x > 0.001 ? Double(contentOrigin.x) : nil,
                                    contentY: contentOrigin.y > 0.001 ? Double(contentOrigin.y) : nil)
    }
}

/// 窗口模式开流时窗口没调成要的大小，要不要先不发画面、等调好（见 `RemoteHostConnection.awaitWindowFit`）。
///
/// 2026-11-25 真机（这台 Mac 接两块 2304×1296 点的外接屏，macOS 27.2）：锁屏 + 息屏时从手机接管 Claude 的窗口，
/// 要 1426×1003 点，日志「窗口要调成 1426×1003 点，实际 2304×1204」，调大小那一步连同提窗口只花了 37 ms——
/// 辅助功能接口当场就失败了（改成功的话要等窗口停稳，至少七十多毫秒）。同一时刻 Claude 那边先查了一次辅助功能授权、
/// 接着报了一条 AppKit 错误；锁屏期间这类错误每几秒一条，解锁（14:43:39）之后一条都没有了。
///
/// 2026-11-27 真机（同一台）：解锁后头一次调大小常常还是不成——16:15 那次窗口留着上一次连接调成的
/// 1426×514（手机键盘弹着时的大小），解锁后第一次只被挪了 1 点（1425×515），以前就此放弃、按实际大小放行，
/// 手机上下两大条黑边。所以解锁后再接着试 `unlockGrace` 这么久，都不成才放行。
nonisolated enum RemoteWindowFitWait {
    /// 解锁后还接着试多久（每 `RemoteHostConnection.windowFitPollInterval` 一次）。
    static let unlockGrace: Duration = .seconds(3)

    /// 要等：窗口不是要的大小、这次也没改动它，而 Mac 锁着屏，或者解锁还不到 `unlockGrace`
    /// （`unlockedFor` = 等着的这段里解锁多久了；nil = 这段里没锁过屏）。
    /// 改动过（App 有最小尺寸，只调到了最小）、本来就是这个大小、一直没锁屏（App 不让改，等也没用）都不等。
    static func mustWait(fit: CGSize, window: CGSize, resized: Bool, locked: Bool, unlockedFor: Duration? = nil) -> Bool {
        guard !resized, !fits(fit: fit, window: window) else { return false }
        if locked { return true }
        guard let unlockedFor else { return false }
        return unlockedFor < unlockGrace
    }

    /// 窗口已经是要的大小（差 1 点以内）。
    static func fits(fit: CGSize, window: CGSize) -> Bool {
        abs(window.width - fit.width.rounded()) <= 1 && abs(window.height - fit.height.rounded()) <= 1
    }

    /// 等着调大小时先报给主控端的那块范围：位置不动，大小是要调成的，像素按窗口所在屏幕的倍数算。
    static func announced(fit: CGSize, window: RemoteDesktopDisplay) -> RemoteDesktopDisplay {
        let scale = window.bounds.width > 0 ? CGFloat(window.pixelWidth) / window.bounds.width : 1
        let size = CGSize(width: fit.width.rounded(), height: fit.height.rounded())
        return RemoteDesktopDisplay(id: window.id, bounds: CGRect(origin: window.bounds.origin, size: size),
                                    pixelWidth: Int((size.width * scale).rounded()),
                                    pixelHeight: Int((size.height * scale).rounded()), windowID: window.windowID)
    }
}

/// 按窗口采集有两种采法，这里决定此刻用哪种。
///
/// - 跟着窗口采（`SCContentFilter(desktopIndependentWindow:)`）：系统把附属窗口（子窗口、菜单）也算进画面，只要有一扇伸出
///   窗口 1 个点，就把整帧缩小来容纳它，字全糊、内容也挪了位。Chrome 悬停链接时左下角的网址气泡正好往左、往下各伸 1 点，
///   鼠标每经过一个链接画面就抖一下。
/// - 框住采（`SCContentFilter(display:including:)` 加 `sourceRect`）：只采这扇窗和它的附属窗口，范围钉在屏幕上，伸出去的部分
///   切掉，窗口内容永远 1:1、一个像素都不动。2026-12-17 实测气泡反复进出，没有一帧糊或错位。
///
/// 试过跟着窗口采、再按窗口列表把画面挪回来：窗口列表和画面总差一两帧，Chrome 又每次新建气泡窗口，照样抖。
///
/// 平时框住采；菜单、弹出面板伸出去得多、切掉就看不全时才跟着窗口采。谁是附属窗口没有公开接口能查：菜单看层级；普通层级的
/// 先跟着窗口采一下，拿系统报出的并集大小和同进程的窗口对一遍，记住编号。
nonisolated struct RemoteWindowCapturePlanner: Equatable, Sendable {
    /// 伸出不超过这么多点的就切掉（气泡、阴影边），不用管它是谁。
    static let toleratedOverflow: CGFloat = 24
    /// 弹出菜单的窗口比看得见的菜单大一圈，是透明的阴影（2026-12-17 在 macOS 27.3 上量的：左右各 75 点、上下各 80 点）。
    /// 在标签栏上点右键，这圈边伸出窗口顶，菜单本身好好地在窗口里。
    private static let menuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
    private static let menuShadow = (x: 75.0, y: 80.0)
    /// 量出来的大小差这么多以内算对上。伸出的最小量是 1 点，要比它小。
    private static let sizeTolerance: CGFloat = 0.5

    /// 见过的、伸出窗口的同进程窗口：是不是附属窗口。
    private(set) var isAttached: [UInt32: Bool] = [:]

    /// 压在窗口上面、挨着它又伸出去的同进程窗口。附属窗口总在主窗口上面；`windows` 按最上面的在前排。
    private static func protruding(_ window: CGRect, id: UInt32,
                                   among windows: [RemoteDesktopWindows.Entry]) -> [RemoteDesktopWindows.Entry] {
        windows.prefix { $0.id != id }.filter { $0.bounds.intersects(window) && !window.contains($0.bounds) }
    }

    private static func overflow(_ bounds: CGRect, outside window: CGRect) -> CGFloat {
        max(window.minX - bounds.minX, window.minY - bounds.minY, bounds.maxX - window.maxX, bounds.maxY - window.maxY)
    }

    /// 有菜单、面板伸出去得多：要跟着窗口采。没见过的也算，让系统报一次大小才知道。
    func needsRoomForPopups(window: CGRect, id: UInt32, windows: [RemoteDesktopWindows.Entry]) -> Bool {
        !popups(window: window, id: id, windows: windows).isEmpty
    }

    /// 伸出去得多、切掉就看不全的菜单和面板。
    func popups(window: CGRect, id: UInt32, windows: [RemoteDesktopWindows.Entry]) -> [RemoteDesktopWindows.Entry] {
        Self.protruding(window, id: id, among: windows).filter {
            let isMenu = $0.layer == Self.menuLayer
            let visible = isMenu ? $0.bounds.insetBy(dx: Self.menuShadow.x, dy: Self.menuShadow.y) : $0.bounds
            guard !visible.isNull, Self.overflow(visible, outside: window) > (isMenu ? 4 : Self.toleratedOverflow) else { return false }
            return $0.layer != 0 || isAttached[$0.id] != false
        }
    }

    /// 跟着窗口采时量到的并集大小（点）。对得上就记下谁是附属窗口；对不上什么都不记。
    mutating func learn(captured: CGSize, window: CGRect, id: UInt32, windows: [RemoteDesktopWindows.Entry]) {
        let candidates = Self.protruding(window, id: id, among: windows)
        let known = candidates.filter { isAttached[$0.id] == true }
        let unknown = candidates.filter { isAttached[$0.id] == nil }
        guard !unknown.isEmpty else { return }
        let base = known.reduce(window) { $0.union($1.bounds) }
        for guess in [[], unknown] + unknown.map({ [$0] }) {
            let union = guess.reduce(base) { $0.union($1.bounds) }
            guard abs(union.width - captured.width) < Self.sizeTolerance,
                  abs(union.height - captured.height) < Self.sizeTolerance else { continue }
            for other in unknown { isAttached[other.id] = guess.contains { $0.id == other.id } }
            return
        }
    }

    /// 已经不伸出来的不记着：编号会被新窗口用上，也给判错的一次重来的机会。
    mutating func forgetStale(window: CGRect, id: UInt32, windows: [RemoteDesktopWindows.Entry]) {
        let present = Set(Self.protruding(window, id: id, among: windows).map(\.id))
        isAttached = isAttached.filter { present.contains($0.key) }
    }
}
