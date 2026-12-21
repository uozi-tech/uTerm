import AppKit
import SwiftUI
import UDesignKit

/// 欢迎窗口里的「Provider」：各个 Provider 给这台设备列出的目标，一个 Provider 一段，一个目标一张卡片。
/// 点卡片打开它的第一个入口（有画面开屏幕窗口，没有画面开终端，再没有开文件，见 `ProviderTarget.entryPoints`），
/// 终端、文件另在卡片尾部各有一个图标按钮，右键菜单列出全部入口。终端是终端窗口里的一个标签，文件一扇窗口。
/// 添加、重新授权、移除 Provider 在齿轮后面的管理面板里（`ProviderSettingsGroup`）。
struct ProviderPane: View {
    @Environment(ProviderDirectory.self) private var directory
    @Environment(ProviderEnrollment.self) private var enrollment: ProviderEnrollment?
    @Environment(\.openWindow) private var openWindow
    @State private var refreshing = false
    /// 账户管理面板（添加、重新授权、移除）开着。
    @State private var managing = false
    /// 这一次是从「添加 Provider」打开的：地址框直接拿到焦点。
    @State private var adding = false
    /// 右键菜单里点了「命令行自动 sudo…」的那个目标。
    @State private var sudoRow: ProviderDirectory.Row?

    var body: some View {
        Group {
            if directory.accounts.isEmpty {
                ProviderPaneEmptyState(onAdd: { openSettings(adding: true) })
            } else {
                VStack(spacing: 0) {
                    header
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            ForEach(directory.sections) { section in
                                sectionView(section)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(UD.panel)
        .sheet(isPresented: $managing) {
            RemoteManageSheet(title: String(localized: "管理 Provider")) {
                ProviderSettingsGroup(startsAdding: adding)
            }
        }
        .sheet(item: $sudoRow) { row in
            ProviderSudoForm(directory: directory, scope: .target(row))
        }
        // 从链接或命令行来的添加：确认与核对码都在管理面板里，替用户打开它。
        .onChange(of: enrollment?.needsAttention, initial: true) { _, needed in
            if needed == true, !managing { openSettings() }
        }
        // 目录自己按间隔限流（协议第 4 节：至多每 60 秒一次）。
        .task { await directory.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await directory.refresh() }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            // 只有一个 Provider 时名字就放在这一行，下面不再重复一遍。
            if let only = soleSection {
                sectionTitle(only)
            } else {
                Text("Provider", comment: "设置分组：提供远程目标的服务")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(UD.text4)
                    .tracking(0.3)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer()
            UDRefreshButton(isRefreshing: refreshing, size: 22, label: Text("刷新列表")) { refresh() }
                .help(Text("刷新列表"))
            UDIconButton(systemImage: "plus") { openSettings(adding: true) }
                .help(Text("添加 Provider"))
                .accessibilityLabel(Text("添加 Provider"))
            UDIconButton(systemImage: "gearshape") { openSettings() }
                .help(Text("管理 Provider"))
                .accessibilityLabel(Text("管理 Provider"))
        }
        .padding(.leading, 16)
        .padding(.trailing, 16)
        .frame(height: 44)
    }

    private var soleSection: ProviderDirectory.Section? {
        directory.sections.count == 1 ? directory.sections.first : nil
    }

    private func sectionTitle(_ section: ProviderDirectory.Section) -> some View {
        HStack(spacing: 6) {
            Text(section.account.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(UD.text)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            if section.unreachable || directory.problems[section.account.id] != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(UD.caution)
                    .help(directory.problems[section.account.id]
                          ?? String(localized: "无法连接此 Provider，显示的是上次获取的目标。"))
            }
        }
    }

    private func sectionView(_ section: ProviderDirectory.Section) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if soleSection == nil { sectionTitle(section) }
            if section.rows.isEmpty {
                Text("此 Provider 未向这台设备提供目标。")
                    .font(.system(size: 12))
                    .foregroundStyle(UD.text3)
            } else {
                let groups = ProviderTargetGroup.groups(of: section.rows)
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        // 只有一种目标时图标已经说明白了，不另加标题。
                        if groups.count > 1 {
                            Text(verbatim: "\(group.title)  \(group.rows.count)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(UD.text3)
                                .accessibilityAddTraits(.isHeader)
                        }
                        grid(group.rows)
                    }
                    .padding(.top, group.id == groups.first?.id ? 0 : 6)
                }
            }
        }
    }

    private func grid(_ rows: [ProviderDirectory.Row]) -> some View {
        // 最窄也放得下「型号 · 系统版本」那一行（如「Mac16,10 · macOS 27.2.1」）。
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 232, maximum: 360), spacing: 8, alignment: .top)],
                  alignment: .leading, spacing: 8) {
            ForEach(rows) { row in
                ProviderTargetCard(row: row) { entry in open(row, entry) }
                    .contextMenu {
                        ForEach(row.target.entryPoints, id: \.self) { entry in
                            Button { open(row, entry) } label: {
                                Label(entry.actionTitle, systemImage: entry.systemImage)
                            }
                            .disabled(!row.offers(entry))
                        }
                        if !row.target.entryPoints.isEmpty { Divider() }
                        // 命令行的 `run --sudo` 走命令通道：没有它的目标不给这一项。
                        if row.target.has(.exec) {
                            Button { sudoRow = row } label: {
                                Label(String(localized: "命令行自动 sudo…"), systemImage: "lock.shield")
                            }
                        }
                        Button("刷新列表") { refresh() }
                    }
            }
        }
    }

    private func refresh() {
        guard !refreshing else { return }
        refreshing = true
        Task {
            await directory.refresh(force: true)
            refreshing = false
        }
    }

    /// `entry` 为 nil 是点了卡片：开第一个入口。打开前的本机验证：屏幕、文件在各自的窗口里验，终端在这里验
    ///（标签开进已有的终端窗口，没有单独的窗口可以先打开）。
    private func open(_ row: ProviderDirectory.Row, _ entry: ProviderEntryPoint? = nil) {
        guard let entry = entry ?? row.primaryEntry, row.offers(entry) else { return }
        switch entry {
        case .screen:
            openWindow(value: ProviderViewerWindowID(rowID: row.id))
        case .terminal:
            let directory = self.directory, openWindow = self.openWindow
            Task {
                guard await directory.confirmOpening(row.target, for: .terminal) else { return }
                TerminalWindowRouter.shared.openTab(serverID: row.hostID) { openWindow(value: $0) }
            }
        case .files:
            openWindow(value: ProviderFilesWindowID(hostID: row.hostID))
        }
    }

    private func openSettings(adding: Bool = false) {
        self.adding = adding
        managing = true
    }
}

