import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// SSH 配置导入向导（设计稿 import-config.jsx）。3 阶段：选目录 → 检查与选择 → 完成。
/// 沙箱下用 NSOpenPanel 选 ~/.ssh 目录拿安全作用域。
struct SSHConfigImportView: View {
    @Environment(\.modelContext) private var context

    var body: some View {
        AppKitHost { SSHConfigImportPage(context: context) }
            .frame(minWidth: 680, minHeight: 520)
            .ignoresSafeArea(.container, edges: .top)
            .background(UD.bg)
            .background { WorkspaceWindowChrome(serverName: String(localized: "导入 SSH 配置")) }
    }
}

private final class SSHConfigImportPage: SettingsSectionView {
    enum Phase: CaseIterable {
        case pick
        case review
        case done

        var title: String {
            switch self {
            case .pick: String(localized: "选择文件", comment: "导入 SSH 配置的步骤")
            case .review: String(localized: "检查与选择", comment: "导入 SSH 配置的步骤")
            case .done: String(localized: "完成", comment: "导入 SSH 配置的步骤")
            }
        }
    }

    @MainActor @Observable
    final class State {
        var phase = Phase.pick
        var rows: [ImportRow] = []
        var selection: Set<String> = []
        var problem: String?
        var result = SSHConfigImporter.Result()

        func toggle(_ row: ImportRow) {
            guard !row.host.isWildcard else { return }
            if selection.contains(row.id) { selection.remove(row.id) } else { selection.insert(row.id) }
        }

        func review(_ rows: [ImportRow]) {
            self.rows = rows
            selection = Set(rows.filter { !$0.host.isWildcard && !$0.existing }.map(\.id))
            problem = nil
            phase = .review
        }

        func restart() {
            phase = .pick
            rows = []
            selection = []
            problem = nil
        }
    }

    private let context: ModelContext
    private let state = State()
    private var directory: URL?
    /// 拖放路径才有：私钥先拷到这里，读完就删。
    private var stagingRoot: URL?

    init(context: ModelContext) {
        self.context = context
        super.init()
        let panes: [(Phase, NSView)] = [(.pick, pickPane()), (.review, reviewPane()), (.done, donePane())]
        let titleBar = WindowTitleBarView(title: String(localized: "导入 SSH 配置"))
        fill(with: UDDialogStack.group([titleBar.pinned(height: WindowTitleBarView.height), steps(), FillView.hairline()] + panes.map(\.1), spacing: 0))
        observe { [state] in for (phase, pane) in panes { pane.isHidden = phase != state.phase } }
        observe({ ImportInbox.shared.serial }, apply: { [weak self] _ in self?.consumeInbox() })
    }

