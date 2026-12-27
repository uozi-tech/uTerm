import SwiftUI
import UDesignKit

/// 历史会话左边列表里两端共用的几样：尺寸、空状态的图标、原地改名的状态。画法两端各写
/// （Mac 是 `AgentHistoryListTable`，iOS 是 `ClaudeHistoryList` 与 `AgentHistoryListViews`）。

/// 两端排版上的差别（同 `HostAvatar` 按平台取默认值）：手机上字大、行高（行尾不画进入的箭头，同 Claude Code Desktop）。
nonisolated struct AgentHistoryListStyle: Sendable {
    var titleSize: CGFloat
    /// 会话一行（只有一行名字）的最小高度。
    var rowMinHeight: CGFloat
    /// 组里不止一种工具时名字前面那个工具标记的大小。
    var toolBadgeSize: CGFloat
    var detailSize: CGFloat
    var roleSize: CGFloat
    var snippetSize: CGFloat
    var noteSize: CGFloat
    var rowPadding: EdgeInsets
    var hitRowPadding: EdgeInsets
    var rowRadius: CGFloat
    var hitRowMinHeight: CGFloat?
    var headerSize: CGFloat
    var headerChevronSize: CGFloat
    var headerHeight: CGFloat
    var headerPadding: CGFloat
    /// 按工具分组时组标题前画那种工具的标记。
    var headerShowsToolBadge: Bool
    var searchSpacing: CGFloat
    var searchPadding: CGFloat
    /// 停止搜索的按钮留够点按的高度。
    var stopButtonMinHeight: CGFloat?
    var hidesScrollIndicators: Bool
    /// 列表底部那几句（正在读取、隐藏了几份）。
    var footerPadding: EdgeInsets
    #if os(macOS)
    /// 侧栏最底下账号额度那一行（iOS 是一张贴底的卡片，见 `agentHistoryBottomBarCard`）。Mac 上列表一直伸到卡片的
    /// 圆角底边下面、最底下几点被卡片盖住，上边多留 2pt 它在看得见的那一截里才居中（画廊量的：额度行上下各 10pt）。
    var accountLimitsPadding: EdgeInsets {
        EdgeInsets(top: footerPadding.top + 2, leading: footerPadding.leading,
                   bottom: max(0, footerPadding.bottom - 2), trailing: footerPadding.trailing)
    }
    #endif

    #if os(macOS)
    static let platform = AgentHistoryListStyle(
        titleSize: 13, rowMinHeight: 30, toolBadgeSize: 14, detailSize: 11, roleSize: 10.5, snippetSize: 12, noteSize: 11,
        rowPadding: EdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10),
        hitRowPadding: EdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10),
        rowRadius: 6, hitRowMinHeight: nil,
        headerSize: 11.5, headerChevronSize: 9, headerHeight: 26, headerPadding: 8, headerShowsToolBadge: false,
        searchSpacing: 10, searchPadding: 6, stopButtonMinHeight: nil, hidesScrollIndicators: true,
        footerPadding: EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10))
    #else
    static let platform = AgentHistoryListStyle(
        titleSize: 15, rowMinHeight: 44, toolBadgeSize: 16, detailSize: 12.5, roleSize: 11.5, snippetSize: 14, noteSize: 12.5,
        rowPadding: EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12),
        hitRowPadding: EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12),
        rowRadius: 10, hitRowMinHeight: 44,
        headerSize: 13.5, headerChevronSize: 11, headerHeight: 40, headerPadding: 10, headerShowsToolBadge: true,
        searchSpacing: 12, searchPadding: 8, stopButtonMinHeight: 44, hidesScrollIndicators: false,
        footerPadding: EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
    #endif
}

/// 空状态用的图标（两端的图标出处不同，`AgentHistoryStateView` 各自对应）。
enum AgentHistoryStateIcon {
    case warning, search
    /// 没有会话。
    case empty
    /// 还没选会话（右边的空态）。
    case conversation
}

// MARK: - 重命名

/// 右键「重命名…」：那一行的名字原地换成输入框（同 Claude Code Desktop，不弹窗）。回车或点到别处写回，Esc 不改；
/// 名字没变、清空了也不改。写回的那一会儿行上已经是新名字，写不回去时退回原来的名字、提示原因。两端共用，列表各持一个，
/// 行照 `state(of:in:)` 画（`AgentHistorySessionRow.renaming`），失败的提示由 `AgentHistoryRenameFailureAlert` 弹。
@MainActor @Observable
final class AgentHistoryRenaming {
    enum RowState: Equatable {
        case editing(AgentHistoryTitleEditor)
        case saving(String)
    }

    /// 正在改名的那一行。一次只有一行。
    private(set) var editing: AgentHistorySessionFile?
    /// 正在写回的：记录路径 → 新名字。
    private var saving: [String: String] = [:]
    /// 写不回去的原因（弹提示）。
    var failure: String?

    func start(_ file: AgentHistorySessionFile) {
        editing = file
    }

    func state(of file: AgentHistorySessionFile, in history: AgentHistoryModel) -> RowState? {
        if editing?.path == file.path {
            let initial = AgentHistoryText.sessionTitle(file, metadata: history.metadata[file.path])
            return .editing(AgentHistoryTitleEditor(
                id: file.path, initial: initial,
                commit: { [weak self] title in self?.commit(file, title: title, initial: initial, history: history) },
                cancel: { [weak self] in self?.finishEditing(file) }))
        }
        return saving[file.path].map(RowState.saving)
    }

    private func finishEditing(_ file: AgentHistorySessionFile) {
        if editing?.path == file.path { editing = nil }
    }

    private func commit(_ file: AgentHistorySessionFile, title: String, initial: String, history: AgentHistoryModel) {
        guard editing?.path == file.path else { return }
        finishEditing(file)
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != initial else { return }
        saving[file.path] = trimmed
        Task {
            defer { saving[file.path] = nil }
            do {
                try await history.rename(file, to: trimmed)
            } catch {
                failure = FriendlyError.describe(error)
            }
        }
    }
}

/// 原地改名的输入框收到的东西：一开始的名字、回车 / 点到别处时交回的新名字、Esc。
struct AgentHistoryTitleEditor: Equatable {
    /// 哪一行（记录路径）：换一行改名时输入框重来。
    let id: String
    let initial: String
    let commit: (String) -> Void
    let cancel: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.initial == rhs.initial }
}
