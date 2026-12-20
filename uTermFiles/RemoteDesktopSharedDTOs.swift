import Foundation

/// 远控桌面协议与独立窗口代理进程（`uTermWindowProxy`）共用的光标与系统菜单栏 DTO。
///
/// 放在 `uTermFiles`（与 `RemotePopupOverlay.swift` 一样同时编进主程序、iOS、远控进程和窗口代理），
/// 避免 `RemoteDesktopProtocol` 与 `WindowProxyProtocol` 重复定义结构体并在每次回调里逐字段拷贝。

/// Mac → 主控端：光标此刻的样子（I 形、调整大小的箭头…）。图是 PNG，尺寸与热点都按点算。
nonisolated struct RemoteDesktopCursorImage: Codable, Equatable, Sendable {
    var png: Data
    var width: Double
    var height: Double
    var hotX: Double
    var hotY: Double
}

/// 主控端 → Mac：拉取投影窗口所属 App 的顶部系统菜单栏，或按 `path` 懒加载某一级子菜单（`desktopMenuRequest`，桌面通道）。
nonisolated struct RemoteDesktopMenuRequest: Codable, Equatable, Sendable {
    /// nil = 拉取顶层菜单栏 + 第一层子菜单；非 nil = 仅拉取指定 `path` 对应的子菜单内容。
    var path: [Int]? = nil
}

/// 远端 App 系统菜单栏里的单条菜单项（含快捷键、勾选态与子菜单标记）。
nonisolated struct RemoteDesktopMenuItem: Codable, Equatable, Sendable {
    var title: String
    /// 从 `AXMenuBar` 根开始的 `AXChildren` 索引路径（如 `[2, 0]` = 第 2 个顶层菜单「文件」下的第 0 项）。
    var path: [Int]
    var enabled: Bool = true
    var isSeparator: Bool = false
    var checked: Bool = false
    /// 快捷键字符（小写，如 `"n"`、`"s"`、`","`），无快捷键为 nil。
    var keyEquivalent: String? = nil
    /// AppKit 修饰键位掩码：`1 = Shift, 2 = Option, 4 = Control, 8 = Command`。
    var modifiers: UInt32 = 0
    /// 是否拥有未展开的深层子菜单（划过时按需发 `desktopMenuRequest(path:)` 拉取）。
    var hasSubmenu: Bool = false
    var children: [RemoteDesktopMenuItem]? = nil
}

/// Mac → 主控端：远端 App 顶部系统菜单栏（或某一级子菜单）的快照（`desktopMenuSnapshot`，桌面通道）。
nonisolated struct RemoteDesktopMenuSnapshot: Codable, Equatable, Sendable {
    var appName: String
    /// nil = 整条顶层菜单栏；非 nil = 针对该路径子菜单的增量回填。
    var path: [Int]? = nil
    var items: [RemoteDesktopMenuItem]
}

/// 主控端 → Mac：原地触发远端 App 菜单栏里的某一项（`desktopMenuInvoke`，桌面通道）。
nonisolated struct RemoteDesktopMenuInvoke: Codable, Equatable, Sendable {
    var path: [Int]
    /// 校验标题与点击时一致，避免动态菜单项移位导致误点。
    var expectedTitle: String
}
