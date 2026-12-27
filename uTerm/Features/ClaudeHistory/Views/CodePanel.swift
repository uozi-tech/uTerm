import AppKit
import SwiftUI
import UDesignKit

/// 窗口交给右侧面板的「文件」标签：怎么画一个文件、怎么关。没有的窗口（SSH 主机、另一台 Mac 的）不出这个标签。
struct CodePanelFileHost {
    let content: @MainActor (FileBuffer) -> AnyView
    let close: @MainActor (FileBuffer) -> Void
}

extension EnvironmentValues {
    @Entry var codePanelFileHost: CodePanelFileHost? = nil
    /// 会话、bot、记录的顶栏最右边放它的开关（`CodePanelToggle`）。独立的历史窗口没有。
    @Entry var codePanel: CodePanelModel? = nil
}

/// 顶栏右上角：打开、收起右侧面板。
struct CodePanelToggle: View {
    @Environment(\.codePanel) private var panel

    var body: some View {
        if let panel { button(panel) }
    }

    private func button(_ panel: CodePanelModel) -> some View {
        Button { panel.toggle() } label: {
            Image(systemName: "sidebar.right")
                .frame(width: 26, height: 26)
                .background(panel.isShown ? UD.fillSoft : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .iconButtonHover(cornerRadius: 6)
        .help(AgentOverviewText.title)
        .accessibilityLabel(Text(verbatim: AgentOverviewText.title))
        .accessibilityValue(Text(panel.isShown ? "已展开" : "已收起"))
    }
}

/// 右边的对话和面板摆在一起：放得下并排，放不下浮着，Esc、点外面收起。
struct CodePanelContainer<Detail: View>: View {
    let code: CodeTabModel
    let bots: CodeTabBots?
    @ViewBuilder let detail: Detail

    @Environment(\.codePanelFileHost) private var fileHost

    private var panel: CodePanelModel { code.panel }

    var body: some View {
        GeometryReader { proxy in
            let scope = code.overviewScope(bots: bots)
            let tabs = availableTabs
            let tab = panel.shownTab(among: tabs)
            let placement = CodePanelLayout.placement(available: proxy.size.width, wanted: panel.width(of: tab))
            let isInline = if case .inline = placement { true } else { false }
            let showsInline = isInline && panel.isOpen && scope != nil
            HStack(spacing: 0) {
                detail
                    .environment(\.codePanel, scope == nil ? nil : panel)
                    // 宽度写死：让 `HStack` 自己分的话，每次布局要拿几种宽度把整个对话量一遍，切换会话慢一大截。
                    .frame(width: max(0, proxy.size.width - (showsInline ? placement.width + 1 : 0)), height: proxy.size.height)
                if showsInline, let scope {
                    ColumnResizer(width: Binding { placement.width } set: { panel.setWidth($0, of: tab) },
                                  range: CodePanelLayout.minimumWidth...max(CodePanelLayout.minimumWidth, min(CodePanelLayout.maximumWidth, proxy.size.width - CodeTabLayout.minimumDetailWidth - 1)),
                                  sign: -1, onEnded: { panel.saveWidth(of: tab) })
                    CodePanelContent(code: code, bots: bots, scope: scope, tab: tab, tabs: tabs, fileHost: fileHost).frame(width: placement.width)
                }
            }
            .overlay(alignment: .trailing) {
                if !isInline, panel.isOverlayShown, let scope {
                    ZStack(alignment: .trailing) {
                        Color.black.opacity(0.001).onTapGesture { panel.dismissOverlay() }.accessibilityHidden(true)
                        CodePanelContent(code: code, bots: bots, scope: scope, tab: tab, tabs: tabs, fileHost: fileHost)
                            .frame(width: placement.width)
                            .background(UD.card)
                            .overlay(alignment: .leading) { Rectangle().fill(UD.border).frame(width: 1) }
                            .compositingGroup()
                            .shadow(color: .black.opacity(0.14), radius: 16, x: -4)
                        // Esc 不管焦点在哪都收起它。
                        Button("") { panel.dismissOverlay() }.keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
                    }
                }
            }
            .onChange(of: isInline, initial: true) { _, isInline in panel.setCompact(!isInline) }
        }
    }

    private var availableTabs: [CodePanelModel.Tab] {
        var tabs: [CodePanelModel.Tab] = [.sessions]
        if case .bot = code.detail { tabs.append(.process) }
        if fileHost != nil { tabs.append(.files) }
        return tabs
    }
}

/// 面板里面：一排标签，下面是选中的那一块。单独一层：会话状态变了只重算这里。
private struct CodePanelContent: View {
    let code: CodeTabModel
    let bots: CodeTabBots?
    let scope: AgentOverviewScope
    let tab: CodePanelModel.Tab
    let tabs: [CodePanelModel.Tab]
    let fileHost: CodePanelFileHost?

    private var panel: CodePanelModel { code.panel }

    var body: some View {
        let entries = code.overviewEntries(in: scope)
        let waiting = entries.count { AgentOverviewListing.kind(of: $0) == .waiting }
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(tabs, id: \.self) { item in
                    CodePanelTabButton(tab: item, isSelected: item == tab, waiting: item == .sessions ? waiting : 0) { panel.open(item) }
                }
                Spacer(minLength: 0)
                Button { panel.close() } label: {
                    Image(systemName: "xmark").font(.system(size: 11.5, weight: .medium)).frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.udPlain)
                .iconButtonHover(cornerRadius: 6)
                .help(String(localized: "收起", comment: "Code 右侧面板：关掉面板"))
                .accessibilityLabel(Text("收起", comment: "Code 右侧面板：关掉面板"))
            }
            .padding(.horizontal, 8)
            .frame(height: AgentHistorySessionListMetrics.headerHeight)
            Rectangle().fill(UD.border).frame(height: 1)
            switch tab {
            case .sessions: sessions(entries)
            case .process: process
            case .files: CodePanelFilesView(files: panel.files, owner: code.displayedSessionID, host: fileHost)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func sessions(_ entries: [AgentOverviewEntry]) -> some View {
        var back: (() -> Void)?
        if case .bot(let id, _, _) = scope, code.detail != .bot(id) { back = { code.selectBot(id) } }
        return AgentOverviewList(source: code, scope: scope, entries: entries, model: panel.overview, selection: code.overviewSelection, onBack: back) { target in
            switch target {
            case .chat(let id): code.selectChat(id)
            case .record(let path): code.history?.file(at: path).map { code.history?.select($0) }
            }
            panel.dismissOverlay()
        }
    }

    @ViewBuilder private var process: some View {
        if case .bot(let id) = code.detail, let session = bots?.runtime.driver(for: id)?.session {
            AgentdSessionView(session: session, code: code, isReadOnly: true, onEnd: {}).id(session.id)
        } else {
            CodePanelEmpty(symbol: "list.bullet.indent", text: String(localized: "它干活时，过程显示在这里", comment: "Bot：右侧「过程」空着时"))
        }
    }
}

private struct CodePanelTabButton: View {
    let tab: CodePanelModel.Tab
    let isSelected: Bool
    let waiting: Int
    let action: () -> Void
    @State private var isHovered = false

    private var title: String {
        switch tab {
        case .sessions: String(localized: "会话", comment: "Code 右侧面板的标签：会话总览")
        case .process: String(localized: "过程", comment: "Code 右侧面板的标签：bot 正在做的每一步")
        case .files: String(localized: "文件")
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(verbatim: title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(UD.text)
                if waiting > 0 { AttentionBadge(count: waiting) }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(isSelected ? UD.fillSoft : isHovered ? UD.rowHover : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(verbatim: waiting > 0 ? "\(title)，\(BotCopy.waiting(waiting))" : title))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct CodePanelEmpty: View {
    let symbol: String
    let text: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 26)).foregroundStyle(UD.text4)
            Text(verbatim: text).font(UD.body).foregroundStyle(UD.text3).multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 这个会话打开的文件。不止一个时上面一排名字。
private struct CodePanelFilesView: View {
    let files: CodePanelFiles
    let owner: UUID?
    let host: CodePanelFileHost?

    var body: some View {
        let list = files.list(of: owner)
        if let host, let owner, let current = files.current(of: owner) {
            VStack(spacing: 0) {
                if list.count > 1 {
                    ScrollView(.horizontal) {
                        HStack(spacing: 2) {
                            ForEach(list) { buffer in
                                Button { files.select(buffer.id, owner: owner) } label: {
                                    Text(verbatim: (buffer.isDirty ? "• " : "") + buffer.displayName)
                                        .font(UD.caption).foregroundStyle(UD.text2).lineLimit(1)
                                        .padding(.horizontal, 8).frame(height: 24)
                                        .background(buffer.id == current.id ? UD.fillSoft : .clear, in: RoundedRectangle(cornerRadius: 6))
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.udPlain)
                                .help(buffer.remotePath)
                                .accessibilityAddTraits(buffer.id == current.id ? .isSelected : [])
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                    }
                    .scrollIndicators(.never)
                }
                host.content(current)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.previewPaneClose, PreviewPaneClose { host.close(current) })
                    .id(current.id)
            }
            .background(CodePanelFocusProbe(files: files))
        } else {
            CodePanelEmpty(symbol: "doc.text", text: String(localized: "点开的文件显示在这里", comment: "Code 右侧面板的「文件」空着时"))
        }
    }
}

/// 键盘焦点在不在文件这一块里。
private struct CodePanelFocusProbe: NSViewRepresentable {
    let files: CodePanelFiles

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        files.isFocused = { [weak view] in
            guard let view, let window = view.window, let focused = window.firstResponder as? NSView else { return false }
            return view.convert(view.bounds, to: nil).contains(focused.convert(focused.visibleRect, to: nil).insetBy(dx: 1, dy: 1))
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {}
}

extension CodeTabModel: AgentOverviewSource {
    var overviewHistory: AgentHistoryModel? { history }

    var overviewSelection: AgentOverviewEntry.Target? {
        switch detail {
        case .chat(let id): .chat(id)
        case .transcript: history?.selectedFile.map { .record($0.path) }
        case .bot, .empty: nil
        }
    }

    /// 右边此刻看着的归哪个范围；起始页没有。
    func overviewScope(bots: CodeTabBots?) -> AgentOverviewScope? {
        let known = (bots?.store.profiles ?? []).map { (id: $0.id, name: $0.name, sessionIDs: Set(bots?.runtime.hub(for: $0.id)?.sessionIDs ?? [])) }
        switch detail {
        case .empty: return nil
        case .transcript: return history?.selectedFile.map { overviewScope(of: $0) }
        case .bot(let id): return known.first { $0.id == id }.map { .bot(id: $0.id, name: $0.name, sessionIDs: $0.sessionIDs) }
        case .chat(let id): return chat(id).flatMap { overviewScope(of: $0, bots: known) }
        }
    }
}
