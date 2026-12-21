import Foundation

/// 一个终端窗口的身份。SSH 标签与本机标签混在同一个窗口里（`TerminalWindowModel`），标签条在标题栏里。
///
/// 窗口**不绑定单台服务器**：不同标签可以连不同主机、也可以是本机 shell，「在终端中打开」把主机作为新标签送进
/// 已有窗口（`TerminalWindowRouter`），新开本机终端同理（`LocalShellWindowRouter`）。下面几个可选字段只说明
/// 窗口**第一次出现时**开什么标签：
/// - `serverID`：连这台主机（字段名沿用旧版，旧数据照样能解）；
/// - `firstPaneID`：第一个标签的会话 id 预先定好（手机、命令行按它等会话登记），主机与本机 shell 都用；
/// - `directory`：没有 `serverID` 时开一个本机 shell，开在这个目录；
/// - `macID`：接管这台配对的 Mac 的终端（`RemoteMacDirectory.Mac.id`）；
/// - `isStandaloneCLI`：`utermctl terminal open` 单独开出来的临时终端窗口，不领接回会话、也不登记进共享标签路由。
/// 都没有时窗口里只有接回来的会话。
///
/// 相等与哈希只看 `id`：SSH 与本机两个恢复器各自按同一个窗口 id 请求开窗口时，第二次落到已经开着的那个窗口上。
nonisolated struct TerminalWindowID: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    var serverID: UUID?
    var firstPaneID: UUID?
    var directory: String?
    var macID: String?
    /// `utermctl terminal open` 独立开窗标记（可选以保持旧 JSON 的 `Codable` 向后兼容）。
    var isStandaloneCLI: Bool? = nil

    var isTransientCLIWindow: Bool { isStandaloneCLI == true }

    init(id: UUID, serverID: UUID, firstPaneID: UUID? = nil, isStandaloneCLI: Bool = false) {
        self.id = id
        self.serverID = serverID
        self.firstPaneID = firstPaneID
        self.isStandaloneCLI = isStandaloneCLI ? true : nil
    }

    init(id: UUID, firstPaneID: UUID? = nil, directory: String? = nil) {
        self.id = id
        self.firstPaneID = firstPaneID
        self.directory = directory
    }

    init(id: UUID, macID: String) {
        self.id = id
        self.macID = macID
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// 本机终端原来单独一种窗口，现在和 SSH 终端是同一种窗口。
typealias LocalShellWindowID = TerminalWindowID
