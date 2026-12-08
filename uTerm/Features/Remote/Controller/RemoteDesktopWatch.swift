import Foundation

/// 「允许并观看」：命令行里的程序操作某台配对过的 Mac 时，授权面板上点这个按钮 = 允许 + 在本机打开那台 Mac 的屏幕窗口，
/// 从旁观起步（只看画面，见 `RemoteDesktopSession.watchOnly`），窗口顶栏的「接管」才把它变成普通的远程桌面。
///
/// 这里只记「哪台 Mac 的屏幕窗口开着、是不是还在旁观」，并在授权结束时关掉还在旁观的那扇；点过「接管」的是人自己的
/// 会话了，不动。开窗口的入口由 App 在拿到 Scene 环境后装上（`openWindow`），窗口自己在出现 / 消失时来登记。
/// 一台 Mac 最多一扇屏幕窗口（`RemoteDesktopWindowID` 只有 macID），所以按 macID 记。
@MainActor
final class RemoteDesktopWatchRouter {
    static let shared = RemoteDesktopWatchRouter()

    enum Mode: Equatable {
        /// 只看：授权结束时窗口随之关掉。
        case watching
        /// 普通的远程桌面（原本就开着的，或旁观后点了「接管」）。
        case controlling
    }

    private struct Entry {
        var mode: Mode
        let token: UUID
        let close: @MainActor () -> Void
    }

    /// 开窗口（同一个 macID 再开会带出已有的那扇）。没装上时什么都不做。
    var openWindow: (@MainActor (RemoteDesktopWindowID) -> Void)?
    /// 开窗口前先把 App 拉到前面（面板不激活 App，窗口会开在别的 App 后面）。测试里换掉。
    var activate: @MainActor () -> Void = { UTermLifecycleDelegate.revealForNewWindow() }

    private var windows: [String: Entry] = [:]
    /// 点了「允许并观看」、窗口还没出来（等它出现时按旁观起步）。
    private var pendingWatch: Set<String> = []

    init() {}

    /// 那台 Mac 的屏幕窗口此刻的模式；没开为 nil。
    func mode(of macID: String) -> Mode? { windows[macID]?.mode }

    /// 授权面板上点了「允许并观看」。窗口已经开着：只带到前面，不改它的模式。
    func watch(macID: String) {
        if windows[macID] == nil { pendingWatch.insert(macID) }
        activate()
        openWindow?(RemoteDesktopWindowID(macID: macID))
    }

    /// 屏幕窗口出现：登记，并告诉它要不要从旁观起步。`close` 用来在授权结束时关掉它。返回的令牌交给 `windowClosed`。
    func windowOpened(macID: String, close: @escaping @MainActor () -> Void) -> (watching: Bool, token: UUID) {
        let watching = pendingWatch.remove(macID) != nil
        let token = UUID()
        windows[macID] = Entry(mode: watching ? .watching : .controlling, token: token, close: close)
        return (watching, token)
    }

    /// 旁观的窗口点了「接管」：之后就是人自己的远程桌面，授权结束也不关。
    func tookOver(macID: String) {
        windows[macID]?.mode = .controlling
    }

    /// 屏幕窗口关了。令牌对不上（同一台 Mac 已经开了新的一扇）就不动。
    func windowClosed(macID: String, token: UUID) {
        guard windows[macID]?.token == token else { return }
        windows[macID] = nil
    }

    /// 那台 Mac 的屏幕授权结束了（放掉、停止、闲置、调用方退出）：还在旁观的窗口关掉，接管过的不动。
    func grantEnded(macID: String) {
        pendingWatch.remove(macID)
        guard let entry = windows[macID], entry.mode == .watching else { return }
        AppLogger.notice("远程桌面：「\(macID)」的屏幕授权结束，关掉旁观窗口", category: RemoteLog.category)
        // 先摘掉再关：关窗口是异步的，紧接着换了调用方又点「允许并观看」时要开新的一扇，而不是去带出正在关的这扇。
        windows[macID] = nil
        entry.close()
    }
}