    /// 窗口关掉时把没用上的拷贝删掉。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cleanupStaging() }
    }

    private func steps() -> NSView {
        let labels = Phase.allCases.map { ($0, UDLabel($0.title, style: .label, lines: 1)) }
        observe { [state] in
            for (phase, label) in labels { label.color = phase == state.phase ? UDNSColor.accentInk : UDNSColor.text3 }
        }
        let bar = NSView()
        bar.fill(with: UDDialogStack.row(labels.map(\.1) + [UDDialogStack.spacer()], spacing: 16),
                 insets: NSEdgeInsets(top: 12, left: 20, bottom: 12, right: 20))
        return bar
    }

    // MARK: - 选目录

    private func pickPane() -> NSView {
        let problem = FormParts.problem()
        problem.alignment = .center
        observe { [state] in FormParts.show(state.problem, in: problem) }
        let choose = UDButtonView(String(localized: "选择 ~/.ssh 目录…")) { [weak self] in self?.chooseDirectory() }
        let action = NSStackView(views: [choose, problem])
        action.orientation = .vertical
        action.spacing = 12
        return EmptyStateView(symbol: "folder", title: String(localized: "选择你的 ~/.ssh 目录"),
                              message: String(localized: "受 App 沙盒限制，需要选择目录才能读取 config 与私钥"), action: action)
    }

    private func chooseDirectory() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "选择 ~/.ssh 目录（用于读取 config 与私钥）")
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK, let url = panel.url { self?.read(url) }
        }
    }

    private func read(_ url: URL) {
        guard let text = try? String(contentsOf: url.appendingPathComponent("config"), encoding: .utf8) else {
            state.problem = String(localized: "该目录下没有可读的 config 文件")
            return
        }
        let hosts = parseSSHConfig(text)
        guard !hosts.isEmpty else {
            state.problem = String(localized: "config 里没有解析到任何 Host")
            return
        }
        directory = url
        let names = (try? context.fetch(FetchDescriptor<ServerProfile>()))?.map(\.name) ?? []
        state.review(SSHConfigImporter.plan(hosts, existingNames: Set(names)))
    }

    // MARK: - 检查与选择

    private struct Row {
        let row: ImportRow
        let isSelected: Bool
    }

    private func reviewPane() -> NSView {
        // ~/.ssh/config 里可能有上千条 Host，只建露出来的行。
        let table = ListTable<Row, ImportRowCell>(
            rowHeight: 48, spacing: 1, insets: NSEdgeInsets(top: 12, left: 0, bottom: 12, right: 0),
            make: { [state] in ImportRowCell { state.toggle($0) } }, configure: { $0.show($1.row, isSelected: $1.isSelected) })
        observe({ [state] in state.rows.map { Row(row: $0, isSelected: state.selection.contains($0.id)) } }, apply: { table.show($0) })
        let back = UDButtonView(String(localized: "返回"), style: .ghost) { [state] in state.phase = .pick }
        let run = UDButtonView("") { [weak self] in self?.runImport() }
        observe { [state] in
            run.title = String(localized: "导入 \(state.selection.count) 台")
            run.isEnabled = !state.selection.isEmpty
        }
        let footer = NSView()
        footer.fill(with: UDDialogStack.row([back, UDDialogStack.spacer(), run]), insets: NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12))
        return UDDialogStack.group([table, FillView.hairline(), footer], spacing: 0)
    }

    private func runImport() {
        guard let directory else { return }
        state.result = SSHConfigImporter(context: context).run(rows: state.rows, selected: state.selection, dir: directory)
        state.phase = .done
        cleanupStaging()   // 私钥已经读完
    }

    // MARK: - 完成

    private func donePane() -> NSView {
        let summary = UDLabel(style: .note, color: UDNSColor.text3)
        summary.alignment = .center
        observe { [state] in
            let result = state.result
            summary.text = String(localized: "新建 \(result.created) · 更新 \(result.updated) · 导入密钥 \(result.keysImported) · 关联已有密钥 \(result.keysLinked) · 跳过密钥 \(result.keysSkipped)")
        }
        let again = UDButtonView(String(localized: "再次导入"), style: .link) { [state] in state.restart() }
        let content = NSStackView(views: [UDSymbolView("checkmark.circle.fill", size: 36, color: UDNSColor.success),
                                          UDLabel(String(localized: "导入完成"), style: .section), summary, again])
        content.orientation = .vertical
        content.spacing = 10
        content.translatesAutoresizingMaskIntoConstraints = false
        let pane = NSView()
        pane.addSubview(content)
        pane.setContentHuggingPriority(.init(1), for: .vertical)
        NSLayoutConstraint.activate([
            content.centerXAnchor.constraint(equalTo: pane.centerXAnchor), content.centerYAnchor.constraint(equalTo: pane.centerYAnchor),
            content.widthAnchor.constraint(lessThanOrEqualTo: pane.widthAnchor, constant: -48),
        ])
        return pane
    }

    // MARK: - 拖放预载

    /// 拖放把解析结果放进 `ImportInbox`：载入并默认勾选，直接到「检查与选择」。窗口已经开着时靠 `serial` 变化进来。
    private func consumeInbox() {
        guard let pending = ImportInbox.shared.take() else { return }
        cleanupStaging()   // 上一份没用上的
        directory = pending.dir
        stagingRoot = pending.stagingRoot
        state.review(pending.rows)
    }

    private func cleanupStaging() {
        guard let stagingRoot else { return }
        try? FileManager.default.removeItem(at: stagingRoot)
        self.stagingRoot = nil
    }
}

/// 一条 Host：勾选框、别名与标记、地址。整行可点；通配的不能选。
private final class ImportRowCell: NSView {
    private let button = HoverRow("")
    private let check = UDSymbolView("square", size: 14, color: UDNSColor.text3)
    private let checked = UDSymbolView("checkmark.square.fill", size: 14, color: UDNSColor.accentInk)
    private let alias = UDLabel(lines: 1, yieldsWidth: true)
    private let wildcard = UDBadgeView(chip: ImportRowCell.wildcardTag, tint: UDNSColor.text3)
    private let existing = UDBadgeView(chip: ImportRowCell.existingTag, tint: UDNSColor.caution)
    private let endpoint = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private var row: ImportRow?

    private static let wildcardTag = String(localized: "通配", comment: "SSH config 里用了通配符的 Host")
    private static let existingTag = String(localized: "已存在", comment: "SSH config 里的这台主机已在 uTerm 里")

    init(onToggle: @escaping (ImportRow) -> Void) {
        super.init(frame: .zero)
        button.onPress = { [weak self] in if let row = self?.row { onToggle(row) } }
        alias.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let title = UDDialogStack.row([alias, wildcard, existing, UDDialogStack.spacer()], spacing: 6)
        button.fill(with: UDDialogStack.row([check, checked, UDDialogStack.group([title, endpoint], spacing: 2)], spacing: 10),
                    insets: NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10))
        fill(with: button, insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ row: ImportRow, isSelected: Bool) {
        self.row = row
        let host = row.host
        let address = (host.user.isEmpty ? "" : host.user + "@") + host.hostName + ":" + String(host.port)
        alias.text = host.alias
        wildcard.isHidden = !host.isWildcard
        existing.isHidden = !row.existing
        endpoint.text = address + (host.identityFile.map { "  ·  " + ($0 as NSString).lastPathComponent } ?? "")
        check.isHidden = isSelected
        checked.isHidden = !isSelected
        button.isEnabled = !host.isWildcard
        alphaValue = host.isWildcard ? 0.5 : 1
        let tags = (host.isWildcard ? [Self.wildcardTag] : []) + (row.existing ? [Self.existingTag] : [])
        button.setAccessibilityLabel(([host.alias] + tags).joined(separator: String(localized: "，", comment: "无障碍标签里主机别名与标记之间的分隔符")))
        // 截断掉的私钥完整路径给读屏留着；不挂悬停提示，上千行就是上千个跟踪区。
        button.setAccessibilityValue(address + (host.identityFile.map { "  ·  " + $0 } ?? ""))
        button.setAccessibilitySelected(isSelected)
    }
}
