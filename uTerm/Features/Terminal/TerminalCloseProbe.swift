import Foundation

/// 关终端标签前的「前台还有没有程序在跑」探测（macOS / iOS 共用）。
///
/// 只管探测和防重复；确认弹窗的形式（mac 的 NSAlert、iOS 的确认框状态）留在各端。
@MainActor
final class TerminalCloseProbe {
    /// 正在探测（含探测完、调用方还在拿主意）的会话。探测要走一趟网络，连按关闭不重复发起。
    private var probing: Set<AnyHashable> = []

    init() {}

    /// 这个会话是不是正在探测。
    func isProbing(_ id: some Hashable) -> Bool { probing.contains(AnyHashable(id)) }

    /// 探测一次，把结果交给 `then`：`nil` = 没有在跑的程序，直接关；否则按这条提示问用户。
    /// `tabName` 是标签上显示的名字，写进提示里（见 `TerminalActivity.closePrompt(tabName:)`）。
    /// 同一个 `id` 已经在探测时什么都不做，返回 false。`then` 执行期间 `id` 仍算在探测中
    /// （mac 的确认 sheet 开着时再按 ⌘W 不会叠第二个）。
    @discardableResult
    func probe(_ id: some Hashable,
               tabName: String? = nil,
               activity: () async -> TerminalActivity,
               then decide: (TerminalClosePrompt?) async -> Void) async -> Bool {
        let key = AnyHashable(id)
        guard probing.insert(key).inserted else { return false }
        defer { probing.remove(key) }
        let result = await activity()
        await decide(result.closePrompt(tabName: tabName))
        return true
    }

    /// 关标签前问后端：前台还有没有程序在跑。没连上就没有程序可中断。
    ///
    /// `alternateScreen` 在探测回来之后才读：探测要走一趟网络，期间程序可能已经切了屏。
    static func foregroundActivity(
        connected: Bool,
        backend: (any TerminalBackend)?,
        alternateScreen: () -> Bool
    ) async -> TerminalActivity {
        guard connected, let backend else { return .idle }
        let probed = await backend.foregroundActivity()
        return probed.resolved(alternateScreen: alternateScreen())
    }
}

/// 关标签前要问的「前台还有没有程序在跑」，提前探好（Mac 上 ⌘ 一按下就开始，见 `GhosttySurfaceView.onCommandKeyDown`）：
/// 远程终端问一次要在服务器上另开通道跑 `ps`，几个往返，⌘W 时结果往往已经在了，不用再等。
///
/// 结果连同探测开始时终端的样子（`Stamp`）一起记下，之后终端不变就一直能用：前台换程序得有人往里写东西，
/// 程序退出 shell 总要打印提示符，换了连接就更不是同一回事了。变了就作废、重新探。
@MainActor
final class TerminalActivityPrefetch {
    struct Stamp: Equatable {
        /// 往终端里写过几次（`TerminalInputSink.writeCount`）。
        var writes: Int
        /// 影子终端吃过的输出字节数。
        var outputBytes: Int
        /// 连接的代次（`TerminalOutputPump.generation`）。
        var connection: Int
    }

    private var stamp: Stamp?
    private var task: Task<TerminalActivity, Never>?
    private var finished = true

    init() {}

    /// 提前探一次。这个样子已经探过（或正在探）就不再发；上一趟还在路上也不发——按 ⌘ 是人手的频率，
    /// 输出不停的终端每按一次样子都变了，不限的话会在同一条连接上叠好几条探测通道。
    func prefetch(_ stamp: Stamp, probe: @escaping @MainActor () async -> TerminalActivity) {
        guard finished, stamp != self.stamp else { return }
        start(stamp, probe: probe)
    }

    /// 这个样子的探测结果：提前探过就直接用（还在路上就等它），没有就现在探。
    func activity(_ stamp: Stamp, probe: @escaping @MainActor () async -> TerminalActivity) async -> TerminalActivity {
        if let task, stamp == self.stamp { return await task.value }
        return await start(stamp, probe: probe).value
    }

    @discardableResult
    private func start(_ stamp: Stamp, probe: @escaping @MainActor () async -> TerminalActivity) -> Task<TerminalActivity, Never> {
        finished = false
        let task = Task { @MainActor [weak self] in
            let result = await probe()
            if let self, self.stamp == stamp { self.finished = true }
            return result
        }
        self.stamp = stamp
        self.task = task
        return task
    }
}
