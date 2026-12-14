import SwiftUI

/// Provider 标签栈里往下推的页。
enum ProviderRoute: Hashable {
    /// 管理页（`ProviderSettingsScreen`）：已添加的、添加新的、本机验证。从添加链接进来时带着要添加的地址。
    case manage(MProviderLinkRequest?)
}

/// Provider 标签：每个添加过的 Provider 一组，它给的每个目标一张卡片（卡片样式同主机页）。
/// 能打开的点了先过订阅门禁与本机验证，再用远程桌面的全屏页打开（`MobileStore.openProviderViewer`）；
/// 打不开的（不可用、账户还没授权、需要更新的 uTerm）变灰、点了没反应。
struct ProviderScreen: View {
    /// 可选：样式画廊、探针等直接挂外壳的地方不注入它，那时按还没添加任何 Provider 显示，也不给添加入口。
    @Environment(ProviderDirectory.self) private var injected: ProviderDirectory?
    @Environment(MobileStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var path: NavigationPath
    /// 正在验证 / 打开的那一张：系统验证框出来之前连点两下不会开两个全屏页。
    @State private var opening: String?

    /// `path` 只给测试用：开出来就停在某一页上。
    init(path: NavigationPath = NavigationPath()) {
        _path = State(initialValue: path)
    }

    var body: some View {
        NavigationStack(path: $path) {
            MScreen(title: String(localized: "Provider", comment: "设置分组：提供远程目标的服务"),
                    sub: subtitle, maxContentWidth: M.gridContentWidth, embedsNavigationStack: false,
                    pinsHeader: true, actions: {
                if injected != nil {
                    MRoundBtn(icon: "gear", title: String(localized: "管理 Provider")) { manage() }
                }
            }) {
                if let directory = injected, !directory.isEmpty {
                    sections(directory)
                } else {
                    MEmptyState(icon: "display", title: String(localized: "还没有添加 Provider"),
                                message: String(localized: "Provider 是一个网络服务，列出你可以远程查看和控制的 Mac 与 iOS 虚拟机。添加之后，它给你的目标会出现在这里。"),
                                actionTitle: injected == nil ? nil : String(localized: "添加 Provider"),
                                action: injected == nil ? nil : { manage() })
                }
            }
            .refreshable { await injected?.refresh(force: true) }
            // 登记在栈根（MScreen）上，不放进卡片网格里。
            .navigationDestination(for: ProviderRoute.self) { route in
                switch route {
                case .manage(let link): ProviderSettingsScreen(initialEndpoint: link?.endpoint)
                }
            }
        }
        .task {
            guard let injected else { return }
            _ = ProviderNetworkPath.shared
            await injected.refresh()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, let injected else { return }
            Task { await injected.refresh() }
        }
        // 标签页第一次被选中时才建出来：链接先到、页面后建的情况靠 `initial` 接上。
        .onChange(of: store.providerLink, initial: true) { _, link in
            guard let link, injected != nil else { return }
            store.providerLink = nil
            path = NavigationPath([ProviderRoute.manage(link)])
        }
    }

    private var subtitle: String? {
        guard let injected, !injected.isEmpty else { return nil }
        let count = injected.sections.reduce(0) { $0 + $1.rows.count }
        return String(localized: "\(count) 个目标")
    }

    private func manage() {
        path.append(ProviderRoute.manage(nil))
    }

    // MARK: - 分组

    private func sections(_ directory: ProviderDirectory) -> some View {
        // Provider 只有几个、目标几十个，不用懒加载（为什么见 `MCardList.lazy`）。
        MCardList(alignment: .leading, lazy: false) {
            ForEach(directory.sections) { section in
                MSectionLabel(section.account.name)
                notice(section, directory: directory)
                if section.rows.isEmpty {
                    if section.account.isAuthorized {
                        Text("这个 Provider 没有给你任何目标")
                            .font(M.sans(13)).foregroundStyle(M.text4)
                            .frame(maxWidth: .infinity).padding(.vertical, 16)
                    }
                } else {
                    MCardGrid(lazy: false) {
                        ForEach(section.rows) { row in
                            ProviderTargetCard(row: row, opening: opening == row.id) { open(row, directory: directory) }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
    }

    /// 这一组的账户出了问题时，组名下面一条：要重新授权（点了去管理页）、取目录报的错、连不上。
    @ViewBuilder private func notice(_ section: ProviderDirectory.Section, directory: ProviderDirectory) -> some View {
        let problem = directory.problems[section.account.id]
        if !section.account.isAuthorized {
            Button { manage() } label: {
                ProviderNoticeCard(title: String(localized: "需要重新授权"), detail: problem, chevron: true)
            }
            .buttonStyle(MPressStyle())
        } else if let problem {
            ProviderNoticeCard(title: problem)
        } else if section.unreachable {
            ProviderNoticeCard(title: String(localized: "现在连不上这个 Provider，列出的是上次取到的目标。"))
        }
    }

    private func open(_ row: ProviderDirectory.Row, directory: ProviderDirectory) {
        guard row.canOpen, opening == nil else { return }
        store.openProviderViewer {
            // 订阅页买成功后会再跑一次：这时可能已经有一张在开了。
            guard opening == nil else { return nil }
            opening = row.id
            defer { opening = nil }
            guard await directory.confirmOpening(row.target) else { return nil }
            let rowID = row.id
            let limits = ProviderViewerStream.screenLimits()
            let session = ProviderDesktopSource.session(target: row.target, maxWidth: limits.long,
                                                        maxHeight: limits.short, maxFrameRate: limits.fps) { options in
                // 每次打开（含失败后重试）都按当时的目录与网络找：重试前账户可能重新授权过、可能换到了蜂窝网络。
                let options = ProviderViewerStream.adjusted(options, expensive: ProviderNetworkPath.shared.isExpensive)
                return directory.row(id: rowID).flatMap { directory.makeViewer(for: $0, options: options) }
            }
            return MProviderViewerRequest(target: row.target, session: session)
        }
    }
}

/// 一个目标的卡片（同主机页 `HostCard` 的版式）：种类图标、名字、分组与说明，下面一行状态与「只能观看」。
struct ProviderTargetCard: View {
    let row: ProviderDirectory.Row
    var opening = false
    var onOpen: () -> Void

    @Environment(\.mAccent) private var accent
    @Environment(\.mCardGridColumns) private var gridColumns
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let dimmed = !row.canOpen
        let tint = dimmed ? M.text3 : accent
        let large = dynamicTypeSize.isAccessibilitySize
        let caption = Self.caption(row.target)
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: Self.symbol(for: row.target))
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(tint)
                        .frame(width: 38, height: 38)
                        .background(tint.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: MRadius.md))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.target.name)
                            .font(M.sans(16, weight: .semibold))
                            .foregroundStyle(dimmed ? M.text3 : M.text)
                            .lineLimit(large ? 3 : 1)
                        // 多列时没有说明的也留出这一行，同一排的卡片才一样高。
                        if caption != nil || gridColumns > 1 {
                            Text(caption ?? " ")
                                .font(M.sans(12.5))
                                .foregroundStyle(M.text3)
                                .lineLimit(large ? 2 : 1)
                                .opacity(caption == nil ? 0 : 1)
                                .accessibilityHidden(caption == nil)
                        }
                    }
                    Spacer(minLength: 4)
                    if opening {
                        ProgressView()
                    } else if row.canOpen {
                        MIcon(name: "chev", size: 14, color: M.text4, weight: .semibold)
                    }
                }
                HStack(spacing: 6) {
                    MDot(color: row.canOpen ? M.success : M.text4, size: 7)
                        .accessibilityHidden(true)
                    Text(Self.statusLine(row))
                        .font(M.sans(12))
                        .foregroundStyle(M.text3)
                        .lineLimit(large ? nil : (gridColumns > 1 ? 1 : 2))
                    Spacer(minLength: 6)
                    if !row.target.canControl {
                        MChip(text: String(localized: "只能观看", comment: "远程目标的权限"), icon: "eye")
                    }
                }
                // 有没有「只能观看」的标记都一样高：同一排的卡片底边对齐。
                .frame(minHeight: 24)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(M.card)
            .clipShape(RoundedRectangle(cornerRadius: MRadius.card))
            .contentShape(RoundedRectangle(cornerRadius: MRadius.card))
        }
        .buttonStyle(MPressStyle())
        .disabled(!row.canOpen || opening)
        .accessibilityElement(children: .combine)
    }

    nonisolated static func symbol(for target: ProviderTarget) -> String {
        switch target.knownKind {
        case .mac: "desktopcomputer"
        case .iosVM: "iphone"
        case nil: "questionmark.square.dashed"
        }
    }

    /// 名字下面那一行：分组与说明，都没有就不画。
    nonisolated static func caption(_ target: ProviderTarget) -> String? {
        let parts = [target.group, target.detail].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 状态行。能打开但只能观看时，「只能观看」已经由旁边的标记说了，这一行只写可用。
    static func statusLine(_ row: ProviderDirectory.Row) -> String {
        row.canOpen && !row.target.canControl ? ProviderCopy.availability(.ready) : row.status
    }
}

/// 分组里账户出了问题的那一条，和卡片同底色。
private struct ProviderNoticeCard: View {
    var title: String
    var detail: String? = nil
    var chevron = false

    var body: some View {
        HStack(spacing: 10) {
            MIcon(name: "warn", size: 15, color: M.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(M.sans(13.5, weight: .medium))
                    .foregroundStyle(M.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(M.sans(12))
                        .foregroundStyle(M.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            if chevron { MIcon(name: "chev", size: 14, color: M.text4, weight: .semibold) }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(M.card)
        .clipShape(RoundedRectangle(cornerRadius: MRadius.card))
        .accessibilityElement(children: .combine)
    }
}

#Preview("卡片") {
    let target = ProviderTarget(id: "t1", kind: "ios-vm", name: "iPhone 17", group: "Lab", detail: "iOS 27",
                                privilege: "view", features: ["screen"], availability: .ready)
    let account = ProviderAccount(id: UUID(), baseURL: "https://example.com", name: "Lab", deviceID: "preview",
                                  tokenID: "preview", addedAt: .now)
    return ProviderTargetCard(row: ProviderDirectory.Row(account: account, entry: .init(target: target),
                                                         status: "只能观看", canOpen: true)) {}
        .padding()
        .background(M.canvas)
}
