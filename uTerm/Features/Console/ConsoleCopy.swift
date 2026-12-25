import Foundation
import SwiftUI

/// 控制台在界面上的说法（两端共用：Mac 的 Code 标签页、设备上看配对的 Mac 的控制台）。颜色各端按 `Tone` 取。
nonisolated enum ConsoleCopy {
    enum Tone: Sendable {
        /// `neutral` 是正文次一级（还要你处理的），`secondary` 再淡一档，`muted` 最淡。
        case accent, success, warning, danger, neutral, secondary, muted
    }

    /// 没说是谁时的称呼（旧版 Mac 不报，跑的都是 Claude）。
    static let defaultAgent = "Claude"

    /// 「插进这一轮」没插成时聊天里那一句。
    static var steerRefused: String {
        String(localized: "没能插进这一轮，这条照旧排着，做完再交", comment: "Bot 聊天：插进正在做的这一轮失败")
    }

    static func interrupted(agent: String) -> String {
        String(localized: "已打断 \(agent)，接着交排着的消息", comment: "Bot 聊天：用户在排着的消息上按了「打断」；参数是 Claude / Codex")
    }

    /// 控制台的状态。`connected`：Claude 在跑时聊天连没连上（桥接在 poll）。
    static func state(_ state: RemoteConsoleState, connected: Bool, working: Bool = false) -> String {
        switch state {
        case .running where working: String(localized: "正在处理…", comment: "Bot 的状态：正在做一轮")
        case .stopped: String(localized: "未运行", comment: "控制台状态")
        case .starting: String(localized: "正在启动…", comment: "控制台状态")
        case .running: connected ? String(localized: "待命", comment: "Bot 的状态：空着，随时能接话")
            : String(localized: "运行中，聊天未连上", comment: "控制台状态：Claude 在跑但桥接没连上")
        case .ended: String(localized: "Claude 已退出", comment: "控制台状态")
        case .failed: String(localized: "启动失败", comment: "控制台状态")
        }
    }

    static func stateTone(_ state: RemoteConsoleState, connected: Bool) -> Tone {
        switch state {
        case .running: connected ? .success : .warning
        case .starting: .warning
        case .failed: .danger
        case .stopped, .ended: .muted
        }
    }

    /// 计划卡片上一项的状态（`ConsoleWire.ItemStatus`）。`choice`：要在几样里选一样的项；`answered`：没按选项、
    /// 自己写了答复（`ConsoleItemState.answer`）。
    static func itemStatus(_ status: String, contested: Bool, choice: Bool = false,
                           answered: Bool = false) -> (title: String, tone: Tone) {
        switch status {
        case ConsoleWire.ItemStatus.approved where answered:
            (String(localized: "已答复，待处理", comment: "计划项状态：没按选项、自己写了怎么处理，Claude 还没做"), .accent)
        case ConsoleWire.ItemStatus.approved where choice:
            (String(localized: "已选定，待执行", comment: "计划项状态：选了一个选项、Claude 还没做"), .accent)
        case ConsoleWire.ItemStatus.approved: (String(localized: "已批准，待执行", comment: "计划项状态"), .accent)
        case ConsoleWire.ItemStatus.inProgress:
            (String(localized: "执行中", comment: "计划项状态：批准过，Claude 正在做（交给了子代理、在等 CI）"), .accent)
        case ConsoleWire.ItemStatus.skipped: (String(localized: "已跳过", comment: "计划项状态"), .secondary)
        case ConsoleWire.ItemStatus.executed: (String(localized: "已执行", comment: "计划项状态"), .success)
        case ConsoleWire.ItemStatus.failed: (String(localized: "执行失败", comment: "计划项状态"), .danger)
        case ConsoleWire.ItemStatus.expired: (String(localized: "已过期", comment: "计划项状态"), .muted)
        case ConsoleWire.ItemStatus.superseded:
            (String(localized: "已转到新卡片", comment: "计划项状态：这一项挪到了后来的一张计划卡片上，这张上的不再算数"), .muted)
        case ConsoleWire.ItemStatus.pending:
            contested ? (String(localized: "有争议", comment: "计划项状态：验证有争议，不能直接批准"), .warning)
                : choice ? (String(localized: "待选择", comment: "计划项状态：等你在几个选项里选一个"), .neutral)
                : (String(localized: "待批准", comment: "计划项状态"), .neutral)
        default:
            // 以后的版本加的状态：照原样显示，不当成待批（不然又出按钮）。
            (status, .secondary)
        }
    }

    /// 一项是不是还在等你处理（卡片上出按钮）。
    static func isPending(_ status: String) -> Bool { status == ConsoleWire.ItemStatus.pending }

    /// 有争议、没有选项的项，按钮上面那一行：为什么没有「批准」、接下来会怎样。
    static func contestedItem(agent: String = defaultAgent) -> String {
        String(localized: "验证有争议，暂时不能批准。\(agent) 核实清楚后会解除，「批准」就会出现；你也可以点「其他」写下想法，或者跳过。",
               comment: "计划卡片：有争议的项（没有选项）上的说明")
    }

    // MARK: 改 / 撤回自己发过的消息

    static var editMessage: String { String(localized: "编辑", comment: "控制台聊天：改自己发过的一条消息") }
    static var recallMessage: String { String(localized: "撤回", comment: "控制台聊天：撤回自己发过的一条消息") }
    /// 排着的消息上的两个按钮。
    static var steerMessage: String { String(localized: "插进这一轮", comment: "控制台聊天：排着的消息，现在就交给 Claude 正在做的这一轮（引导）") }
    static func steerHelp(agent: String = defaultAgent) -> String {
        String(localized: "不等 \(agent) 做完，现在就把这条交给它，它边做边调整", comment: "控制台聊天：「插进这一轮」按钮的说明")
    }
    static var interruptMessage: String { String(localized: "打断", comment: "控制台聊天：排着的消息，停下 Claude 正在做的事、马上交这条") }
    static func interruptHelp(agent: String = defaultAgent) -> String {
        String(localized: "停下 \(agent) 正在做的事，马上把这条交给它", comment: "控制台聊天：「打断」按钮的说明")
    }
    static var editTitle: String { String(localized: "编辑消息", comment: "控制台聊天：改消息的编辑框标题") }
    static var saveEdit: String { String(localized: "保存", comment: "控制台聊天：改消息的编辑框，确认改动") }

    /// 编辑框下面那一行：Claude 会看到什么。
    static func editHint(receipt: String?, agent: String = defaultAgent) -> String {
        receipt == ConsoleWire.Receipt.read
            ? String(localized: "\(agent) 已经看过这条。改完会另外告诉它以新的为准，它已经做了的不会撤销。",
                     comment: "控制台聊天：改一条 Claude 已经看过的消息")
            : String(localized: "\(agent) 还没看到这条，交给它的会是改过的。",
                     comment: "控制台聊天：改一条 Claude 还没看到的消息")
    }

    /// 改过的消息时间旁的标记。
    static var edited: String { String(localized: "已编辑", comment: "控制台聊天：这条消息发出去以后改过") }

    /// 「已编辑」的提示：Claude 看到的是哪一份。
    static func editedDetail(afterRead: Bool, agent: String = defaultAgent) -> String {
        afterRead
            ? String(localized: "\(agent) 看过原来的，已告诉它以改过的为准", comment: "控制台聊天：已编辑的消息，改之前 Claude 已经看过")
            : String(localized: "\(agent) 只看到改过的", comment: "控制台聊天：已编辑的消息，改之前 Claude 还没看到")
    }

    /// 撤回的消息那一行。
    static func recalled(afterRead: Bool, agent: String = defaultAgent) -> String {
        afterRead
            ? String(localized: "你撤回了一条消息。\(agent) 已经看过，已告诉它不用管。",
                     comment: "控制台聊天：撤回了一条 Claude 已经看过的消息")
            : String(localized: "你撤回了一条消息，\(agent) 没有看到。", comment: "控制台聊天：撤回了一条 Claude 还没看到的消息")
    }

    /// 撤回后存进记录的文字：只给不认「撤回」的旧版设备看（新版按 `recalled` 画 `recalled(afterRead:)`）。
    static var recalledPlaceholder: String {
        String(localized: "（已撤回）", comment: "控制台聊天：撤回的消息在旧版设备上显示的文字")
    }

    /// 用户消息下面时间旁的那一点状态。nil = 不显示（Claude 的消息；旧桥接只知道取没取走、取走了就不显示）。
    /// `showsText` 为 false 时只画图标、文字作提示。
    static func delivery(delivered: Bool?, receipt: String?, steered: Bool? = nil, leftInTerminal: Bool? = nil,
                         dropped: Bool? = nil, agent: String = defaultAgent) -> (symbol: String, text: String, showsText: Bool, tone: Tone)? {
        if steered == true {
            return ("arrow.turn.down.right",
                    String(localized: "已插进 \(agent) 正在做的这一轮", comment: "控制台聊天：消息经引导敲进了终端、交给了正在做事的 Claude"),
                    true, .secondary)
        }
        if dropped == true {
            return ("exclamationmark.circle",
                    String(localized: "这条没有交给 \(agent)，请重新发送",
                           comment: "Bot 聊天：从旧版控制台迁来时还没交出去的消息"),
                    true, .warning)
        }
        if leftInTerminal == true, receipt != ConsoleWire.Receipt.read {
            return ("keyboard",
                    String(localized: "已粘贴进控制台的终端，还没发出",
                           comment: "控制台聊天：插进这一轮时粘贴进了终端的输入框，但没有按回车，等用户在终端里处理"),
                    true, .warning)
        }
        return switch receipt {
        case ConsoleWire.Receipt.read:
            ("checkmark", String(localized: "已读", comment: "控制台聊天：消息已经交给 Claude"), true, .secondary)
        case ConsoleWire.Receipt.queued:
            ("hourglass", String(localized: "\(agent) 完成当前任务后查看", comment: "控制台聊天：消息排着，等 Claude 这一轮做完"),
             true, .warning)
        default:
            delivered == false
                ? ("clock", String(localized: "还没交给 \(agent)", comment: "控制台聊天：消息排队中"), false, .muted)
                : nil
        }
    }

    /// 选项上「Claude 建议这个」的标记。
    static var recommended: String { String(localized: "建议", comment: "计划卡片：Claude 建议的那个选项上的标记") }

    /// 选过之后那一行。
    static func chosen(_ label: String) -> String {
        String(localized: "选了「\(label)」", comment: "计划卡片：选过的选项")
    }

    /// 「其他」：不批准、不按 Claude 给的选项，自己写怎么处理（要选的项是选项最后一行，别的项是「跳过」左边的按钮）。和文件权限、网络类型的「其他」不是一个意思，单独一个键。
    static var otherOption: String {
        String(localized: "console.plan.other", defaultValue: "其他", comment: "计划卡片：选项最后一行或按钮，点了自己写怎么处理这一项")
    }

    /// 「其他」下面那一行，也是输入框空着时的占位。
    static var otherOptionDetail: String {
        String(localized: "自己写怎么处理这一项", comment: "计划卡片：「其他」选项的说明，也是输入框的标题")
    }

    /// 输入框下面那一行：交出去之后会怎样。
    static func otherOptionHint(agent: String = defaultAgent) -> String {
        String(localized: "\(agent) 会按你写的处理这一项，做不了或有疑问会在聊天里说。", comment: "计划卡片：自己写答复的输入框下面的说明")
    }

    /// 自己写过答复之后，答复上面的小标题。
    static var ownAnswer: String { String(localized: "你的答复", comment: "计划卡片：没按选项、自己写的答复") }

    /// 带选项的项有争议时，选项下面那一行。
    static func contestedChoice(agent: String = defaultAgent) -> String {
        String(localized: "验证有争议，暂时不能选。\(agent) 核实清楚后会解除；你也可以在聊天里说明，或者跳过。",
               comment: "计划卡片：有争议的项，选项按钮不能按")
    }

    /// 权限确认答过之后那一行（`ConsoleChatItem.verdict`）。
    static func permissionVerdict(_ verdict: String, tool: String) -> String {
        switch verdict {
        case "allow": String(localized: "已允许 \(tool)", comment: "控制台：权限确认的结果")
        case "deny": String(localized: "已拒绝 \(tool)", comment: "控制台：权限确认的结果")
        default: String(localized: "\(tool) 的权限确认已失效，或已在别处处理", comment: "控制台：权限确认的结果")
        }
    }

    /// 计划卡片处理了几项（不再是「待批准」的）。
    static func handledCount(_ plan: ConsolePlanCard, states: [String: ConsoleItemState]?) -> Int {
        plan.items.filter { (states?[$0.key]?.status ?? ConsoleWire.ItemStatus.pending) != ConsoleWire.ItemStatus.pending }
            .count
    }
}

extension EnvironmentValues {
    /// 聊天对面是谁（Claude / Codex）：卡片、回执上的称呼。
    @Entry var consoleAgent: String = ConsoleCopy.defaultAgent
}

/// 旧版设备「改措辞」（`plan_action` 的 `edit`）的规矩；现在的卡片上是「其他」，不再直接改草稿。
nonisolated enum ConsoleDraftEdit {
    /// 能不能交给 Claude：空的不交；和原来一字不差（只差首尾空白）的也不交——那不是改措辞，像是在找「批准」
    ///（2026-12-03 #2178：有争议的项没有批准按钮，原样交了一次）。
    static func isSubmittable(_ text: String, current: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != current.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
