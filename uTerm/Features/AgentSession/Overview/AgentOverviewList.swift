import Observation
import SwiftUI
import UDesignKit

/// 总览此刻画出来的分组。行里的字随时换；行挪到别的组、换先后要等一等：状态常常一闪而过（一轮刚完马上开始下一轮），
/// 鼠标停在列表上时更不能挪，不然点下去是另一行。
@MainActor
@Observable
final class AgentOverviewModel {
    private(set) var scopeID: String?
    private(set) var groups: [AgentOverviewGroup] = []
    var collapsed: Set<AgentOverviewGroup.Kind> = [.resolved]
    /// 「空闲」「已解决」先出多少行。
    private(set) var limit = AgentOverviewModel.page
    @ObservationIgnored var isHovering = false { didSet { if !isHovering { settle() } } }
    @ObservationIgnored private var next: [AgentOverviewGroup]?
    @ObservationIgnored private var settling: Task<Void, Never>?
    @ObservationIgnored private var movesAtOnce = false
    @ObservationIgnored private let delay: Duration

    static let page = 20
    /// 「最近结束」先出几行：别把下面的会话挤没了。
    private(set) var recentLimit = AgentOverviewModel.recentPage
    static let recentPage = 6
    /// 滚到哪：面板切到别的标签再回来还在原处。
    var position = ScrollPosition()

    init(delay: Duration = .milliseconds(400)) { self.delay = delay }

    func update(_ groups: [AgentOverviewGroup], scope: String) {
        guard scope == scopeID, !movesAtOnce else {
            if scope != scopeID { (limit, recentLimit, position) = (Self.page, Self.recentPage, ScrollPosition()) }
            scopeID = scope
            next = groups
            return settle()
        }
        guard groups != self.groups else {
            next = nil
            return
        }
        next = groups
        guard !isHovering, settling == nil else { return }
        settling = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard let self else { return }
            settling = nil
            if !isHovering { settle() }
        }
    }

    /// 用户自己标的：马上挪，不管鼠标在哪。
    func moveAtOnce(_ change: () -> Void) {
        movesAtOnce = true
        change()
    }

    func toggle(_ kind: AgentOverviewGroup.Kind) { collapsed.formSymmetricDifference([kind]) }
    func showMore(_ kind: AgentOverviewGroup.Kind) { if kind == .recent { recentLimit += Self.page } else { limit += Self.page * 2 } }

    private func settle() {
        movesAtOnce = false
        settling?.cancel()
        settling = nil
        guard let next else { return }
        self.next = nil
        if groups != next { groups = next }
    }
}

/// 两端排版上的差别：手机上字大、行高。
nonisolated struct AgentOverviewStyle: Sendable {
    var rowHeight: CGFloat
    var headerHeight: CGFloat
    var titleSize: CGFloat
    var progressSize: CGFloat
    var detailSize: CGFloat
    var headerSize: CGFloat
    var inset: CGFloat

    #if os(macOS)
    static let platform = AgentOverviewStyle(rowHeight: 62, headerHeight: 28, titleSize: 13, progressSize: 12, detailSize: 11, headerSize: 11.5, inset: 10)
    #else
    static let platform = AgentOverviewStyle(rowHeight: 76, headerHeight: 44, titleSize: 15, progressSize: 14, detailSize: 12.5, headerSize: 13.5, inset: 12)
    #endif
}

private let style = AgentOverviewStyle.platform

/// 一个项目的会话，或者一个 bot 派出的任务，按「等你处理 / 运行中 / 最近结束 / 空闲 / 已解决」分组。Mac 右侧面板、手机上的抽屉都是它。
struct AgentOverviewList: View {
    let source: any AgentOverviewSource
    let scope: AgentOverviewScope
    /// `source.overviewEntries(in: scope)`。
    let entries: [AgentOverviewEntry]
    let model: AgentOverviewModel
    let selection: AgentOverviewEntry.Target?
    /// 看着 bot 派出的任务时：回到 bot。
    var onBack: (() -> Void)?
    let onSelect: (AgentOverviewEntry.Target) -> Void
    /// 「在右侧打开」；手机上没有。
    var onOpenBeside: ((AgentOverviewEntry.Target) -> Void)?

