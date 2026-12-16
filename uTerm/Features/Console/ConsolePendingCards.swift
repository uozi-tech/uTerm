import Foundation
import Observation
import SwiftUI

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

/// 懒栈白屏的兜底（2026-12-16 用户报：控制台有时整片空白，滚一下才出来，两端都有）。
///
/// 内容一变（来了新消息、切回聊天后头一次排版），懒栈会把没排过的行重新估一遍高度，总高度有时一下差出几千点
/// （Mac 上量到 31075 → 26530）。滚动位置被夹到新的底边，那一段懒栈一行都没实例化，也不会自己补：要等下一次滚动。
/// iOS 上重取一页、顶上掉了旧消息时也一样（Duo 上量到白着 40 帧，直到下一次内容变化）。
/// SwiftUI 这一层管不到，只能事后看：内容高度变了、或者最后一行被撤掉之后，有消息却一行都没排出来，就把滚动位置
/// 往上挪一屏再挪回来，懒栈照着新位置把行排出来。
///
/// 要挪一整屏，不是 1pt：iOS 上顶上删了几条之后，懒栈的总高度没减掉它们（Duo 上量到多出 1221pt），滚动位置停在
/// 多出来的那截空白里，挪 1pt、300pt 都还在空白里；挪一屏回到真有内容的地方，它才把行排出来、把总高度改对。
/// 挪完马上回去（跟着底部的回到新的底边），中间那一拍看不出来。
///
/// 「排出来了没有」看行的 `onAppear` / `onDisappear`（`rowAppeared` / `rowDisappeared`），不看
/// `ConsoleVisibleRows`：iOS 上白屏时行被撤掉，`onScrollVisibilityChange` 不报「看不见了」，那份会停在旧值。
///
/// 引用类型、视图用 `@State` 持有：偏移每帧都在变，放进 `@State` 的值里会让整份聊天每帧重算 body，
/// 懒栈重排又改高度，又触发检查，主线程转死。
@MainActor
final class ConsoleBlankGuard {
    /// 滚动视图此刻的偏移与可见区高度（`track(_:)`）。
    private(set) var offsetY: CGFloat = 0
    private(set) var viewportHeight: CGFloat = 0
    private var check: Task<Void, Never>?
    private var nudging = false
    /// 懒栈此刻排出来的行（含视口外预排的）。
    private var laidOut: Set<String> = []

    /// 视图的 `onScrollGeometryChange` 每次都报进来（只记两个数，不触发重画）。
    func track(_ geometry: ScrollGeometry) {
        offsetY = geometry.contentOffset.y
        viewportHeight = geometry.containerSize.height
    }

    /// 懒栈排出来过、还没撤掉的行有没有。
    var hasRows: Bool { !laidOut.isEmpty }
    func rowAppeared(_ id: String) { laidOut.insert(id) }
    /// 返回撤掉之后是不是一行都不剩了（这时也该看一眼，白屏不一定伴着内容高度变）。
    @discardableResult
    func rowDisappeared(_ id: String) -> Bool {
        laidOut.remove(id)
        return laidOut.isEmpty
    }

    /// 内容高度变了：等两拍（懒栈排完、行的出现与撤掉报上来）再看。
    /// - `isBlank`：那一刻有消息却一行都没排出来（`hasRows` 为假）。
    /// - `nudge`：把滚动位置挪到给的 y（往上一屏）。
    /// - `settle`：挪完之后回原处（跟着底部的就回到底边）。
    func contentChanged(isBlank: @escaping @MainActor () -> Bool,
                        nudge: @escaping @MainActor (CGFloat) -> Void,
                        settle: @escaping @MainActor (CGFloat) -> Void) {
        // 挪上去了、还没挪回来：挪上去那一下懒栈会改总高度，又报进来，别把挪回来那一步取消了。挪回来之后高度再变还会再看。
        guard !nudging else { return }
        check?.cancel()
        check = Task { [weak self] in
            try? await Task.sleep(for: Self.delay)
            guard let self, !Task.isCancelled, isBlank() else { return }
            let y = offsetY
            nudging = true
            defer { nudging = false }
            nudge(max(0, y - max(viewportHeight, 1)))
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled else { return }
            settle(y)
        }
    }

    func cancel() {
        check?.cancel()
        check = nil
        nudging = false
    }

    nonisolated static let delay: Duration = .milliseconds(32)
}