/// 同一个 Provider 的目标按种类分开排：Mac 一组、iOS 虚拟机一组、不认识的放最后。组内顺序跟着 Provider。
struct ProviderTargetGroup: Identifiable {
    let kind: ProviderTargetKind?
    let rows: [ProviderDirectory.Row]

    var id: String { kind?.rawValue ?? "" }

    var title: String {
        switch kind {
        case .mac: "Mac"
        case .host: String(localized: "主机")
        case .iosVM: String(localized: "iOS 虚拟机", comment: "Provider 目标的种类")
        case nil: String(localized: "其他", comment: "Provider 目标的种类：这个版本不认识的")
        }
    }

    static func groups(of rows: [ProviderDirectory.Row]) -> [ProviderTargetGroup] {
        [ProviderTargetKind.mac, .iosVM, .host, nil].compactMap { kind in
            let matching = rows.filter { $0.target.knownKind == kind }
            return matching.isEmpty ? nil : ProviderTargetGroup(kind: kind, rows: matching)
        }
    }
}

/// 一个目标的卡片：头像与「我的 Mac」「主机」同一个（圆角方块 + 右下角镂空的状态点），右边是名字与说明，
/// 尾部是终端、文件的图标按钮（有才放）。打不开的头像灰掉，点了没反应。
///
/// 底色用主机列表那两档中性灰，不加描边：设计系统里灰底的边界全靠填充，描边只给白底容器与浮层。
private struct ProviderTargetCard: View {
    let row: ProviderDirectory.Row
    /// nil = 点了卡片本身（开第一个入口）。
    let onOpen: (ProviderEntryPoint?) -> Void

