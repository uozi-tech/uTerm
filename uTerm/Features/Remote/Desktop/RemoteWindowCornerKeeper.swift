import AppKit
import CoreGraphics
import Foundation

/// 一块显示器此刻的样子：范围、能放窗口的范围，和上面能单独挪的窗口（全局坐标，左上角原点，点）。
nonisolated struct RemoteCornerScene: Equatable, Sendable {
    struct Window: Equatable, Sendable {
        var id: UInt32
        var frame: CGRect
    }

    var screen: CGRect
    /// 去掉菜单栏和程序坞的范围。
    var usable: CGRect
    var windows: [Window]
}

/// 手机看着整块屏时，把落进手机屏幕圆角里的窗口挪开（规则见 `RemoteDesktopWindowCornerRoom`），没人看了放回原处。
///
/// 每半秒看一眼：新开的、被人拖进角里的窗口停稳后也让开。鼠标按着时不动，不和拖窗口的手抢。人自己挪过的窗口以新位置
/// 为准，结束时不再放回去。锁着屏时辅助功能改不动窗口，这时没放回去的交给 `RemoteHostServer.restoreWindowLater`。
@MainActor
final class RemoteWindowCornerKeeper {
    struct Key: Hashable {
        var connection: UUID
        var channel: UInt32
    }

    private struct Moved {
        var original: CGRect
        /// 请它去的位置，和它实际到的位置（App 有最小尺寸时不一样）。
        var requested: CGRect
        var placed: CGRect
    }

    static let interval: Duration = .milliseconds(500)
    /// 没人看之后等这么久才放回去：断线重连、换一路流时不来回挪。要短于虚拟屏拆掉前的宽限（`RemoteHeadlessDisplay.releaseGrace`）。
    var restoreGrace: Duration = .seconds(3)

    private weak var server: RemoteHostServer?
    private var claims: [Key: (display: UInt32, cuts: RemoteDesktopCornerCuts)] = [:]
    private var moved: [UInt32: Moved] = [:]
    /// 挪不动的窗口和当时的位置：位置没变就不再试。
    private var refused: [UInt32: CGRect] = [:]
    /// 每块屏上一眼看到的窗口位置。没有这块屏的记录 = 刚开始看。
    private var lastSeen: [UInt32: [UInt32: CGRect]] = [:]
    private var idleSince = ContinuousClock.now
    private var task: Task<Void, Never>?

    init(server: RemoteHostServer) { self.server = server }

