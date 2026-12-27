import AppKit
import SwiftUI
import UDesignKit

/// 面板最上面那一排：「会话」固定，别的能关、能拖着换位置，放不下时横着滚；右边是「＋」、全部标签、收起。
struct CodePanelTabStrip: View {
    let code: CodeTabModel
    let scope: AgentOverviewScope
    /// 「会话」上的数字：几个等你处理。
    let waiting: Int
    let fileHost: CodePanelFileHost?

    @State private var frames: [String: CGRect] = [:]
    @State private var dragged: String?

    private var panel: CodePanelModel { code.panel }

    var body: some View {
        let stack = panel.stack(in: scope), current = stack.current.id
        HStack(spacing: 2) {
            // 固定在最前，别的横着滚时它不动。
            tab(.sessions, current)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 2) {
                        ForEach(stack.items) { item in
                            tab(item, current)
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("tabs")) } action: { frames[item.id] = $0 }
                                .simultaneousGesture(drag(item))
                                .id(item.id)
                        }
                    }
                    .coordinateSpace(.named("tabs"))
                }
                .scrollIndicators(.never)
                .onChange(of: current, initial: true) { _, id in proxy.scrollTo(id) }
            }
            CodePanelAddMenu(code: code, scope: scope, fileHost: fileHost)
            if stack.items.count > 2 { allTabs(stack) }
            iconButton("xmark", String(localized: "收起", comment: "Code 右侧面板：关掉面板")) { panel.close() }
        }
        .padding(.horizontal, 8)
        .frame(height: AgentHistorySessionListMetrics.headerHeight)
        .background { shortcuts }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("标签页", comment: "Code 右侧面板最上面那一排（读屏）"))
    }

    private func tab(_ item: CodePanelItem, _ current: String) -> some View {
        CodePanelTab(code: code, item: item, scope: scope, isSelected: item.id == current, isDragged: item.id == dragged,
                     waiting: item.kind == .sessions ? waiting : code.waitingCount(item), isDirty: isDirty(item),
                     onClose: { fileHost.close(item, in: code, scope: scope) })
    }

    private func isDirty(_ item: CodePanelItem) -> Bool { item.kind == .file && panel.files.buffer(at: item.ref, in: scope)?.isDirty == true }

    /// 拖过旁边那个的中线就换位置。
    private func drag(_ item: CodePanelItem) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("tabs"))
            .onChanged { value in
                dragged = item.id
                guard let mine = frames[item.id],
                      let over = panel.stack(in: scope).items.first(where: { $0.id != item.id && frames[$0.id].map { $0.minX...$0.maxX ~= value.location.x } == true }),
                      let frame = frames[over.id] else { return }
                if mine.minX < frame.minX ? value.location.x > frame.midX : value.location.x < frame.midX { panel.move(item.id, to: over.id, in: scope) }
            }
            .onEnded { _ in dragged = nil }
    }

    private func allTabs(_ stack: CodePanelStack) -> some View {
        UDDropdown(anchor: .trailing) { _ in icon("chevron.down") } content: {
            UDMenu(width: 260, items: stack.all.map { item in
                let count = item.kind == .sessions ? waiting : code.waitingCount(item)
                return UDMenuItem(key: item.id, label: code.panelTitle(item), systemImage: CodePanelTab.symbol(item.kind), kbd: count > 0 ? String(count) : nil,
                                  active: item.id == stack.current.id) { panel.select(item, in: scope) }
            })
        }
        .fixedSize()
        .help(String(localized: "全部标签", comment: "Code 右侧面板：列出打开的全部标签"))
        .accessibilityLabel(Text("全部标签", comment: "Code 右侧面板：列出打开的全部标签"))
    }

    /// ⌃Tab、⌃⇧Tab：同系统的标签页。
    private var shortcuts: some View {
        Group {
            Button("") { panel.step(1, in: scope) }.keyboardShortcut(.tab, modifiers: .control)
            Button("") { panel.step(-1, in: scope) }.keyboardShortcut(.tab, modifiers: [.control, .shift])
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 11.5, weight: .medium)).frame(width: 26, height: 26).contentShape(Rectangle()).iconButtonHover(cornerRadius: 6)
    }

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon(symbol) }.buttonStyle(.udPlain).help(help).accessibilityLabel(Text(verbatim: help))
    }
}

/// 一个标签：图标、名字（太长截断，悬停看全）、几件要处理，悬停或选中时有关闭。
private struct CodePanelTab: View {
    let code: CodeTabModel
    let item: CodePanelItem
    let scope: AgentOverviewScope
    let isSelected: Bool
    let isDragged: Bool
    let waiting: Int
    let isDirty: Bool
    let onClose: () -> Void
    @State private var isHovered = false

    static func symbol(_ kind: CodePanelItem.Kind) -> String {
        switch kind {
        case .sessions: "list.bullet"
        case .process: "list.bullet.indent"
        case .chat: "bubble.left"
        case .agent: "person.2"
        case .file: "doc.text"
        }
    }

