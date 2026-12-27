import AppKit
import SwiftUI
import UDesignKit

/// 窗口交给右侧面板的：文件怎么画、怎么关。没有的窗口（SSH 主机、另一台 Mac 的）不能在面板里开文件。
struct CodePanelFileHost {
    let content: @MainActor (FileBuffer) -> AnyView
    /// 存好、关掉，标签跟着没了。
    let close: @MainActor (FileBuffer) -> Void
    /// 「＋」里选一个。
    let choose: @MainActor () -> Void
    /// 重开之后读回来；没有这个文件了为 false。
    let restore: @MainActor (_ path: String, _ scope: AgentOverviewScope) async -> Bool
}

extension CodePanelFileHost? {
    /// 关一个标签，文件先存。
    @MainActor func close(_ item: CodePanelItem, in code: CodeTabModel, scope: AgentOverviewScope) {
        if let self, item.kind == .file, let buffer = code.panel.files.buffer(at: item.ref, in: scope) { return self.close(buffer) }
        code.panel.close(item.id, in: scope)
    }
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
        .help(String(localized: "右侧面板", comment: "Code 顶栏：打开、收起右侧面板的开关"))
        .accessibilityLabel(Text("右侧面板", comment: "Code 顶栏：打开、收起右侧面板的开关"))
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
            let kind = scope.map { panel.current(in: $0).kind } ?? .sessions
            let placement = CodePanelLayout.placement(available: proxy.size.width, wanted: panel.width(of: kind))
            let isInline = if case .inline = placement { true } else { false }
            let showsInline = isInline && panel.isOpen && scope != nil
            HStack(spacing: 0) {
                detail
                    .environment(\.codePanel, scope == nil ? nil : panel)
                    // 宽度写死：让 `HStack` 自己分的话，每次布局要拿几种宽度把整个对话量一遍，切换会话慢一大截。
                    .frame(width: max(0, proxy.size.width - (showsInline ? placement.width + 1 : 0)), height: proxy.size.height)
                if showsInline, let scope {
                    ColumnResizer(width: Binding { placement.width } set: { panel.setWidth($0, of: kind) },
                                  range: CodePanelLayout.minimumWidth...max(CodePanelLayout.minimumWidth, min(CodePanelLayout.maximumWidth, proxy.size.width - CodeTabLayout.minimumDetailWidth - 1)),
                                  sign: -1, onEnded: { panel.saveWidth(of: kind) })
                    CodePanelContent(code: code, bots: bots, scope: scope, fileHost: fileHost).frame(width: placement.width)
                }
            }
            .overlay(alignment: .trailing) {
                if !isInline, panel.isOverlayShown, let scope {
                    ZStack(alignment: .trailing) {
                        Color.black.opacity(0.001).onTapGesture { panel.dismissOverlay() }.accessibilityHidden(true)
                        CodePanelContent(code: code, bots: bots, scope: scope, fileHost: fileHost)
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
}

/// 面板里面：一排标签，下面是选中的那一个；别的不画，只留着状态（`CodePanelItemState`）。单独一层：会话状态变了只重算这里。
private struct CodePanelContent: View {
    let code: CodeTabModel
    let bots: CodeTabBots?
    let scope: AgentOverviewScope
    let fileHost: CodePanelFileHost?

    private var panel: CodePanelModel { code.panel }

    var body: some View {
        let entries = code.overviewEntries(in: scope), item = panel.current(in: scope)
        VStack(spacing: 0) {
            CodePanelTabStrip(code: code, scope: scope, waiting: AgentOverviewListing.waiting(entries), fileHost: fileHost)
            Rectangle().fill(UD.border).frame(height: 1)
            page(item, entries)
        }
        .frame(maxHeight: .infinity)
        .background(CodePanelFocusProbe(panel: panel))
        .onChange(of: Census(scope: scope.id, isSettled: code.isPanelSettled, sessions: code.chats.count + (code.history?.files.count ?? 0)), initial: true) { _, _ in
            code.prunePanel(in: scope)
        }
        .onChange(of: panel.stack(in: scope).overflow.map(\.id)) { _, _ in
            for item in panel.stack(in: scope).overflow { fileHost.close(item, in: code, scope: scope) }
        }
    }

    /// 多了、少了会话，或者刚连上：看一遍有没有标签说的东西没了。
    private struct Census: Equatable {
        var scope: String
        var isSettled: Bool
        var sessions: Int
    }

    @ViewBuilder private func page(_ item: CodePanelItem, _ entries: [AgentOverviewEntry]) -> some View {
        let back = { panel.select(.sessions, in: scope) }
        switch item.kind {
        case .sessions: sessions(entries)
        case .process: process
        case .chat: CodePanelChatPage(code: code, item: item, scope: scope, onBack: back).id(item.id)
        case .agent: CodePanelAgentPage(code: code, item: item, scope: scope, onBack: back).id(item.id)
        case .file: CodePanelFilePage(code: code, item: item, scope: scope, host: fileHost).id(item.id)
        }
    }

    private func sessions(_ entries: [AgentOverviewEntry]) -> some View {
        var back: (() -> Void)?
        if case .bot(let id, _, _) = scope, code.detail != .bot(id) { back = { code.selectBot(id) } }
        return AgentOverviewList(source: code, scope: scope, entries: entries, model: panel.overview, selection: code.overviewSelection, onBack: back, onSelect: { target in
            switch target {
            // 任务开在旁边，中间的主会话不动；别的主会话是换正在做的事，换中间。
            case .chat(let id) where code.chat(id)?.task != nil: code.openBeside(target)
            case .chat(let id):
                code.selectChat(id)
                panel.dismissOverlay()
            case .run: code.openBeside(target)
            case .record(let path):
                code.history?.file(at: path).map { code.history?.select($0) }
                panel.dismissOverlay()
            }
        }, onOpenBeside: { code.openBeside($0) })
    }

    @ViewBuilder private var process: some View {
        if case .bot(let id, _, _) = scope, let session = bots?.runtime.driver(for: id)?.session {
            AgentdSessionView(session: session, code: code, isReadOnly: true, panel: .init(state: panel.state(of: CodePanelItem.process.id, in: scope), onBack: {}, onCenter: {}), onEnd: {})
                .id(session.id)
        } else {
            CodePanelEmpty(symbol: "list.bullet.indent", text: String(localized: "它干活时，过程显示在这里", comment: "Bot：右侧「过程」空着时"))
        }
    }
}

/// 键盘焦点在不在面板里。点标签时自己接过焦点：⌘W 这时关的是标签。
private struct CodePanelFocusProbe: NSViewRepresentable {
    let panel: CodePanelModel

    final class Probe: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        panel.isFocused = { [weak view] in
            guard let view, let window = view.window, let focused = window.firstResponder as? NSView else { return false }
            return view.convert(view.bounds, to: nil).contains(focused.convert(focused.visibleRect, to: nil).insetBy(dx: 1, dy: 1))
        }
        panel.takeFocus = { [weak view] in view.map { _ = $0.window?.makeFirstResponder($0) } }
    }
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
