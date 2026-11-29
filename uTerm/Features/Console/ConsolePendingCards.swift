import Foundation
import Observation

/// 聊天往下翻过去了、上面还有等你处理的卡片：聊天顶部的「待你处理 ↑」按这个显示、点了跳到哪一张（两端共用）。
///
/// 等你处理 = 计划卡片里还有「待批准」的项、权限请求还没答。不按「看没看过」算：看过但没处理的卡片照样要回去点，
/// 处理完了就不再算（2026-11-29 用户要的：上方有未读卡片时要有地方引导过去）。
nonisolated enum ConsolePendingCards {
    static func needsAction(_ item: ConsoleChatItem) -> Bool {
        switch item.kind {
        case .plan:
            guard let plan = item.plan else { return false }
            return ConsoleCopy.handledCount(plan, states: item.itemStates) < plan.items.count
        case .permission:
            return item.permission != nil && item.verdict == nil
        default:
            return false
        }
    }

    /// 排在看得见的第一条前面、等你处理的卡片，离视口近的在前（点一下到最近的那张，处理完再点到再上面一张）。
    /// 一条都看不见（还没排版、空聊天）时为空。
    static func above(in items: [ConsoleChatItem], visible: Set<String>) -> [String] {
        guard let first = items.firstIndex(where: { visible.contains($0.id) }) else { return [] }
        return items[..<first].reversed().filter(needsAction).map(\.id)
    }
}

/// 视口里看得见的几条（每行的 `onScrollVisibilityChange` 报进来）。单独一个对象：只有读它的「待你处理」胶囊跟着重画，
/// 滚动时不让整份聊天的 body 一行出现一次就重算一遍。
///
/// 不用 `scrollTargetLayout` + `onScrollTargetVisibilityChange`：加上之后懒栈往回翻时行高要重量，文档高度一路变
/// （`ConsoleChatScrollTests.testScrollingBackKeepsTheDocumentHeight` 红）。
@Observable
final class ConsoleVisibleRows {
    private(set) var ids: Set<String> = []

    func set(_ id: String, visible: Bool) {
        if visible { ids.insert(id) } else { ids.remove(id) }
    }
}
