import UDesignKit
import SwiftUI
import SwiftData
import AppKit

/// SSH 配置导入向导（设计稿 import-config.jsx）。3 阶段：选目录 → 检查与选择 → 完成。
/// 独立 Window；沙箱下用 NSOpenPanel 选 ~/.ssh 目录拿安全作用域。
struct SSHConfigImportView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var profiles: [ServerProfile]

    enum Phase { case pick, review, done }
    @State private var phase: Phase = .pick
    @State private var rows: [ImportRow] = []
    @State private var selection: Set<String> = []
    @State private var dir: URL?
    @State private var result = SSHConfigImporter.Result()
    @State private var pickError: String?
    @State private var stagingRoot: URL?

    var body: some View {
        VStack(spacing: 0) {
            ImportTitleBar()
            phaseSteps
            Group {
                switch phase {
                case .pick:   pickPane
                case .review: reviewPane
                case .done:   donePane
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 680, minHeight: 520)
        .ignoresSafeArea(.container, edges: .top)
        .background(UD.bg)
        .background { WorkspaceWindowChrome(serverName: String(localized: "导入 SSH 配置")) }
        .onAppear { consumeInboxOrResetIfDone() }
        .onChange(of: ImportInbox.shared.serial) { _, _ in consumeInbox() }
        .onDisappear { cleanupStaging() }
    }

    private var phaseSteps: some View {
        HStack(spacing: 16) {
            stepLabel(String(localized: "选择文件", comment: "导入 SSH 配置的步骤"), .pick)
            stepLabel(String(localized: "检查与选择", comment: "导入 SSH 配置的步骤"), .review)
            stepLabel(String(localized: "完成", comment: "导入 SSH 配置的步骤"), .done)
            Spacer()
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1) }
    }

    private func stepLabel(_ title: String, _ p: Phase) -> some View {
        Text(title).font(UD.caption)
            .foregroundStyle(phase == p ? UD.accentInk : UD.text4)
    }

    // MARK: pick

    private var pickPane: some View {
        VStack(spacing: 14) {
            Spacer()
            Text("选择你的 ~/.ssh 目录").font(UD.body).foregroundStyle(UD.text2)
            Text("受 App 沙盒限制，需要选择目录才能读取 config 与私钥").font(UD.caption).foregroundStyle(UD.text4)
            Button("选择 ~/.ssh 目录…") { pickDirectory() }
                .buttonStyle(.borderedProminent)
            if let pickError { Text(pickError).font(UD.caption).foregroundStyle(UD.danger) }
            Spacer()
        }
    }

    private func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "选择 ~/.ssh 目录（用于读取 config 与私钥）")
        if let home = FileManager.default.homeDirectoryForCurrentUser as URL? {
            panel.directoryURL = home.appendingPathComponent(".ssh")
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let configURL = url.appendingPathComponent("config")
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else {
            pickError = String(localized: "该目录下没有可读的 config 文件"); return
        }
        let hosts = parseSSHConfig(text)
        guard !hosts.isEmpty else { pickError = String(localized: "config 里没有解析到任何 Host"); return }
        dir = url
        rows = SSHConfigImporter.plan(hosts, existingNames: Set(profiles.map(\.name)))
        selection = Set(rows.filter { !$0.host.isWildcard && !$0.existing }.map(\.id))
        pickError = nil
        phase = .review
    }

    // MARK: review

    private var reviewPane: some View {
        VStack(spacing: 0) {
            ScrollView {
                // 懒栈：~/.ssh/config 里 2000 条 Host 的机器上，原来的 `VStack`
                // 会在进入复核页的那一帧把 2000 行全建出来。
                LazyVStack(spacing: 1) {
                    ForEach(rows) { row in importRowView(row) }
                }
                .padding(12)
            }
            Rectangle().fill(UD.border).frame(height: 1)
            HStack {
                Button("返回") { phase = .pick }.buttonStyle(.udPlain).foregroundStyle(UD.text3)
                Spacer()
                Button("导入 \(selection.count) 台") { runImport() }
                    .buttonStyle(.borderedProminent)
                    .disabled(selection.isEmpty)
            }
            .padding(12)
        }
    }

    private func importRowView(_ row: ImportRow) -> some View {
        let h = row.host
        let disabled = h.isWildcard
        let userPrefix = h.user.isEmpty ? "" : h.user + "@"
        let endpoint = userPrefix + h.hostName + ":" + String(h.port)
        let identityShort = h.identityFile.map { "  ·  " + ($0 as NSString).lastPathComponent } ?? ""
        let identityFull = h.identityFile.map { "  ·  " + $0 } ?? ""
        return HStack(spacing: 10) {
            Image(systemName: selection.contains(row.id) ? "checkmark.square.fill" : "square")
                .foregroundStyle(disabled ? UD.text4 : (selection.contains(row.id) ? UD.accentInk : UD.text3))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(h.alias).font(UD.body).foregroundStyle(UD.text)
                    if h.isWildcard { tag(Self.wildcardTag, UD.text4) }
                    if row.existing { tag(Self.existingTag, UD.caution) }
                }
                // 去掉每行的 `.help`：tooltip 的 NSTrackingArea 是按行建的，
                // 2000 行就是 2000 个（playbook「.help tooltip 风暴」）。完整的
                // endpoint / 私钥路径改挂到行的 AX 值上，读屏仍拿得到。
                Text(endpoint + identityShort)
                    .font(UD.monoMetric).foregroundStyle(UD.text4)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .opacity(disabled ? 0.5 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !disabled else { return }
            if selection.contains(row.id) { selection.remove(row.id) } else { selection.insert(row.id) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(selection.contains(row.id) ? .isSelected : [])
        .accessibilityLabel(([h.alias]
            + (h.isWildcard ? [Self.wildcardTag] : [])
            + (row.existing ? [Self.existingTag] : []))
            .joined(separator: String(localized: "，", comment: "无障碍标签里主机别名与标记之间的分隔符")))
        .accessibilityValue(endpoint + identityFull)
        // `onTapGesture` 不带 AX 默认动作：只标 `.isButton` 的话读屏 / 全键盘
        // 控制按下去勾不上也取消不掉。显式补一条与手势同语义的默认动作。
        .accessibilityAction {
            guard !disabled else { return }
            if selection.contains(row.id) { selection.remove(row.id) } else { selection.insert(row.id) }
        }
    }

    private static var wildcardTag: String {
        String(localized: "通配", comment: "SSH config 里用了通配符的 Host")
    }
    private static var existingTag: String {
        String(localized: "已存在", comment: "SSH config 里的这台主机已在 uTerm 里")
    }

    private func tag(_ s: String, _ c: Color) -> some View {
        Text(s).font(.system(size: 9)).foregroundStyle(c)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background { RoundedRectangle(cornerRadius: 3).fill(c.opacity(0.14)) }
    }

    private func runImport() {
        guard let dir else { return }
        result = SSHConfigImporter(context: modelContext).run(rows: rows, selected: selection, dir: dir)
        phase = .done
        cleanupStaging()  // run 已读完私钥，安全释放拷贝
    }

    // MARK: 拖放预载

    /// 拖放把解析结果放进 ImportInbox：载入 rows + 默认勾选，直接进 review。
    private func consumeInbox() {
        guard let p = ImportInbox.shared.take() else { return }
        cleanupStaging()  // 先删上一份未用的 staging
        rows = p.rows
        dir = p.dir
        stagingRoot = p.stagingRoot
        selection = Set(rows.filter { !$0.host.isWildcard && !$0.existing }.map(\.id))
        pickError = nil
        phase = .review
    }

    /// 首次打开：有 pending 就消费（窗口已开走 onChange）；否则若停在 done 则重置回 pick。
    private func consumeInboxOrResetIfDone() {
        if ImportInbox.shared.pending != nil {
            consumeInbox()
        } else if phase == .done {
            phase = .pick
            rows = []
            selection = []
            pickError = nil
        }
    }

    /// 删除 staging（拖放路径才有；NSOpenPanel 路径 stagingRoot 恒 nil）。幂等。
    private func cleanupStaging() {
        if let r = stagingRoot {
            try? FileManager.default.removeItem(at: r)
            stagingRoot = nil
        }
    }

    // MARK: done

    private var donePane: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "checkmark.circle.fill").font(.system(size: 36)).foregroundStyle(UD.success)
            Text("导入完成").font(.system(size: 16, weight: .medium)).foregroundStyle(UD.text)
            Text("新建 \(result.created) · 更新 \(result.updated) · 导入密钥 \(result.keysImported) · 关联已有密钥 \(result.keysLinked) · 跳过密钥 \(result.keysSkipped)")
                .font(UD.caption).foregroundStyle(UD.text3)
            HStack(spacing: 10) {
                Button("再次导入") { phase = .pick; rows = []; selection = [] }.buttonStyle(.udPlain).foregroundStyle(UD.accentInk)
            }
            .padding(.top, 8)
            Spacer()
        }
    }
}

private struct ImportTitleBar: View {
    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 84)
            Text("导入 SSH 配置").font(.system(size: 13, weight: .medium)).foregroundStyle(UD.text2)
                .allowsHitTesting(false)   // 纯展示，不截走标题栏双击 / 拖动
            Spacer()
        }
        .frame(height: 38).frame(maxWidth: .infinity)
        .background { WindowDragHandle() }
        .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1) }
    }
}
