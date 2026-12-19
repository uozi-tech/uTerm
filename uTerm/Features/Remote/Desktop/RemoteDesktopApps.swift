import AppKit
import Foundation

/// 窗口模式里的「打开 App」在被控端要做的：列出装着的 App、取图标、打开一个并等它的窗口出来。
///
/// 远控进程带沙盒，这几样都能直接做，不用绕到无沙盒的辅助程序（2026-12-16 探针，macOS 27.3）：`/Applications`、
/// `/System/Applications` 默认可读，`~/Applications` 靠 entitlements 里的只读例外；`NSWorkspace` 打开别的 App 不受限，
/// `activates = false` 时窗口照样出来、Mac 的当前 App 不变。
nonisolated enum RemoteDesktopApps {
    /// 盘上的一个 App。
    struct Installed: Equatable, Sendable {
        /// 解开符号链接后的真实路径，和在跑的进程报的路径能直接比。
        var path: String
        var name: String
        var aliases: [String]
    }

    // MARK: - 列表

    /// 找 App 的目录，前面的优先。家目录取账户记录里的：沙盒里 `NSHomeDirectory()` 是容器。
    static var roots: [URL] {
        var paths = ["/Applications", "/System/Applications", "/System/Library/CoreServices/Applications"]
        if let home = getpwuid(getuid())?.pointee.pw_dir { paths.insert(String(cString: home) + "/Applications", at: 1) }
        return paths.map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    /// 扫一遍盘：每个目录本身，加它下面一层文件夹（「实用工具」、按厂商分的文件夹）。按名字排好。
    static func scan(_ roots: [URL] = roots) -> [Installed] {
        var seen = Set<String>()
        return roots.flatMap { root -> [URL] in
            let entries = directoryEntries(root)
            let folders = entries.filter { $0.pathExtension != "app" && $0.hasDirectoryPath }
            return (entries + folders.flatMap(directoryEntries)).filter { $0.pathExtension == "app" }
        }
        .map { URL(filePath: realPath($0), directoryHint: .isDirectory) }
        .compactMap { url in seen.insert(url.path).inserted ? installed(at: url) : nil }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 不用 `.skipsHiddenFiles`：`/Applications/Safari.app` 是个带隐藏标志的符号链接（真身在系统的 Cryptex 卷上），会漏掉。
    private static func directoryEntries(_ directory: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") }
    }

    /// 只在后台跑、没有界面的不列。读不出 Info.plist 的照列（iPhone App 的包里没有这一层）。
    private static func installed(at url: URL) -> Installed? {
        // 不用 `Bundle(url:)`：它按路径永久缓存，远控进程一跑好几天，App 更新后读到的还是旧的。
        let info = CFBundleCopyInfoDictionaryForURL(url as CFURL) as? [String: Any] ?? [:]
        if let background = info["LSBackgroundOnly"], (background as? NSNumber)?.boolValue == true
            || (background as? String) == "1" { return nil }
        let fileName = url.deletingPathExtension().lastPathComponent
        var name = (try? url.resourceValues(forKeys: [.localizedNameKey]))?.localizedName ?? fileName
        if name.hasSuffix(".app") { name.removeLast(4) } // 访达开着「显示所有文件扩展名」时带后缀
        var aliases: [String] = []
        for other in [fileName, info["CFBundleDisplayName"] as? String, info["CFBundleName"] as? String].compactMap(\.self)
        where other != name && !aliases.contains(other) { aliases.append(other) }
        return Installed(path: url.path, name: name, aliases: aliases)
    }

    @MainActor
    static func list() async -> [RemoteDesktopApp] {
        let installed = await Task.detached { scan() }.value
        var running: [String: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if let path = app.bundleURL.map(realPath) { running[path] = app }
        }
        return installed.map { app in
            let process = running[app.path]
            return RemoteDesktopApp(id: app.path, name: app.name, aliases: app.aliases.isEmpty ? nil : app.aliases,
                                    running: process != nil,
                                    menuBarOnly: process.flatMap { $0.activationPolicy == .regular ? nil : true },
                                    pid: process?.processIdentifier)
        }
    }

    private static func realPath(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    // MARK: - 图标

    /// 画一个要几毫秒到十几毫秒：画完一个让一次主线程，别让同在主线程上的流控等一整批。
    @MainActor
    static func icons(for ids: [String]) async -> [String: Data] {
        var icons: [String: Data] = [:]
        for id in ids where id.hasSuffix(".app") && FileManager.default.fileExists(atPath: id) {
            icons[id] = RemoteDesktopWindows.png(of: NSWorkspace.shared.icon(forFile: id),
                                                 pixels: RemoteDesktopWindows.iconPixels)
            await Task.yield()
        }
        return icons
    }

    // MARK: - 打开

    /// 打开 `id`（路径），等它的窗口出来。已经开着的 App 也走这里：系统会让它把窗口重新拿出来（关掉了窗口、
    /// 最小化着的）。
    @MainActor
    static func launch(id: String, activate: Bool) async throws -> RemoteDesktopWindowSummary? {
        let url = URL(filePath: id)
        return try await waitForWindow(activate: activate, open: { activate in
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = activate
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }, windows: {
            let pids = Set(NSWorkspace.shared.runningApplications
                .filter { $0.bundleURL.map(realPath) == id }
                .map(\.processIdentifier))
            guard !pids.isEmpty else { return [] }
            return RemoteDesktopWindows.listable(RemoteDesktopWindows.onScreenEntries().filter { pids.contains($0.pid) })
        })
    }

    struct WaitTiming: Sendable {
        var poll: Duration = .milliseconds(200)
        /// 没激活就打开、这么久还没有窗口：再激活着打开一次。窗口在别的桌面上、或 App 只在成为当前 App 时才建窗口。
        var activateAfter: Duration = .seconds(4)
        var limit: Duration = .seconds(15)
    }

    /// 打开并等窗口。同一个窗口连着两次都在最前才算数：有的 App 先闪一下启动画面再换成主窗口。
    ///
    /// 不等 `open` 返回就开始看窗口：第一次打开下载来的 App 时系统会先弹确认框，人点掉之前它一直不返回，
    /// 主控端不能跟着一直等。
    @MainActor
    static func waitForWindow(activate: Bool, timing: WaitTiming = WaitTiming(),
                              open: @escaping @MainActor (_ activate: Bool) async throws -> Void,
                              windows: @MainActor () -> [RemoteDesktopWindowSummary]) async throws -> RemoteDesktopWindowSummary? {
        let attempt = OpenAttempt()
        Task { do { try await open(activate) } catch { attempt.failure = error } }
        var activated = activate
        var candidate: UInt32?
        let start = ContinuousClock.now
        while ContinuousClock.now - start < timing.limit {
            try await Task.sleep(for: timing.poll)
            if let failure = attempt.failure { throw failure }
            let front = windows().first
            if let front, front.id == candidate { return front }
            candidate = front?.id
            if front == nil, !activated, ContinuousClock.now - start >= timing.activateAfter {
                activated = true
                Task { try? await open(true) }
            }
        }
        return windows().first
    }

    @MainActor private final class OpenAttempt {
        var failure: (any Error)?
    }
}
