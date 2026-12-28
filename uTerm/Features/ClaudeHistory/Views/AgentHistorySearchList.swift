import AppKit
import SwiftUI
import UDesignKit

/// 列表区的搜索结果：按会话分组（最近的在前），每组下面是命中的摘要行，点一条打开那份对话并停在那里。
final class AgentHistorySearchList: SettingsSectionView {
    private let history: AgentHistoryModel
    private let page = PageSlot()
    private let column = UDDialogStack.group([], spacing: 10)
    private let progress = UDLabel(style: .label, color: UDNSColor.text3, lines: 2, yieldsWidth: true)
    private lazy var status = statusRow()
    private lazy var results = ScrollColumn(column, insets: NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6))
    private var groups: [String: SessionGroup] = [:]
    private var shown: [NSView] = []

    init(history: AgentHistoryModel) {
        self.history = history
        super.init()
        fill(with: page)
        observe { [weak self] in self?.show() }
        observe { [weak self] in
            guard let self else { return }
            let path = history.selectedFile?.path, hit = history.transcript?.highlightedItemID
            for (id, group) in groups { group.select(id == path ? hit : nil) }
        }
    }

    private func show() {
        guard let search = history.search else { return }
        // 有的工具的会话没参与搜索、压缩过的记录没搜：说一句，免得以为搜全了。全都不能搜时失败页已经说了，不重复。
        let excluded = history.searchExcludedTools
        var notes: [NSView] = []
        if !excluded.isEmpty, search.phase != .failed(AgentHistoryText.searchUnsupported(excluded)) { notes.append(Self.note(AgentHistoryText.searchUnsupported(excluded))) }
        if search.unsearched > 0 { notes.append(Self.note(AgentHistoryText.searchSkippedCompressed(search.unsearched))) }
        guard !search.sessions.isEmpty || search.isRunning else {
            page.show(UDDialogStack.group(notes + [emptyState(search)], spacing: 0))
            return
        }
        let showsTool = AgentHistoryListing.mixesTools(search.sessions.map(\.file)), showsProject = history.scope == .all
        var rows: [NSView] = notes
        if search.isRunning {
            progress.text = AgentHistoryText.searchProgress(search)
            rows.insert(status, at: 0)
        }
        // 搜索时结果一批批来：没变的会话照用原来的视图。
        var kept: [String: SessionGroup] = [:]
        for session in search.sessions {
            let group = groups[session.id].flatMap { $0.matches(session, showsTool: showsTool) ? $0 : nil }
                ?? SessionGroup(session, history: history, showsTool: showsTool, showsProject: showsProject)
            kept[session.id] = group
            rows.append(group)
        }
        groups = kept
        if search.truncated {
            rows.append(Self.note(AgentHistoryText.searchTruncated(search.hitCount)))
        } else if search.phase == .stopped {
            rows.append(Self.note(AgentHistoryText.searchStopped(search)))
        } else if case .failed(let message) = search.phase {
            rows.append(UDSettingsNoteView(tone: .warning, text: message))
        }
        if rows.map(ObjectIdentifier.init) != shown.map(ObjectIdentifier.init) {
            for view in shown where !rows.contains(where: { $0 === view }) { view.removeFromSuperview() }
            for (index, view) in rows.enumerated() where index >= column.arrangedSubviews.count || column.arrangedSubviews[index] !== view {
                column.insertArrangedSubview(view, at: index)
                view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
            }
            shown = rows
        }
        if results.superview == nil { page.show(results) }
    }

    fileprivate static func note(_ text: String) -> NSView {
        let box = NSView()
        box.fill(with: UDLabel(text, style: .label, color: UDNSColor.text3, yieldsWidth: true), insets: NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10))
        return box
    }

    private func statusRow() -> NSView {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let box = NSView()
        box.fill(with: UDDialogStack.row([spinner, progress, UDButtonView(AgentHistoryText.stopSearch, style: .link) { [history] in history.stopSearch() }], spacing: 6),
                 insets: NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6))
        return box
    }

    private func emptyState(_ search: AgentHistoryModel.Search) -> NSView {
        let retry = { [history] in UDButtonView(String(localized: "重试")) { history.submitSearch() } }
        let view = switch search.phase {
        case .failed(let message): EmptyStateView(symbol: "exclamationmark.triangle", title: String(localized: "无法搜索"), message: message, action: retry())
        case .stopped: EmptyStateView(symbol: "magnifyingglass", title: AgentHistoryText.searchStopped(search), message: AgentHistoryText.searchNoResultsDetail, action: retry())
        default: EmptyStateView(symbol: "magnifyingglass", title: AgentHistoryText.searchNoResults(search.query), message: AgentHistoryText.searchNoResultsDetail)
        }
        view.setContentHuggingPriority(.init(1), for: .vertical)
        return view
    }

    /// 一个会话：名字、第二行（工具 · 项目 · 时间），下面一条条命中。
    private final class SessionGroup: SettingsSectionView {
        private let session: AgentHistorySearchSession
        private let showsTool: Bool
        private var hits: [HitRow] = []

        init(_ session: AgentHistorySearchSession, history: AgentHistoryModel, showsTool: Bool, showsProject: Bool) {
            self.session = session
            self.showsTool = showsTool
            super.init()
            let detail = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
            observe {
                _ = AgentSessionTimeClock.shared.tick
                detail.text = AgentHistoryText.searchSessionDetail(session, showsProject: showsProject, showsTool: showsTool, activity: history.liveActivity(of: session.file))
            }
            let head = NSView()
            head.fill(with: UDDialogStack.group([UDLabel(AgentHistoryText.sessionTitle(session.file, metadata: session.metadata), style: .emphasis, lines: 1, yieldsWidth: true), detail], spacing: 2),
                      insets: NSEdgeInsets(top: 2, left: 10, bottom: 2, right: 10))
            hits = session.hits.map { hit in HitRow(hit, tool: session.file.tool) { history.openHit(hit, in: session) } }
            fill(with: UDDialogStack.group([head] + hits + (session.hasMoreHits ? [AgentHistorySearchList.note(AgentHistoryText.sessionMoreHits(session.hits.count))] : []), spacing: 2))
        }

        func matches(_ other: AgentHistorySearchSession, showsTool: Bool) -> Bool { session == other && self.showsTool == showsTool }
        func select(_ itemID: String?) { for hit in hits { hit.isSelected = hit.itemID == itemID } }

        private var holdsClock = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard holdsClock != (window != nil) else { return }
            holdsClock.toggle()
            if holdsClock { AgentSessionTimeClock.shared.acquire() } else { AgentSessionTimeClock.shared.release() }
        }
    }

    /// 一条命中：谁说的 + 前后文，命中的字加粗着色。
    private final class HitRow: HoverRow {
        let itemID: String

        init(_ hit: AgentHistorySearchHit, tool: AgentHistoryTool, onPress: @escaping () -> Void) {
            itemID = hit.itemID
            let role = AgentHistoryText.roleLabel(hit.role, tool: tool)
            super.init("\(role) \(hit.snippet.before)\(hit.snippet.match)\(hit.snippet.after)", onPress: onPress)
            radius = AgentHistoryRowView.radius
            selectedFill = { NSColor(UD.fillSoft) }
            let label = UDLabel(role, style: UDTextStyle(size: 11, line: 15, weight: .medium), color: UDNSColor.text3, lines: 1)
            let snippet = NSTextField(labelWithString: "")
            snippet.maximumNumberOfLines = 3
            snippet.lineBreakMode = .byWordWrapping
            snippet.cell?.truncatesLastVisibleLine = true
            snippet.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let style = UDTextStyle.note, text = NSMutableAttributedString(string: hit.snippet.before, attributes: style.attributes(color: UDNSColor.text2))
            text.append(NSAttributedString(string: hit.snippet.match, attributes: UDTextStyle(size: 12, line: 17, weight: .semibold).attributes(color: UDNSColor.accentInk)))
            text.append(NSAttributedString(string: hit.snippet.after, attributes: style.attributes(color: UDNSColor.text2)))
            snippet.attributedStringValue = text
            for view in [label, snippet] as [NSView] { view.setAccessibilityElement(false) }
            fill(with: UDDialogStack.group([label, snippet], spacing: 2), insets: NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10))
        }
    }
}
