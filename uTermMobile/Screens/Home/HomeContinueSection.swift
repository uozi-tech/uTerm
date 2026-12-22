import SwiftUI

/// 首页的「继续」：开着的终端与文件标签、等你处理的 Code、刚看过的 Mac 屏幕，点一下回去。什么都没有时不出现。
/// 屏幕矮时（`compact`）压成一行小标签，不带标题。
///
/// 工作区（标签增减、展开收起）只在这里读，`HomeScreen.body` 不读：一读，每次增减标签整页卡片都要重排
///（100 台主机时主线程一次占掉 30–100 ms）。标签的增减还要等工作区滑走、停稳了才反映出来——关掉最后一个标签、
/// 工作区往外滑的头一拍，和打开第一个标签、工作区滑进来的头一拍，都正好撞上这一下重排，滑动会掉帧。
struct HomeContinueSection: View {
    var compact = false

    @Environment(MobileStore.self) private var store
    /// 可选：单独挂首页的探针 / 画廊不注入它。
    @Environment(MobileWorkspace.self) private var workspace: MobileWorkspace?
    @State private var shownTabs: [UUID] = []

    private struct Key: Equatable {
        var tabs: [UUID]
        var workspaceVisible: Bool
    }

    var body: some View {
        // 正在关的标签（等工作区滑走才摘下）不算：关最后一个时不先冒出来再消失。
        let open = workspace?.remainingTabIDs ?? []
        let entries = entries()
        VStack(alignment: .leading, spacing: 8) {
            if !entries.isEmpty {
                if !compact {
                    MSectionLabel(String(localized: "home.continue", defaultValue: "继续", comment: "首页分组：回到开着的终端、文件与刚看过的屏幕"))
                        .padding(.top, -10)   // 紧接在页头下面，不要组与组之间那一截留白。
                        .padding(.horizontal, 16)
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(entries) { entry in
                            HomeContinueTile(entry: entry, compact: compact)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .scrollIndicators(.hidden)
                .mKeepsScrollContentInSafeArea()
            }
        }
        // 空着时不多占一道列表间距。
        .padding(.bottom, entries.isEmpty ? -12 : 0)
        .task(id: Key(tabs: open, workspaceVisible: store.showWorkspace)) {
            guard !store.showWorkspace, shownTabs != open else { return }
            // 第一次挂上（App 刚打开、把上次的标签开回来）没有滑动要让。
            if !shownTabs.isEmpty || !open.isEmpty { try? await Task.sleep(for: WorkspaceLayer.slideSettle) }
            guard !Task.isCancelled else { return }
            shownTabs = open
        }
    }

    private func entries() -> [HomeContinueEntry] {
        guard let workspace else { return [] }
        // 等你处理的排最前面。
        var entries = workspace.codes.compactMap { code -> HomeContinueEntry? in
            let waiting = Self.waitingCount(code)
            return waiting > 0 ? .code(id: code.id, host: code.hostName, waiting: waiting) : nil
        }
        entries += shownTabs.compactMap { workspace.tab($0) }.map { .tab($0) }
        if let recent = store.recentDesktop { entries.append(.desktop(recent)) }
        return entries
    }

    /// 这台主机的 Code 里有几件事等人处理：控制台里没答的卡片，加上停下来等人的会话。
    static func waitingCount(_ code: ClaudeHistoryTab) -> Int {
        code.consoles.reduce(0) { $0 + $1.waiting }
            + code.runs.runs.count { $0.terminal.programStatus?.tone == .needsAttention }
    }
}

enum HomeContinueEntry: Identifiable {
    case code(id: UUID, host: String, waiting: Int)
    case tab(MWorkTab)
    case desktop(MRecentDesktop)

    var id: String {
        switch self {
        case .code(let id, _, _): "code-\(id)"
        case .tab(let tab): "tab-\(tab.id)"
        case .desktop: "desktop"
        }
    }
}

private struct HomeContinueTile: View {
    let entry: HomeContinueEntry
    let compact: Bool

    @Environment(MobileStore.self) private var store
    @Environment(MobileWorkspace.self) private var workspace: MobileWorkspace?
    @Environment(\.mAccent) private var accent

    /// 卡片的宽度：普通 iPhone 一屏放得下两张半，看得出能往右滑。
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 140

    var body: some View {
        Button(action: open) {
            if compact { pill } else { card }
        }
        .buttonStyle(MPressStyle())
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: subtitle))
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                icon(size: 17)
                Spacer(minLength: 0)
                dot
            }
            .frame(height: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).font(M.sans(14.5, weight: .semibold)).foregroundStyle(M.text)
                Text(verbatim: subtitle).font(M.sans(12)).foregroundStyle(M.text3)
            }
            .lineLimit(1)
        }
        .padding(12)
        .frame(width: width, alignment: .leading)
        .background(M.card)
        .clipShape(RoundedRectangle(cornerRadius: MRadius.card))
    }

    private var pill: some View {
        HStack(spacing: 6) {
            icon(size: 13)
            Text(verbatim: title).font(M.sans(13.5, weight: .medium)).foregroundStyle(M.text)
                .lineLimit(1)
                .frame(maxWidth: 160)
                .fixedSize(horizontal: true, vertical: false)
            dot
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(M.card, in: Capsule())
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .padding(.vertical, -6)
    }

    @ViewBuilder private func icon(size: CGFloat) -> some View {
        switch entry {
        case .code:
            Image(uiImage: MTabGlyph.image(for: .code)).foregroundStyle(accent)
        case .tab(let tab):
            switch tab {
            case .terminal: MIcon(name: "term", size: size, color: accent)
            case .files: MIcon(name: "folder", size: size, color: accent)
            case .preview: MIcon(name: "file", size: size, color: accent)
            }
        case .desktop:
            MIcon(name: "display", size: size, color: accent)
        }
    }

    @ViewBuilder private var dot: some View {
        switch entry {
        case .code: MDot(color: M.warning, size: 7)
        case .tab(let tab):
            let state = tab.stateDot(accent: accent)
            MDot(color: state.color, pulse: state.pulse, size: 7)
        case .desktop: EmptyView()
        }
    }

    private var title: String {
        switch entry {
        case .code(_, let host, _): host
        case .tab(let tab): tab.title
        case .desktop(let recent): recent.client.macName
        }
    }

    private var subtitle: String {
        switch entry {
        case .code(_, _, let waiting):
            String(localized: "Code · \(waiting) 项等你处理", comment: "首页「继续」：这台主机的 Code 里有几件事等人处理")
        case .tab(let tab):
            switch tab {
            case .terminal(let term):
                term.programStatus.map { "\($0.appName) · \($0.statusLabel)" } ?? String(localized: "终端")
            case .files: String(localized: "文件")
            case .preview: String(localized: "预览")
            }
        case .desktop(let recent):
            String(localized: "屏幕 · \(UTermFormat.relative(recent.openedAt, fallback: ""))", comment: "首页「继续」：刚看过的 Mac 屏幕，后面是多久以前")
        }
    }

    private func open() {
        switch entry {
        case .code(let id, _, _):
            workspace?.activateCode(id)
            store.showCodePage()
        case .tab(let tab):
            workspace?.activate(tab.id)
            store.showWorkspace = true
        case .desktop(let recent):
            store.openRemoteDesktop(MRemoteDesktopRequest(client: recent.client, tappedAt: .now))
        }
    }
}
