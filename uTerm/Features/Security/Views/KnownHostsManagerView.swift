import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// 已知主机指纹窗口（设置 · 安全 → 「已知主机指纹」）。列出 TOFU 信任过的主机密钥，
/// 可按地址 / 指纹搜索，逐条删除（二次确认）。删掉后下次连接该主机会重新要求确认指纹。
///
/// 展示规则、文案与删除都和 iOS `FingerprintsView` 共用（`KnownHostDisplay` / `KnownHostCopy` /
/// `KnownHostLibrary`）；这里只画 mac 的单栏列表。
struct KnownHostsManagerView: View {
    @Environment(\.modelContext) private var context

    var body: some View {
        AppKitHost { KnownHostsPage(context: context) }
            .frame(minWidth: 640, minHeight: 440)
            .ignoresSafeArea(.container, edges: .top)
            .background(UD.bg)
            .background { WorkspaceWindowChrome(serverName: String(localized: "已知主机指纹")) }
    }
}

private final class KnownHostsPage: SettingsSectionView {
    @MainActor @Observable
    final class State {
        var query = ""
    }

    private let context: ModelContext
    private let hosts: ModelQuery<KnownHost>
    private let state = State()

    init(context: ModelContext) {
        self.context = context
        hosts = ModelQuery(context, sortBy: [SortDescriptor(\.firstTrustedAt, order: .reverse)])
        super.init()
        let hosts = self.hosts, state = self.state

        let search = UDSearchFieldView(placeholder: String(localized: "按地址或指纹搜索"), showsHotkeyChip: false) { state.query = $0 }
        let searchBar = NSView()
        searchBar.fill(with: search, insets: NSEdgeInsets(top: 10, left: 20, bottom: 10, right: 20))

        // 连过几百台机器的库里有上千行，只建露出来的。
        let table = ListTable<KnownHost, KnownHostCell>(
            rowHeight: 54, insets: NSEdgeInsets(top: UDSettingsMetrics.cardPadding, left: 0, bottom: UDSettingsMetrics.cardPadding, right: 0),
            make: { [weak self] in KnownHostCell { self?.confirmDelete($0) } }, configure: { $0.show($1) })
        let box = NSView()
        let list = BoxedList(table, rowHeight: 54, padding: UDSettingsMetrics.cardPadding, radius: UDSettingsMetrics.cardRadius)
        box.fill(with: list, insets: NSEdgeInsets(top: 12, left: 20, bottom: 12, right: 20))
        let noMatch = SlotView()

        let count = UDLabel(style: .note, color: UDNSColor.text3, lines: 1)
        let hint = UDLabel(String(localized: "首次连接或主机密钥变化时，uTerm 会要求你确认指纹后才信任。"), style: .note, color: UDNSColor.text3,
                           lines: 1, yieldsWidth: true)
        hint.alignment = .right
        let footer = NSView()
        footer.fill(with: UDDialogStack.row([count, hint], spacing: 16), insets: NSEdgeInsets(top: 9, left: 20, bottom: 9, right: 20))

        let content = UDDialogStack.group([searchBar, FillView.hairline(), box, noMatch, FillView.hairline(), footer], spacing: 0)
        let empty = EmptyStateView(symbol: "shield", title: KnownHostCopy.emptyTitle, message: KnownHostCopy.emptyMessage)
        fill(with: UDDialogStack.group([
            WindowTitleBarView(title: String(localized: "已知主机指纹"), symbol: "shield").pinned(height: WindowTitleBarView.height),
            content, empty,
        ], spacing: 0))

        observe {
            count.text = String(localized: "\(hosts.items.count) 台已知主机")
            content.isHidden = hosts.items.isEmpty
            empty.isHidden = !hosts.items.isEmpty
        }
        observe({ (hosts.items.filter { $0.matches(state.query) }, state.query) }, apply: { rows, query in
            table.show(rows)
            list.fit(rows: rows.count)
            box.isHidden = rows.isEmpty
            noMatch.show(rows.isEmpty ? EmptyStateView(symbol: "magnifyingglass", title: String(localized: "没有匹配「\(query)」的主机")) : nil)
        })
    }

    private func confirmDelete(_ host: KnownHost) {
        confirmDeletion(KnownHostCopy.deleteTitle(address: host.displayAddress), KnownHostCopy.deleteMessage) { [weak self] in
            guard let self else { return }
            KnownHostLibrary.delete(host, in: context)
            hosts.reload()
        }
    }
}

/// 一条已知主机：地址 / 指纹（等宽，可选中复制）、密钥类型、信任日期、删除钮。
private final class KnownHostCell: NSView {
    private let address = UDLabel(lines: 1, yieldsWidth: true)
    private let fingerprint = UDLabel(style: .code, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private let keyType = UDBadgeView(chip: "")
    private let date = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
    private let remove: UDIconButtonView
    private var host: KnownHost?

    init(onDelete: @escaping (KnownHost) -> Void) {
        remove = UDIconButtonView(systemImage: "trash", side: 26, style: .danger)
        super.init(frame: .zero)
        remove.toolTip = String(localized: "删除")
        remove.onPress = { [weak self] in if let host = self?.host { onDelete(host) } }
        fingerprint.isSelectable = true
        let icon = SymbolTile("checkmark.shield.fill", side: UDSettingsMetrics.listIcon, tint: UDNSColor.success)
        let text = UDDialogStack.group([address, fingerprint], spacing: UDSettingsMetrics.textGap)
        text.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = UDDialogStack.row([icon, text, keyType, date, remove], spacing: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UDSettingsMetrics.rowInset),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UDSettingsMetrics.rowInset),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ host: KnownHost) {
        self.host = host
        address.text = host.displayAddress
        fingerprint.text = host.fingerprint
        keyType.text = host.keyTypeLabel
        date.text = host.trustedDateText
        remove.accessibilityName = String(localized: "删除 \(host.displayAddress) 的指纹")
    }
}
