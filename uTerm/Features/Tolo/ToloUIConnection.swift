import Foundation

/// uTerm 和界面扩展（`ToloUI.appex`）之间的约定。两边各编一份。
/// XPC 在自己的线程上调，所以都不归主线程：漏了 `nonisolated`，第一次请求登录 uTerm 就会崩溃。
@objc nonisolated protocol ToloUIRemote {
    /// 开始显示。`options` 是 JSON：`origin`、`appearance`（light / dark）、`locale`，和给界面的几样 `params`。只在第一次有效。
    func start(options: Data)
    func set(_ name: String, value: String?)
    func openSession(_ id: String)
    /// 选中包含这个目录的项目，新会话开在那里；没有对应的项目就什么也不做。
    func openDirectory(_ path: String)
    /// 告诉界面一件事，`data` 是 JSON（`ToloNativeView.Event`）。
    func tell(_ event: String, data: Data)
    /// 登录过的服务器（JSON：`[{id, name}]`），头像菜单里列。
    func showServers(_ list: Data)
    /// 把没发出去的存好；存好了才回。
    func save(reply: @escaping @Sendable () -> Void)
    /// 自己在哪个 App 里（`…/Contents/Extensions/ToloUI.appex`）。标识相同的 App 有两份时，系统可能给来另一份的。
    func location(reply: @escaping @Sendable (String) -> Void)
    /// 画面里有没有东西：进程活着、画面空白时为 false。
    func isDrawn(reply: @escaping @Sendable (Bool) -> Void)
    #if DEBUG
    /// 自检（`ToloSelfCheck`）：往输入框里打一句，`sends` 时再按回车；`text` 为空只看画面。
    /// 回：打进去没有、几种颜色、画面、输入框里的字。
    func inspect(typing text: String?, sends: Bool, reply: @escaping @Sendable (Bool, Int, Data?, String) -> Void)
    /// 自检：按界面上叫这个名字的按钮（含弹出的菜单），为空只看。回：按到了没有、看得到的文字、能按的按钮。
    func press(_ label: String?, reply: @escaping @Sendable (Bool, [String], [String]) -> Void)
    #endif
}

@objc nonisolated protocol ToloUIOwner {
    /// 登录失效了：再登一次，回 cookie（`tolo_session=…`）；登不上回 nil。
    func signIn(reply: @escaping @Sendable (String?) -> Void)
    /// 请 uTerm 做一件事（`ToloAppCall`）。`data` 是 JSON。
    func call(_ name: String, data: Data, reply: @escaping @Sendable (Bool) -> Void)
    /// 用户按了属于 uTerm 的快捷键，扩展先收到了。
    func pressed(_ characters: String, modifiers: UInt, keyCode: UInt16)
}