    func update(_ key: Key, display: UInt32, cuts: RemoteDesktopCornerCuts) {
        guard !cuts.isEmpty else { return }
        if let old = claims[key], old == (display, cuts) { return }
        claims[key] = (display, cuts)
        refused.removeAll()
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run() }
    }

    func release(_ key: Key) {
        guard claims.removeValue(forKey: key) != nil, claims.isEmpty else { return }
        idleSince = .now
    }

    /// 服务停了：马上放回去，不等。
    func stop() {
        claims.removeAll()
        task?.cancel()
        task = nil
        guard !moved.isEmpty else { return }
        Task { await restoreAll() }
    }

    private func run() async {
        while !Task.isCancelled, server != nil {
            if !claims.isEmpty {
                await settle()
            } else if ContinuousClock.now - idleSince >= restoreGrace {
                await restoreAll()
                guard !Task.isCancelled else { return }
                if claims.isEmpty {
                    task = nil
                    return
                }
            }
            try? await Task.sleep(for: Self.interval)
        }
    }

    private func settle() async {
        guard let environment = server?.desktopEnvironment, !environment.isScreenLocked() else { return }
        let displays = Dictionary(claims.values.map { ($0.display, $0.cuts) }, uniquingKeysWith: { $0.union($1) })
        lastSeen = lastSeen.filter { displays[$0.key] != nil }
        for (display, cuts) in displays {
            guard let scene = await environment.cornerScene(display) else { continue }
            let before = lastSeen[display]
            var seen: [UInt32: CGRect] = [:]
            for window in scene.windows {
                guard !Task.isCancelled, !claims.isEmpty else { return }
                // 刚出现、正在动的先不碰，下一眼还在原处才算停稳。
                let steady = before.map { $0[window.id].map { RemoteDesktopWindows.matches($0, window.frame) } ?? false } ?? true
                seen[window.id] = await place(window, steady: steady, in: scene, cuts: cuts)
            }
            lastSeen[display] = seen
        }
    }

    /// 看一扇窗口要不要挪，返回它现在的位置。
    private func place(_ window: RemoteCornerScene.Window, steady: Bool, in scene: RemoteCornerScene,
                       cuts: RemoteDesktopCornerCuts) async -> CGRect {
        let id = window.id, frame = window.frame
        guard let server else { return frame }
        let record = moved[id].flatMap { RemoteDesktopWindows.matches($0.placed, frame) ? $0 : nil }
        // 正单独看着的窗口由那条流管大小。
        guard steady || record != nil, !server.hasActiveWindowStream(windowID: id),
              !(refused[id].map { RemoteDesktopWindows.matches($0, frame) } ?? false) else { return frame }
        // 上次结束时锁着屏没放回去的：原位是那时记下的，不是现在这个。
        let pending = server.pendingWindowRestores[id].flatMap {
            scene.screen.contains(CGPoint(x: $0.midX, y: $0.midY)) ? $0 : nil
        }
        let original = record?.original ?? pending ?? frame
        let wanted = RemoteDesktopWindowCornerRoom.adjusted(original, on: scene.screen, usable: scene.usable, cuts: cuts)
        guard let target = wanted ?? record?.original else {
            // 本来就没被切到，或者人已经把它挪到了别处：不归这里管了。
            moved[id] = nil
            return frame
        }
        if let record, RemoteDesktopWindows.matches(record.requested, target) { return frame }
        var placed = frame
        if !RemoteDesktopWindows.matches(target, frame) {
            guard let after = await server.desktopEnvironment.placeWindow(id, target),
                  !RemoteDesktopWindows.matches(after, frame) else {
                refused[id] = frame
                return frame
            }
            placed = after
            AppLogger.info("远程桌面：窗口让开屏幕圆角，(\(Int(frame.minX)), \(Int(frame.minY))) \(Int(frame.width))×\(Int(frame.height))"
                           + " → (\(Int(after.minX)), \(Int(after.minY))) \(Int(after.width))×\(Int(after.height))",
                           category: RemoteLog.category)
        }
        _ = server.takePendingWindowRestore(id)
        moved[id] = Moved(original: original, requested: target, placed: placed)
        return placed
    }

    private func restoreAll() async {
        guard let server else { return }
        let environment = server.desktopEnvironment
        let windows = moved
        moved.removeAll()
        refused.removeAll()
        lastSeen.removeAll()
        for (id, record) in windows {
            // 窗口关了、人自己挪过、虚拟屏拆掉时被系统搬走的，都不动。
            guard let now = environment.window(id)?.display.bounds, RemoteDesktopWindows.matches(now, record.placed),
                  !server.hasActiveWindowStream(windowID: id) else { continue }
            if await !environment.restoreWindow(id, record.original) {
                server.restoreWindowLater(id, frame: record.original)
            }
        }
    }
}

extension RemoteDesktopWindows {
    /// 这块屏上此刻能单独挪的窗口。鼠标左键按着（多半正拖着窗口）、屏不在了返回 nil。
    @MainActor static func cornerScene(displayID: UInt32) async -> RemoteCornerScene? {
        guard !CGEventSource.buttonState(.combinedSessionState, button: .left),
              let primary = NSScreen.screens.first,
              let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
              }) else { return nil }
        // AppKit 左下角原点 → 全局坐标左上角原点。
        let visible = screen.visibleFrame, height = primary.frame.height
        let usable = CGRect(x: visible.minX, y: height - visible.maxY, width: visible.width, height: visible.height)
        let bounds = CGDisplayBounds(displayID)
        return await Task.detached {
            let listed = Set(list(.onScreen).map(\.id))
            let windows = onScreenEntries().filter {
                listed.contains($0.id) && bounds.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY))
            }
            return RemoteCornerScene(screen: bounds, usable: usable,
                                     windows: windows.map { .init(id: $0.id, frame: $0.bounds) })
        }.value
    }

    /// 把窗口挪到（必要时缩到）`frame`，返回它实际到的位置；窗口没了、改不动返回 nil。
    static func placed(id: UInt32, at frame: CGRect) async -> CGRect? {
        await Task.detached { place(id: id, frame: frame) ? entry(id: id)?.bounds : nil }.value
    }
}
