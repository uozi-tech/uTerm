import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// AI provider 配置面板。左列：已配置列表 + 底部「添加服务」/ 删除。右列：选中项编辑表单。
struct ProvidersSettingsView: View {
    @Environment(\.modelContext) private var context

    var body: some View { AppKitHost { ProvidersSettingsPage(context: context) } }

    /// 删掉 `id` 之后选谁：原位置的下一个，删的是最后一个就选上一个，删光了是 nil。
    nonisolated static func selection(afterDeleting id: UUID, in ids: [UUID]) -> UUID? {
        guard let index = ids.firstIndex(of: id) else { return ids.first }
        let remaining = ids.filter { $0 != id }
        guard !remaining.isEmpty else { return nil }
        return remaining[min(index, remaining.count - 1)]
    }
}

private final class ProvidersSettingsPage: SettingsSectionView {
    @MainActor @Observable
    final class State {
        var selectedID: UUID?
    }

    private struct Shown: Equatable {
        let id: UUID?
        let isEmpty: Bool
    }

    private let context: ModelContext
    private let providers: ModelQuery<AIProvider>
    private let state = State()
    private let list = UDDialogStack.group([], spacing: 2)
    private let detail = NSView()
    private var rows: [UUID: ProviderRow] = [:]

    init(context: ModelContext) {
        self.context = context
        providers = ModelQuery(context, sortBy: [SortDescriptor(\.sortOrder)])
        state.selectedID = providers.items.first?.id
        super.init()

        let sidebar = makeSidebar()
        let divider = FillView(UDNSColor.border)
        for view in [sidebar, divider, detail] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.topAnchor.constraint(equalTo: topAnchor).isActive = true
            view.bottomAnchor.constraint(equalTo: bottomAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: leadingAnchor), sidebar.widthAnchor.constraint(equalToConstant: 240),
            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor), divider.widthAnchor.constraint(equalToConstant: 1),
            detail.leadingAnchor.constraint(equalTo: divider.trailingAnchor), detail.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        observe({ [providers] in providers.items }, apply: { [weak self] in self?.rebuildList($0) })
        observe { [weak self] in
            guard let self else { return }
            _ = providers.items
            for (id, row) in rows { row.isSelected = id == state.selectedID }
        }
        // 同步导入也会让这里重算：选中的没变就不重建右边，正在填的内容不能丢。
        observe(distinct: { [providers, state] in
            Shown(id: providers.items.contains { $0.id == state.selectedID } ? state.selectedID : nil, isEmpty: providers.items.isEmpty)
        }, apply: { [weak self] in self?.showDetail($0.id, isEmpty: $0.isEmpty) })
    }

    // MARK: - 左列

    private func makeSidebar() -> NSView {
        let title = UDLabel(String(localized: "已配置"), style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1)
        let count = UDBadgeView(count: 0)
        observe { [weak count, providers] in count?.text = String(providers.items.count) }
        let header = NSView()
        header.fill(with: UDDialogStack.row([title, count, UDDialogStack.spacer()], spacing: 6),
                    insets: NSEdgeInsets(top: 16, left: 16, bottom: 8, right: 16))

        let add = DashedAddButton(String(localized: "添加服务")) { [weak self] in
            guard let self else { return }
            let provider = ProviderManagement.add(in: context)
            providers.reload()
            state.selectedID = provider.id
        }
        add.toolTip = String(localized: "添加模型服务")
        let remove = UDIconButtonView(systemImage: "trash", side: 32, style: .danger,
                                      accessibilityName: String(localized: "删除选中的模型服务")) { [weak self] in self?.confirmDelete() }
        remove.toolTip = String(localized: "删除选中的模型服务")
        observe { [weak remove, state] in remove?.isEnabled = state.selectedID != nil }
        let footer = NSView()
        footer.fill(with: UDDialogStack.row([add, remove], spacing: 6), insets: NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12))

        let sidebar = NSView()
        sidebar.fill(with: UDDialogStack.group([
            header, ScrollColumn(list, insets: NSEdgeInsets(top: 2, left: 8, bottom: 2, right: 8)), footer,
        ], spacing: 0))
        return sidebar
    }

    private func rebuildList(_ items: [AIProvider]) {
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        rows = [:]
        for provider in items {
            let id = provider.id
            let row = ProviderRow(provider) { [state] in state.selectedID = id }
            rows[id] = row
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
    }

    // MARK: - 右列

    private func showDetail(_ id: UUID?, isEmpty: Bool) {
        detail.subviews.forEach { $0.removeFromSuperview() }
        if let provider = providers.items.first(where: { $0.id == id }) {
            detail.fill(with: ProviderEditPage(provider: provider))
            return
        }
        let hint = UDSettingsEmptyRowView(symbol: "sparkles",
                                          text: isEmpty ? String(localized: "还没有模型服务。点左下角「添加服务」新增第一个。")
                                                        : String(localized: "选择一个模型服务")).pinned(width: 320)
        hint.translatesAutoresizingMaskIntoConstraints = false
        detail.addSubview(hint)
        NSLayoutConstraint.activate([
            hint.centerXAnchor.constraint(equalTo: detail.centerXAnchor), hint.centerYAnchor.constraint(equalTo: detail.centerYAnchor),
        ])
    }

    // MARK: - 删除

    /// 连同钥匙串里的 API Key 一起删，删了找不回，先确认。
    private func confirmDelete() {
        guard let provider = providers.items.first(where: { $0.id == state.selectedID }) else { return }
        let id = provider.id
        let name = provider.name.isEmpty ? String(localized: "未命名") : provider.name
        confirm(String(localized: "删除模型服务？"), String(localized: "「\(name)」和保存在钥匙串里的 API Key 会一起删除，不能恢复。"),
                action: String(localized: "删除"), destructive: true) { [weak self] in self?.delete(id) }
    }

    private func delete(_ id: UUID) {
        guard let provider = providers.items.first(where: { $0.id == id }) else { return }
        let next = ProvidersSettingsView.selection(afterDeleting: id, in: providers.items.map(\.id))
        do {
            try ProviderManagement.delete(provider, in: context)
        } catch {
            // 钥匙串锁着、存不进去：行和 API Key 都还在。
            explain(String(localized: "无法删除模型服务"), error.localizedDescription)
            return
        }
        state.selectedID = next
        providers.reload()
    }
}

