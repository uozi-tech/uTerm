import AppKit
import CoreGraphics
import Darwin
import Foundation
import QuartzCore
import os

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
    ProxyInteractionRules.disablePressAndHold()
    let app = NSApplication.shared
    let delegate = WindowProxyAppDelegate(appName: appName, macName: macName)
    app.delegate = delegate
    app.run()
}

MainActor.assumeIsolated {
    runProxyApp()
}
