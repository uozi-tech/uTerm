import AppKit
import SwiftUI
import UDesignKit

/// 历史会话的内容：左边会话列表（可拖宽），右边选中会话的对话。独立的历史窗口用它；Code 标签页另摆（`CodeTabView`），
/// 用的是同样的列表与对话。
struct AgentHistoryBrowser: View {
    let history: AgentHistoryModel
    let onResume: (AgentHistorySessionFile) -> Void
    var newSession: AgentHistoryNewSession? = nil
    var reveal: AgentHistoryReveal? = nil

    @Environment(\.preferencesStore) private var store

    static let minimumDetailWidth = 420.0

    var body: some View {
        AppKitHost { AgentHistoryBrowserPage(history: history, store: store, newSession: newSession, reveal: reveal, onResume: onResume) }.id(ObjectIdentifier(history))
    }
}

private final class AgentHistoryBrowserPage: SettingsSectionView {
    private var width: CGFloat = 300
    private var sidebar: NSLayoutConstraint!

    init(history: AgentHistoryModel, store: UserDefaults, newSession: AgentHistoryNewSession?, reveal: AgentHistoryReveal?, onResume: @escaping (AgentHistorySessionFile) -> Void) {
        super.init()
        let list = AgentHistoryListPage(history: history, store: store, newSession: newSession, reveal: { reveal }, running: nil, showsDivider: true, onCollapse: nil, onResume: onResume,
                                        topSection: nil, onNewConsole: nil)
        let range = CodeTabLayout.sidebarRange
        let divider = ColumnDivider(range: range.lowerBound...range.upperBound, sign: 1, width: { [weak self] in self?.sidebar.constant ?? 0 }, resize: { [weak self] in
            self?.width = $0
            self?.needsLayout = true
        })
        let transcript = AgentTranscriptStackPage(history: history, showsDivider: true, isRunning: { _ in false }, onResume: onResume)
        let prompt = PageSlot(), detail = NSView()
        for view in [transcript, prompt] as [NSView] { detail.fill(with: view) }
        detail.setContentHuggingPriority(.init(1), for: .horizontal)
        detail.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        fill(with: NSStackView.columns([list, divider, detail]))
        sidebar = list.widthAnchor.constraint(equalToConstant: width)
        sidebar.isActive = true
        // 还没选会话时右边的空态。
        observe(distinct: { () -> [AgentHistoryTool]? in history.transcript != nil ? nil : history.availableTools.isEmpty ? history.configuredTools : history.availableTools }, apply: { tools in
            prompt.show(tools.map { EmptyStateView(symbol: "text.bubble", title: String(localized: "选择一个会话"), message: AgentHistoryText.selectSessionDetail(tools: $0)) })
        })
        // 实时跟随只在看得见时查：窗口关了、最小化、App 隐藏就停，回来马上查一次。
        addSubview(WindowPresenceView { history.setTranscriptVisible($0) })
    }

    override func layout() {
        let range = CodeTabLayout.sidebarRange
        let upper = max(range.lowerBound, min(range.upperBound, bounds.width - AgentHistoryBrowser.minimumDetailWidth)), next = min(max(width, range.lowerBound), upper)
        if sidebar.constant != next { sidebar.constant = next }
        super.layout()
    }
}
