import AppKit
import UDesignKit

/// 会跟着数据刷新的一块界面：观察模型、收通知、弹提示框。设置页里是一组或几组设置，常用控件的接线在 `SettingsPage.swift`。
///
/// 被控进程（uTermRemoteHost）也编这个文件。
///
/// 子类在 `init` 里建好全部行，状态变了只改行上的值或 `isHidden`，不重建（输入框的焦点、滚动位置都留着）。
class SettingsSectionView: NSView {
    private var observations: [UDObservation] = []
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init() { super.init(frame: .zero) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func install(_ sections: [NSView]) {
        fill(with: UDDialogStack.group(sections, spacing: UDSettingsMetrics.groupSpacing))
    }

    /// 读到的 `@Observable` 属性变了就重跑，跟页面同寿命。
    final func observe(_ apply: @escaping @MainActor () -> Void) { observations.append(UDObservation(apply)) }

    /// 会建子视图时用：只跟踪 `read` 里读到的。
    final func observe<Value>(_ read: @escaping @MainActor () -> Value, apply: @escaping @MainActor (Value) -> Void) {
        observations.append(UDObservation(reading: read, apply: apply))
    }

    /// 同上，值真的变了才 `apply`：重建子视图的地方用它。读的是集合里的一项时，集合别处变了也会重读，不能跟着重建。
    final func observe<Value: Equatable>(distinct read: @escaping @MainActor () -> Value, apply: @escaping @MainActor (Value) -> Void) {
        var last: Value?
        observe(read) { value in
            guard value != last else { return }
            last = value
            apply(value)
        }
    }

    /// 同上，跳过第一次：只关心「变了」。
    final func observe<Value: Equatable>(changes read: @escaping @MainActor () -> Value, apply: @escaping @MainActor (Value) -> Void) {
        var isFirst = true
        observe(distinct: read) { value in
            if isFirst { isFirst = false } else { apply(value) }
        }
    }

    final func on(_ name: Notification.Name, _ action: @escaping @MainActor () -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated(action)
        })
    }

    final func on(_ name: Notification.Name, userInfo action: @escaping @MainActor ([AnyHashable: Any]) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
            nonisolated(unsafe) let info = note.userInfo ?? [:]
            MainActor.assumeIsolated { action(info) }
        })
    }

    // MARK: - 提示框

    final func present(_ alert: NSAlert, _ completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void = { _ in }) {
        guard let window else { return }
        alert.beginSheetModal(for: window, completionHandler: completion)
    }

    /// 出错说明，只有一个「好」。
    final func explain(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "好"))
        present(alert)
    }

    /// 破坏性的动作不接回车：回车仍是「取消」，免得误按。
    final func confirm(_ title: String, _ message: String, action: String, destructive: Bool = false, run: @escaping @MainActor () -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let button = alert.addButton(withTitle: action)
        let cancel = alert.addButton(withTitle: String(localized: "取消"))
        if destructive {
            button.hasDestructiveAction = true
            button.keyEquivalent = ""
            cancel.keyEquivalent = "\r"
        }
        present(alert) { if $0 == .alertFirstButtonReturn { run() } }
    }

    /// 问一个名字；空着点确定不算。
    final func ask(_ title: String, placeholder: String, text: String = "", action: String, run: @escaping @MainActor (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: String(localized: "取消"))
        let field = NSTextField(string: text)
        field.placeholderString = placeholder
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        field.setAccessibilityLabel(placeholder)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        present(alert) { if $0 == .alertFirstButtonReturn, !field.stringValue.isEmpty { run(field.stringValue) } }
    }

    /// 盖在整块内容上的删除确认（管理窗口用）；点「取消」、按 esc 都收起。
    final func confirmDeletion(_ title: String, _ message: String, run: @escaping @MainActor () -> Void) {
        weak var shown: UDModalView?
        let modal = UDModalView.confirm(title: title, message: message, width: 400, onCancel: { shown?.removeFromSuperview() }) {
            shown?.removeFromSuperview()
            run()
        }
        shown = modal
        fill(with: modal)
    }
}
