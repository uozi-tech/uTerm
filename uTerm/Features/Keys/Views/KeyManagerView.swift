import AppKit
import SwiftData
import SwiftUI
import UDesignKit
import USSHKit

/// 密钥管理窗口（设计稿 `keys.jsx`）。集中式 SSH 密钥库：左列表 + 右详情，顶部可生成 / 导入。
///
/// 私钥正文走 `KeyStore`（钥匙串）；模型 `SSHKey` 只存可公开元数据。「使用此
/// 密钥的主机」从 `ServerProfile.keyID == key.id` 实时派生。
struct KeyManagerView: View {
    @Environment(\.modelContext) private var context

    var body: some View {
        AppKitHost { KeyManagerPage(context: context) }
            .frame(minWidth: 820, minHeight: 560)
            .ignoresSafeArea(.container, edges: .top)
            .background(UD.bg)
            .background { WorkspaceWindowChrome(serverName: String(localized: "密钥管理")) }
    }
}

private final class KeyManagerPage: SettingsSectionView {
    enum Pane: Equatable {
        case key(UUID?)
        case generating
        case importing
    }

    @MainActor @Observable
    final class State {
        var pane: Pane = .key(nil)
        var selectedID: UUID? { if case .key(let id) = pane { id } else { nil } }
    }

    private struct Row {
        let key: SSHKey
        let hostCount: Int
        let isSelected: Bool
    }

    private let context: ModelContext
    private let keys: ModelQuery<SSHKey>
    private let profiles: ModelQuery<ServerProfile>
    private let state = State()
    private let detail = NSView()

    init(context: ModelContext) {
        self.context = context
        keys = ModelQuery(context, sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        profiles = ModelQuery(context)
        state.pane = .key(keys.items.first?.id)
        super.init()
        let columns = UDDialogStack.row([makeSidebar().pinned(width: 260), FillView.hairline(vertical: true), detail], spacing: 0)
        for view in columns.arrangedSubviews { view.heightAnchor.constraint(equalTo: columns.heightAnchor).isActive = true }
        detail.setContentHuggingPriority(.init(1), for: .horizontal)
        let titleBar = WindowTitleBarView(title: String(localized: "密钥管理"), symbol: "key.fill")
        fill(with: UDDialogStack.group([titleBar.pinned(height: WindowTitleBarView.height), columns], spacing: 0))
        // 生成、导入途中列表变了（iCloud 同步）不重建：填到一半的表单要留着。
        observe({ [state, keys] in
            let id = state.selectedID
            return (state.pane, keys.items.contains { $0.id == id })
        }, apply: { [weak self] pane, _ in self?.showDetail(pane) })
    }

    // MARK: - 左列表

    private func makeSidebar() -> NSView {
        let generate = UDButtonView(String(localized: "生成", comment: "生成新的 SSH 密钥"), systemImage: "plus") { [state] in state.pane = .generating }
        let importKey = UDButtonView(String(localized: "导入", comment: "导入已有的 SSH 私钥"), style: .secondary,
                                     systemImage: "square.and.arrow.down") { [state] in state.pane = .importing }
        let actions = NSView()
        actions.fill(with: UDDialogStack.row([generate, importKey, UDDialogStack.spacer()], spacing: 6),
                     insets: NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10))

        let table = ListTable<Row, KeyRow>(rowHeight: 54, insets: NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0),
                                           make: { [state] in KeyRow { state.pane = .key($0) } },
                                           configure: { $0.show($1.key, hostCount: $1.hostCount, isSelected: $1.isSelected) })
        let empty = EmptyStateView(symbol: "key", title: String(localized: "还没有密钥"), message: String(localized: "点击「生成」或「导入」添加第一把密钥"))
        observe({ [keys, profiles, state] in
            // 一趟聚合成 [keyID: 台数]，不按行去扫全部主机。
            let counts = SSHKeyLibrary.usageCounts(profiles.items)
            return keys.items.map { Row(key: $0, hostCount: counts[$0.id] ?? 0, isSelected: $0.id == state.selectedID) }
        }, apply: { rows in
            table.show(rows)
            table.isHidden = rows.isEmpty
            empty.isHidden = !rows.isEmpty
        })

