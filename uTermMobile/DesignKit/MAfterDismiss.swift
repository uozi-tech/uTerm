import Foundation

/// 等一个弹层收完再做的事（打开下一个全屏页、弹重命名框 / 删除确认……）。
///
/// 别用固定延时（`asyncAfter(0.3)`）串弹层：主线程一忙，下一个弹层会在上一个还没收完时弹出、被系统丢掉。
/// 关弹层之前 `schedule`，在那个弹层的 `onDismiss` 里 `take()` 出来执行：系统确认收完了才跑，只跑一次。
///
/// 执行要写成 `let action = pending.take(); action?()`（或 `pending.take()?()`）：先取出、再在 `@State` 的写入
/// 结束之后执行，动作里再 `schedule` 下一件事也不会被这次写回覆盖。
struct MAfterDismiss {
    private var action: (() -> Void)?

    var isPending: Bool { action != nil }

    /// 记下要做的事；已有一件没做的就换成这件（最后一次操作为准）。
    mutating func schedule(_ action: @escaping () -> Void) {
        self.action = action
    }

    mutating func cancel() {
        action = nil
    }

    /// 取出并清空。弹层是用户自己划掉的、没记过事时返回 nil。
    mutating func take() -> (() -> Void)? {
        defer { action = nil }
        return action
    }
}
