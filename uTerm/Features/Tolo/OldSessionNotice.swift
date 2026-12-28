import AppKit

/// 旧 Code 的会话在这台 Mac 上已经没有界面了：还在跑的会话的通知（iPhone 起的、升级前留下的）点了之后说清楚去哪接着用。
@MainActor
enum OldSessionNotice {
    static func show() {
        let alert = NSAlert()
        alert.messageText = String(localized: "这个会话不能在这台 Mac 上打开了")
        alert.informativeText = String(localized: "这台 Mac 的 Code 已换成 Tolo。会话还在运行，记录也留着，可以在 iPhone 的 uTerm 里继续、批准或结束它。")
        alert.addButton(withTitle: String(localized: "好"))
        if ToloEntry.isOffered { alert.addButton(withTitle: ToloEntry.title) }
        if alert.runModal() == .alertSecondButtonReturn { ToloEntry.open() }
    }
}