/// 列表行：28pt 首字母方块（accent 14% 底）+ 名称 + 类型 · 地址（省略号；不显示模型，见 `ProviderManagement.summary`）。
private final class ProviderRow: HoverRow {
    private let name = UDLabel(lines: 1, yieldsWidth: true)
    private var observation: UDObservation?

    init(_ provider: AIProvider, onPress: @escaping () -> Void) {
        super.init(provider.name, onPress: onPress)
        radius = 8
        let tile = SymbolTile(monogram: "", side: UDSettingsMetrics.listIcon)
        let summary = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        fill(with: UDDialogStack.row([tile, UDDialogStack.group([name, summary], spacing: 2)], spacing: 10),
             insets: NSEdgeInsets(top: 7, left: 8, bottom: 7, right: 8))
        observation = UDObservation { [weak self, weak summary] in
            guard let self else { return }
            let title = provider.name.isEmpty ? String(localized: "未命名") : provider.name
            name.text = title
            tile.monogram = String(provider.name.prefix(1)).uppercased()
            summary?.text = ProviderManagement.summary(provider)
            setAccessibilityLabel(title)
            setAccessibilityValue(ProviderManagement.summary(provider))
            stateChanged()
        }
    }

    override func stateChanged() {
        super.stateChanged()
        name.color = isSelected ? UDNSColor.accentInk : UDNSColor.text
        name.style = isSelected ? UDTextStyle(size: 13, line: 18, weight: .medium) : .body
    }

    /// 里面的文字不单独朗读。
    override func accessibilityChildren() -> [Any]? { [] }
}
