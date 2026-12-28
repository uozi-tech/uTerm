import Foundation

/// uTerm 和界面扩展（`ToloUI.appex`）之间的约定。两边各编一份。
@objc protocol ToloUIRemote {
    /// 开始显示。`options` 是 JSON：`origin`、`appearance`（light / dark）、`locale`。只在第一次有效。
    func start(options: Data)
    func set(_ name: String, value: String?)
    func openSession(_ id: String)
}

@objc protocol ToloUIOwner {
    /// 登录失效了：再登一次，回 cookie（`tolo_session=…`）；登不上回 nil。
    func signIn(reply: @escaping @Sendable (String?) -> Void)
    /// 用户按了属于 uTerm 的快捷键，扩展先收到了。
    func pressed(_ characters: String, modifiers: UInt, keyCode: UInt16)
}