    var body: some View {
        let title = code.panelTitle(item)
        let label = [title, waiting > 0 ? BotCopy.waiting(waiting) : nil, isDirty ? String(localized: "未保存", comment: "文件标签：改过没存（读屏）") : nil]
            .compactMap(\.self).joined(separator: String(localized: "，", comment: "对话：做完的几步并成一句，几件事之间"))
        Button {
            code.panel.select(item, in: scope)
            code.panel.takeFocus()
        } label: {
            HStack(spacing: 5) {
                if item.isClosable { Image(systemName: Self.symbol(item.kind)).font(.system(size: 10.5)).foregroundStyle(UD.text3) }
                Text(verbatim: (isDirty ? "• " : "") + title).font(.system(size: 12.5, weight: item.isClosable ? .regular : .semibold)).foregroundStyle(UD.text)
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: 150).fixedSize(horizontal: true, vertical: false)
                if waiting > 0 { AttentionBadge(count: waiting) }
                // 关闭的位置一直留着：悬停时标签不变宽。
                if item.isClosable { Color.clear.frame(width: 12, height: 12) }
            }
            .padding(.leading, 9).padding(.trailing, item.isClosable ? 6 : 9)
            .frame(height: 28)
            .background(isSelected ? UD.fillSoft : isHovered ? UD.rowHover : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .overlay(alignment: .trailing) {
            if item.isClosable, isHovered || isSelected {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold)).foregroundStyle(UD.text3).frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.udPlain).iconButtonHover(cornerRadius: 5).padding(.trailing, 3)
                .help(String(localized: "关闭标签", comment: "Code 右侧面板：关掉一个标签"))
                .accessibilityHidden(true)
            }
        }
        .opacity(isDragged ? 0.6 : 1)
        .onHover { isHovered = $0 }
        .help(item.kind == .file ? item.ref : title)
        .contextMenu { if item.isClosable { Button(String(localized: "关闭标签", comment: "Code 右侧面板：关掉一个标签"), action: onClose) } }
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityActions {
            if item.isClosable {
                Button(String(localized: "关闭标签", comment: "Code 右侧面板：关掉一个标签"), action: onClose)
                Button(String(localized: "左移", comment: "Code 右侧面板：标签往左换一格（读屏）")) { code.panel.shift(item.id, by: -1, in: scope) }
                Button(String(localized: "右移", comment: "Code 右侧面板：标签往右换一格（读屏）")) { code.panel.shift(item.id, by: 1, in: scope) }
            }
        }
        .onChange(of: title, initial: true) { _, title in code.panel.rename(item.id, to: title, in: scope) }
    }
}

/// 「＋」：这个项目的会话、派出的任务、文件，bot 还有过程。
private struct CodePanelAddMenu: View {
    let code: CodeTabModel
    let scope: AgentOverviewScope
    let fileHost: CodePanelFileHost?

    /// 会话再多也只列最近的，全的在「会话」里。
    private static let limit = 15

    var body: some View {
        UDDropdown(anchor: .trailing) { _ in
            Image(systemName: "plus").font(.system(size: 11.5, weight: .medium)).frame(width: 26, height: 26).contentShape(Rectangle()).iconButtonHover(cornerRadius: 6)
        } content: {
            // 菜单开着才算：平时不列。
            UDMenu(width: 260, items: items)
        }
        .fixedSize()
        .help(String(localized: "打开标签", comment: "Code 右侧面板的「＋」"))
        .accessibilityLabel(Text("打开标签", comment: "Code 右侧面板的「＋」"))
    }

    private var items: [UDMenuItem] {
        let stack = code.panel.stack(in: scope)
        var items: [UDMenuItem] = []
        if scope.isBot, !stack.items.contains(where: { $0.kind == .process }) {
            items.append(UDMenuItem(key: "process", label: code.panelTitle(.process), systemImage: "list.bullet.indent") { code.panel.open(.process, in: scope) })
        }
        if let fileHost {
            items.append(UDMenuItem(key: "file", label: String(localized: "文件…", comment: "Code 右侧面板「＋」：选一个文件打开"), systemImage: "doc.text") { fileHost.choose() })
        }
        let entries = code.overviewEntries(in: scope).sorted { ($0.activity ?? .distantPast) > ($1.activity ?? .distantPast) }.prefix(Self.limit)
        if !entries.isEmpty, !items.isEmpty { items.append(UDMenuItem(label: "", isDivider: true)) }
        items += entries.map { entry in
            let key = switch entry.target { case .chat(let id): id.uuidString case .record(let path): path case .run(_, let id): "run:" + id }
            return UDMenuItem(key: key, label: entry.title, systemImage: entry.run.map { AgentOverviewText.symbol($0.kind) } ?? "bubble.left") { code.openBeside(entry.target) }
        }
        return items
    }
}
