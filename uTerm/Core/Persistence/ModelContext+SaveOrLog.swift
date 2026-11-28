import Foundation
import SwiftData

extension ModelContext {
    /// 存盘，失败只记日志、不抛。给存不进去也没有界面可以退回的写操作用（点一下置顶、拖一下排序、启动时的补建）：
    /// 改动还留在上下文里，SwiftData 的自动保存或下一次操作会再试。要提示用户或要撤回改动的地方自己 `do/catch`。
    /// - Parameter action: 日志里写「什么没存进去」，如「重命名分组」。
    /// - Returns: 存进去了没有（多数调用方不看）。
    @discardableResult
    nonisolated func saveOrLog(_ action: @autoclosure () -> String, category: String = "persistence") -> Bool {
        do {
            try save()
            return true
        } catch {
            // 先求值：`AppLogger.error` 收的是逃逸的 autoclosure，不能直接捕获这个非逃逸的。
            let what = action()
            AppLogger.error("\(what)没存进去：\(error)", category: category)
            return false
        }
    }
}