    var body: some View {
        let latest = AgentOverviewListing.groups(entries)
        let shown = model.scopeID == scope.id ? model.groups : latest
        let byTarget = Dictionary(entries.map { ($0.target, $0) }, uniquingKeysWith: { first, _ in first })
        let unread = source.unreadRecords(in: scope), depths = shown.reduce(into: [:]) { $0.merge($1.depths) { first, _ in first } }
        VStack(spacing: 0) {
            caption
            if entries.isEmpty, unread.isEmpty {
                Text(verbatim: AgentOverviewText.empty(scope))
                    .font(.scaledSystem(size: style.progressSize)).foregroundStyle(UD.text3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows(shown, hasUnread: !unread.isEmpty)) { row in
                            switch row {
                            case .header(let group, let isCollapsed): header(group, isCollapsed: isCollapsed)
                            case .entry(let target):
                                if let entry = byTarget[target] { self.row(entry, depth: depths[target] ?? 0) }
                            case .more(let kind): more(kind, unread)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 8)
                }
                .scrollPosition(Bindable(model).position)
                .scrollIndicators(.never)
                .onHover { model.isHovering = $0 }
            }
        }
        .onChange(of: latest, initial: true) { _, groups in model.update(groups, scope: scope.id) }
        .onChange(of: scope.id) { _, id in model.update(latest, scope: id) }
        .onDisappear { model.isHovering = false }
        .task(id: scope.id) { source.overviewHistory?.readMetadata(of: Array(unread.prefix(AgentOverviewModel.page))) }
    }

    private enum Row: Identifiable {
        case header(AgentOverviewGroup, isCollapsed: Bool)
        case entry(AgentOverviewEntry.Target)
        case more(AgentOverviewGroup.Kind)

        var id: String {
            switch self {
            case .header(let group, _): "group:" + group.kind.rawValue
            case .entry(.chat(let id)): "chat:" + id.uuidString
            case .entry(.record(let path)): path
            case .entry(.run(let session, let id)): "run:\(session.uuidString):\(id)"
            case .more(let kind): "more:" + kind.rawValue
            }
        }
    }

    private func rows(_ groups: [AgentOverviewGroup], hasUnread: Bool) -> [Row] {
        groups.flatMap { group -> [Row] in
            let isCollapsed = model.collapsed.contains(group.kind)
            guard !isCollapsed else { return [.header(group, isCollapsed: true)] }
            // 要处理的、在跑的一个都不能少。
            let limit: Int? = switch group.kind { case .idle, .resolved: model.limit; case .recent: model.recentLimit; default: nil }
            let ids = limit.map { Array(group.ids.prefix($0)) } ?? group.ids
            let hasMore = ids.count < group.ids.count || group.kind == .idle && hasUnread
            return [.header(group, isCollapsed: false)] + ids.map(Row.entry) + (hasMore ? [.more(group.kind)] : [])
        }
    }

    @ViewBuilder private var caption: some View {
        let text = Text(verbatim: AgentOverviewText.scope(scope)).font(.scaledSystem(size: style.progressSize)).lineLimit(1).truncationMode(.middle)
        Group {
            if let onBack {
                Button(action: onBack) {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.backward").font(.scaledSystem(size: style.detailSize - 1, weight: .semibold))
                        text
                    }
                    .frame(maxWidth: .infinity, minHeight: style.headerHeight, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("回到这个 bot", comment: "会话总览：看着 bot 派出的任务时，标题点了做什么（读屏）"))
            } else {
                text.frame(maxWidth: .infinity, minHeight: style.headerHeight, alignment: .leading).accessibilityAddTraits(.isHeader)
            }
        }
        .foregroundStyle(UD.text3)
        .padding(.horizontal, 6 + style.inset)
        .padding(.top, 4)
    }