    @State private var hover = false

    private static let avatarSize: CGFloat = 32
    private static let quickButtonSize: CGFloat = 26

    private var symbol: String {
        switch row.target.knownKind {
        case .mac: return "desktopcomputer"
        case .host: return "server.rack"
        case .iosVM: return "iphone"
        case nil: return "questionmark.square.dashed"
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let quick = row.quickEntries
        Button { onOpen(nil) } label: {
            HStack(spacing: 12) {
                avatar
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.target.name)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(row.canOpen ? UD.text : UD.text3)
                    if let caption = row.cardCaption, !caption.isEmpty {
                        Text(verbatim: caption)
                            .font(.system(size: 12))
                            .foregroundStyle(UD.text3)
                    }
                }
                .lineLimit(1)
                .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.leading, 12)
            // 尾部按钮浮在上面（按钮不能套在按钮里），文字给它们让出位置。
            .padding(.trailing, 12 + CGFloat(quick.count) * Self.quickButtonSize)
            // 没有说明的卡片也和同一排的一样高。
            .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
            .background { shape.fill(Color.primary.opacity(hover && row.canOpen ? 0.06 : 0.028)) }
            .contentShape(shape)
        }
        .buttonStyle(.udPlain)
        .overlay(alignment: .trailing) {
            HStack(spacing: 0) {
                ForEach(quick, id: \.self) { entry in
                    UDIconButton(systemImage: entry.systemImage, size: Self.quickButtonSize,
                                 label: Text(entry.actionTitle)) { onOpen(entry) }
                        .help(Text(entry.actionTitle))
                }
            }
            .padding(.trailing, 8)
        }
        // 不用 `.disabled`：它把整张卡再压暗一层，「为什么打不开」就看不清了。点了不动由 `open(_:)` 拦。
        .onHover { hover = $0 }
        // 打不开的原因一行放不下时：悬停看全文。
        .help(row.canOpen ? row.target.detail ?? "" : row.status)
        .accessibilityElement(children: .combine)
        // 角标是给眼睛看的：读屏靠这一句知道可不可用。
        .accessibilityValue(Text(row.status))
        .accessibilityRemoveTraits(row.canOpen ? [] : .isButton)
    }

    private var avatar: some View {
        let metrics = HostAvatarMetrics(size: Self.avatarSize)
        let tint = row.canOpen ? UD.accentInk : UD.text4
        return Image(systemName: symbol)
            .font(.system(size: Self.avatarSize * 0.45, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: Self.avatarSize, height: Self.avatarSize)
            .background(tint.opacity(0.14),
                        in: HostAvatarShape(cornerRadius: metrics.cornerRadius, cutoutDiameter: metrics.cutoutDiameter,
                                            cutoutOffset: metrics.cutoutOffset))
            .overlay(alignment: .bottomTrailing) {
                Circle()
                    .fill(row.canOpen ? UD.success : UD.text4)
                    .frame(width: metrics.badge, height: metrics.badge)
                    .offset(x: metrics.badgeOffset, y: metrics.badgeOffset)
            }
            .accessibilityHidden(true)
    }
}

/// 还没添加任何 Provider。
private struct ProviderPaneEmptyState: View {
    let onAdd: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "server.rack")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(UD.text4)
            Text("还没有添加 Provider")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(UD.text)
                .padding(.top, 16)
            Text("添加 Provider 后，可打开它提供的 Mac、iOS 虚拟机与主机的屏幕、终端和文件。")
                .font(.system(size: 12.5))
                .foregroundStyle(UD.text3)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(maxWidth: 380)
                .padding(.top, 8)
            Text(ProviderCopy.trustNotice)
                .font(.system(size: 12))
                .foregroundStyle(UD.text4)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(maxWidth: 380)
                .padding(.top, 10)
            UDButton(title: String(localized: "添加 Provider…"), style: .primary, systemImage: "plus", action: onAdd)
                .padding(.top, 22)
            UDButton(title: String(localized: "查看协议文档"), style: .link) {
                NSWorkspace.shared.open(ProviderCopy.protocolDocURL)
            }
            .padding(.top, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}
