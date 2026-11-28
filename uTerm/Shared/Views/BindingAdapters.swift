import SwiftUI

// 视图里常用的几种绑定转换，两端共用。别在 body 里再手写 `Binding(get:set:)`。
//
// 可选值弹窗：直接用系统的 `alert(_:item:)` / `confirmationDialog(_:item:)` / `sheet(item:)`。
// 前两个在 Xcode 27 的 SDK 里是 `@export(implementation)`（实现编进调用方），
// 所在扩展标的是 iOS 15 / macOS 12，我们的 iOS 18 / macOS 26 都能用，不用自己把可选值转成 Bool。
// 缺一个：`alert(_ title: Text, item:actions:message:)`（`Text` 标题带说明）没有，标题改用 `String`
// （`StringProtocol` 那个重载按原样显示，不再查文案目录）或字面量。
// 下面只补 SDK 没有的：一个可选值分给几个弹窗、只读的可选值、存原始字符串的设置。

extension Binding {
    /// 同一个可选值分给几个呈现点（几个按钮各挂一个对话框）时，只让满足条件的那一个看到它。
    /// 写入（弹窗关掉时写 nil）照常落到源上。
    func only<Wrapped>(where isShown: @escaping @MainActor (Wrapped) -> Bool) -> Binding<Wrapped?>
    where Value == Wrapped? {
        Binding<Wrapped?>(get: { wrappedValue.flatMap { isShown($0) ? $0 : nil } },
                          set: { wrappedValue = $0 })
    }

    /// 模型只读（`private(set)`）的可选值配一个清掉它的方法时：读原值，弹窗关掉（写 nil）时调 `clear`。
    /// 写非 nil 不理：弹窗只会往回写 nil。
    init<Wrapped>(_ value: @autoclosure @escaping @MainActor () -> Wrapped?,
                  onDismiss clear: @escaping @MainActor () -> Void) where Value == Wrapped? {
        self.init(get: value, set: { if $0 == nil { clear() } })
    }
}

extension Binding where Value == String {
    /// 设置里存的是原始字符串、界面上要先按当前可选项解析成枚举时：读解析后的值，写回 `rawValue`。
    func resolved<T: RawRepresentable>(_ resolve: @escaping @MainActor (String) -> T) -> Binding<T>
    where T.RawValue == String {
        Binding<T>(get: { resolve(wrappedValue) }, set: { wrappedValue = $0.rawValue })
    }
}

nonisolated extension Set {
    /// 「某个成员在不在集合里」当开关用：`$settings.devices[contains: id]`。
    subscript(contains member: Element) -> Bool {
        get { contains(member) }
        set {
            if newValue { insert(member) } else { remove(member) }
        }
    }
}