    private func header(_ group: AgentOverviewGroup, isCollapsed: Bool) -> some View {
        Button { model.toggle(group.kind) } label: {
            HStack(spacing: 5) {
                Text(verbatim: "\(AgentOverviewText.group(group.kind)) · \(group.ids.count)").font(.scaledSystem(size: style.headerSize, weight: .semibold))
                Image(systemName: "chevron.forward").font(.scaledSystem(size: style.headerSize - 3, weight: .semibold)).disclosureChevronRotation(!isCollapsed)
                Spacer(minLength: 0)
            }
            .foregroundStyle(UD.text2)
            .padding(.horizontal, style.inset)
            .frame(height: style.headerHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(AgentOverviewText.group(group.kind)) \(group.ids.count)"))
        .accessibilityValue(Text(isCollapsed ? "已收起" : "已展开"))
        .accessibilityAddTraits(.isHeader)
    }

    private func row(_ entry: AgentOverviewEntry, depth: Int) -> some View {
        AgentOverviewRow(entry: entry, digest: digest(of: entry.target), isSelected: entry.target == selection, onSelect: { onSelect(entry.target) },
                         onResolve: entry.canResolve ? { resolve(entry) } : nil, onOpenBeside: onOpenBeside.map { open in { open(entry.target) } })
            .equatable()
            .padding(.leading, CGFloat(depth) * 18)
    }

    private func digest(of target: AgentOverviewEntry.Target) -> AgentSessionDigest? {
        guard case .chat(let id) = target else { return nil }
        return source.chats.first { $0.id == id }?.digest
    }

    private func resolve(_ entry: AgentOverviewEntry) {
        guard let key = entry.key, let marks = source.overviewMarks else { return }
        model.moveAtOnce { marks.setResolved(key, !entry.isResolved, activity: entry.activity) }
    }

    private func more(_ kind: AgentOverviewGroup.Kind, _ unread: [AgentHistorySessionFile]) -> some View {
        Button {
            model.showMore(kind)
            if kind == .idle { source.overviewHistory?.readMetadata(of: Array(unread.prefix(AgentOverviewModel.page * 2))) }
        } label: {
            Text(verbatim: AgentOverviewText.more)
                .font(.scaledSystem(size: style.progressSize)).foregroundStyle(UD.text3)
                .padding(.horizontal, style.inset)
                .frame(maxWidth: .infinity, minHeight: style.headerHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 一行，高度固定：标题和时间；一句话进展；在哪、改了几个文件。没有进展的（历史记录）第二行直接写在哪。
///
/// 换选中、别的行变了时不重算：闭包比不了，它们只用到 `entry`。
private struct AgentOverviewRow: View, @MainActor Equatable {
    let entry: AgentOverviewEntry
    let digest: AgentSessionDigest?
    let isSelected: Bool
    let onSelect: () -> Void
    let onResolve: (() -> Void)?
    var onOpenBeside: (() -> Void)?

    @State private var isHovered = false
    @FocusState private var isResolveFocused: Bool

    static func == (a: Self, b: Self) -> Bool { a.entry == b.entry && a.digest === b.digest && a.isSelected == b.isSelected }

    private var showsResolve: Bool { onResolve != nil && (isHovered || isResolveFocused) }
    private var resolveTitle: String { entry.isResolved ? AgentOverviewText.unresolve : AgentOverviewText.resolve }

    var body: some View {
        let progress = entry.run?.detail ?? digest?.progress ?? "", files = digest?.changedFiles ?? 0
        Button(action: onSelect) {
            HStack(alignment: .top, spacing: 8) {
                mark.frame(width: 14, height: style.titleSize + 5)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 8) {
                        Text(verbatim: entry.title)
                            .font(.scaledSystem(size: style.titleSize, weight: entry.isUnread ? .semibold : .regular)).foregroundStyle(UD.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let run = entry.run, run.status.isActive {
                            AgentElapsed(start: run.startedAt, end: nil, size: style.detailSize).layoutPriority(1)
                        } else if let activity = entry.activity {
                            AgentOverviewTime(date: activity).opacity(showsResolve ? 0 : 1).layoutPriority(1)
                        }
                    }
                    if !progress.isEmpty {
                        Text(verbatim: progress).font(.scaledSystem(size: style.progressSize)).foregroundStyle(UD.text2)
                    }
                    HStack(spacing: entry.run == nil ? 8 : 4) {
                        if let run = entry.run {
                            Image(systemName: AgentOverviewText.symbol(run.kind)).font(.scaledSystem(size: style.detailSize - 1))
                            Text(verbatim: entry.place).layoutPriority(1)
                            if let used = run.startedAt.flatMap({ start in run.completedAt.map { $0.timeIntervalSince(start) } }), used >= 1 {
                                Text(verbatim: "· " + AgentProcessText.spoken(used)).layoutPriority(1)
                            }
                        }
                        Text(verbatim: entry.run == nil ? entry.parent.map(AgentOverviewText.dispatched) ?? entry.place : entry.parent.map { "· " + AgentOverviewText.dispatched(by: $0) } ?? "").truncationMode(.middle)
                        if files > 0 {
                            HStack(spacing: 3) {
                                Image(systemName: "doc")
                                Text(verbatim: AgentOverviewText.files(files))
                            }
                            .layoutPriority(1)
                        }
                    }
                    .font(.scaledSystem(size: style.detailSize)).foregroundStyle(UD.text3)
                }
                .lineLimit(1)
            }
            .padding(.horizontal, style.inset)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: spoken(progress, files)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .modifier(AgentOverviewRowActions(title: resolveTitle, action: onResolve, onOpenBeside: onOpenBeside))
        .frame(height: style.rowHeight - (entry.run?.detail.isEmpty == true ? style.progressSize + 4 : 0)) // 没有步骤可写的少一行。
        .background(isSelected ? AgentHistoryRowBackground.selected : isHovered ? UD.rowHover : .clear,
                    in: RoundedRectangle(cornerRadius: AgentHistoryListStyle.platform.rowRadius, style: .continuous))
        #if os(macOS)
        .overlay(alignment: .topTrailing) {
            if let onResolve {
                Button(action: onResolve) {
                    Image(systemName: entry.isResolved ? "arrow.uturn.backward" : "checkmark")
                        .font(.system(size: 11.5, weight: .medium)).frame(width: 26, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.udPlain)
                .iconButtonHover(cornerRadius: 6)
                .focused($isResolveFocused)
                .opacity(showsResolve ? 1 : 0)
                .padding(.top, 3).padding(.trailing, 6)
                .help(resolveTitle)
                .accessibilityLabel(Text(verbatim: "\(resolveTitle)：\(entry.title)"))
            }
        }
        #endif
        .onHover { isHovered = $0 }
    }

    @ViewBuilder private var mark: some View {
        if let run = entry.run { AgentStatusIcon(status: run.status) } else { sessionMark }
    }

    @ViewBuilder private var sessionMark: some View {
        switch entry.kind {
        case .waiting: Circle().fill(UD.warning).frame(width: 8, height: 8)
        case .failed: Image(systemName: "exclamationmark.triangle").font(.scaledSystem(size: style.titleSize - 1)).foregroundStyle(UD.danger)
        case .running: AgentStatusIcon(status: .running)
        case .idle where entry.isUnread: Circle().fill(UD.accentInk).frame(width: 8, height: 8)
        case .idle: Color.clear
        }
    }

    private func spoken(_ progress: String, _ files: Int) -> String {
        let state = entry.isUnread ? AgentOverviewText.unread : AgentOverviewText.group(AgentOverviewListing.kind(of: entry))
        return [entry.title, state, progress, entry.activity.map(AgentOverviewTime.text), entry.run == nil ? entry.parent.map(AgentOverviewText.dispatched) ?? entry.place : entry.place,
                files > 0 ? AgentOverviewText.files(files) : nil]
            .compactMap(\.self).filter { !$0.isEmpty }.joined(separator: String(localized: "，", comment: "对话：做完的几步并成一句，几件事之间"))
    }
}

/// 右键（手机上长按）和读屏里的「在右侧打开」「标为已解决」。
private struct AgentOverviewRowActions: ViewModifier {
    let title: String
    let action: (() -> Void)?
    let onOpenBeside: (() -> Void)?

    func body(content: Content) -> some View {
        if action != nil || onOpenBeside != nil {
            content
                .contextMenu {
                    if let onOpenBeside { Button(AgentOverviewText.openBeside, action: onOpenBeside) }
                    if let action { Button(title, action: action) }
                }
                .accessibilityActions {
                    if let onOpenBeside { Button(AgentOverviewText.openBeside, action: onOpenBeside) }
                    if let action { Button(title, action: action) }
                }
        } else { content }
    }
}

/// 「2 分钟前」：跟着共享的节拍换，只重算这几个字。
private struct AgentOverviewTime: View {
    let date: Date

    static func text(_ date: Date) -> String {
        date.timeIntervalSinceNow > -60 ? String(localized: "刚刚") : date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
    }

    var body: some View {
        let _ = AgentSessionTimeClock.shared.tick
        Text(verbatim: Self.text(date))
            .font(.scaledSystem(size: style.detailSize)).foregroundStyle(UD.text3).fixedSize()
            .onAppear { AgentSessionTimeClock.shared.acquire() }
            .onDisappear { AgentSessionTimeClock.shared.release() }
    }
}

/// 正看着这个会话：它的新结果算看过了。App 不在前台时不算。
struct AgentOverviewSeen: ViewModifier {
    let source: any AgentOverviewSource
    let session: AgentdSession
    let isVisible: Bool

    func body(content: Content) -> some View {
        content.onChange(of: isVisible ? session.digest.status.resultAt : nil, initial: true) { _, resultAt in
            guard let resultAt, let key = source.overviewKey(of: session) else { return }
            source.overviewMarks?.markSeen(key, resultAt: resultAt)
        }
    }
}