        let count = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        observe { [keys] in count.text = String(localized: "\(keys.items.count) 把密钥") }
        let keychain = UDDialogStack.row([UDSymbolView("lock.fill", size: 10, color: UDNSColor.text3),
                                          UDLabel(String(localized: "钥匙串"), style: .label, color: UDNSColor.text3, lines: 1)], spacing: 4)
        let footer = NSView()
        footer.fill(with: UDDialogStack.row([count, keychain]), insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12))
        return UDDialogStack.group([actions, FillView.hairline(), table, empty, FillView.hairline(), footer], spacing: 0)
    }

    // MARK: - 右详情

    private func showDetail(_ pane: Pane) {
        detail.subviews.forEach { $0.removeFromSuperview() }
        switch pane {
        case .generating:
            detail.fill(with: KeyGeneratorPage(onCancel: { [weak self] in self?.showFirst() }, onCreate: { [weak self] in
                self?.insert($0, String("新生成的密钥"))
            }))
        case .importing:
            detail.fill(with: KeyImportPage(existingKeys: { [keys] in keys.items }, onCancel: { [weak self] in self?.showFirst() },
                                            onCreate: { [weak self] in self?.insert($0, String("导入的密钥")) }))
        case .key(let id):
            guard let key = keys.items.first(where: { $0.id == id }) else {
                detail.fill(with: EmptyStateView(symbol: "key", title: String(localized: "选择一把密钥")))
                return
            }
            detail.fill(with: KeyDetailPage(key: key, profiles: profiles, onRename: { [weak self] in
                key.name = $0
                self?.save(String("密钥改名"))
            }, onDelete: { [weak self] in self?.confirmDelete(key) }))
        }
    }

    private func showFirst() { state.pane = .key(nil) }

    private func insert(_ key: SSHKey, _ what: String) {
        context.insert(key)
        save(what)
        keys.reload()
        state.pane = .key(key.id)
    }

    /// 存盘失败不静默吞掉：记一笔，iCloud 同步出问题时查得到（数据仍在内存里，下次存盘会带上）。
    private func save(_ what: String) {
        do {
            try context.save()
        } catch {
            AppLogger.error("保存\(what)失败：\(error.localizedDescription)", category: "keys")
        }
    }

    private func confirmDelete(_ key: SSHKey) {
        let count = SSHKeyLibrary.users(of: key, in: profiles.items).count
        confirmDeletion(String(localized: "删除密钥「\(key.name)」？"), KeyDeleteCopy.message(hostCount: count)) { [weak self] in
            guard let self else { return }
            // 清钥匙串 + 解绑引用此密钥的服务器（连接时会回退/报缺密钥）+ 删行。
            let next = keys.items.first { $0.id != key.id }?.id
            state.pane = .key(next)
            SSHKeyLibrary(context: context, keyStore: KeyStore()).delete(key)
            keys.reload()
        }
    }
}

// MARK: - 列表行

private final class KeyRow: NSView {
    private let button: HoverRow
    private let avatar = SymbolTile("key.fill", side: 32)
    private let name = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1, yieldsWidth: true)
    private let lock = UDSymbolView("lock.fill", size: 8, color: UDNSColor.text3)
    private let detail = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private var keyID: UUID?

    init(onSelect: @escaping (UUID) -> Void) {
        button = HoverRow("")
        super.init(frame: .zero)
        button.onPress = { [weak self] in if let id = self?.keyID { onSelect(id) } }
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let title = UDDialogStack.row([name, lock, UDDialogStack.spacer()], spacing: 6)
        button.fill(with: UDDialogStack.row([avatar, UDDialogStack.group([title, detail], spacing: 2)], spacing: 10),
                    insets: NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10))
        fill(with: button, insets: NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ key: SSHKey, hostCount: Int, isSelected: Bool) {
        keyID = key.id
        name.text = key.name
        name.color = isSelected ? UDNSColor.text : UDNSColor.text2
        lock.isHidden = !key.hasPassphrase
        detail.text = String(localized: "\(key.typeLabel) · \(hostCount) 台主机")
        avatar.tint = key.type.tint
        button.isSelected = isSelected
        button.setAccessibilityLabel(String(localized: "\(key.name)，\(key.typeLabel)，\(hostCount) 台主机"))
    }
}

extension SSHKeyKind {
    var tint: NSColor {
        switch self {
        case .ed25519: UDNSColor.accentInk
        case .rsa: NSColor(Color(hex: 0xFBBF24))
        case .ecdsaP256, .ecdsaP384, .ecdsaP521: NSColor(Color(hex: 0x34D399))
        }
    }
}
