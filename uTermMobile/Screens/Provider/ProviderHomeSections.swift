import SwiftUI

/// 首页上的 Provider：每个添加过的一组，组名是它自己的名字，它给的每个目标一张卡片（样式同主机卡片）。没添加过时什么都不出。
/// 点卡片打开第一个入口（`ProviderTarget.entryPoints`）：有画面用远程桌面的全屏页打开（`MobileStore.openProviderViewer`），
/// 没有画面开终端标签，再没有开文件标签（`MobileStore.openProviderEntry`）。终端、文件在卡片尾部各有一个图标按钮，
/// 长按列出全部入口。都先过订阅门禁与本机验证。打不开的（不可用、账户还没授权、需要更新的 uTerm）变灰、点了没反应。
/// 添加、移除在管理页（`ProviderSettingsScreen`），由首页弹出。
///
/// 目录只在这里读，首页的 `body` 不跟着目录刷新重算。
struct ProviderHomeSections: View {
    let filter: HomeFilter
    /// 打开管理页（账户要重新授权时）。
    let onManage: () -> Void

    /// 可选：样式画廊、探针等直接挂外壳的地方不注入它，那时整块不出现。
    @Environment(ProviderDirectory.self) private var injected: ProviderDirectory?
    @Environment(MobileStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    /// 正在验证 / 打开的那一张：系统验证框出来之前连点两下不会开两个全屏页。
    @State private var opening: String?

    var body: some View {
        if let injected {
            // 藏着时（筛到别的设备）也挂着：目录照常按时刷新，侧栏、筛选条上的台数是新的。
            VStack(spacing: 0) {
                if filter.showsProviders, !injected.isEmpty { sections(injected) }
            }
            .task(id: injected.isEmpty) {
                guard !injected.isEmpty else { return }
                _ = ProviderNetworkPath.shared
                await injected.refresh()
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active, !injected.isEmpty else { return }
                Task { await injected.refresh() }
            }
        }
    }

    // MARK: - 分组

    private func sections(_ directory: ProviderDirectory) -> some View {
        // Provider 只有几个、目标几十个，不用懒加载（为什么见 `MCardList.lazy`）。
        MCardList(alignment: .leading, lazy: false) {
            ForEach(directory.sections.filter { filter.showsProvider($0.id) }) { section in
                MSectionLabel(section.account.name)
                notice(section, directory: directory)
                if section.rows.isEmpty {
                    if section.account.isAuthorized {
                        Text("这个 Provider 没有可用的目标")
                            .font(M.sans(13)).foregroundStyle(M.text4)
                            .frame(maxWidth: .infinity).padding(.vertical, 16)
                    }
                } else {
                    MCardGrid(minColumnWidth: HomeScreen.minColumnWidth, lazy: false, joinsSingleColumn: true) {
                        ForEach(section.rows) { row in
                            ProviderTargetCard(row: row, opening: opening == row.id, last: row.id == section.rows.last?.id) { entry in
                                open(row, entry, directory: directory)
                            }
                            .mContextMenu(preview: RoundedRectangle(cornerRadius: MRadius.card)) {
                                ForEach(row.target.entryPoints, id: \.self) { entry in
                                    Button { open(row, entry, directory: directory) } label: {
                                        Label(entry.actionTitle, systemImage: entry.systemImage)
                                    }
                                    .disabled(!row.offers(entry))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// 这一组的账户出了问题时，组名下面一条：要重新授权（点了去管理页）、取目录报的错、连不上。
    @ViewBuilder private func notice(_ section: ProviderDirectory.Section, directory: ProviderDirectory) -> some View {
        let problem = directory.problems[section.account.id]
        if !section.account.isAuthorized {
            Button(action: onManage) {
                ProviderNoticeCard(title: String(localized: "需要重新授权"), detail: problem, chevron: true)
            }
            .buttonStyle(MPressStyle())
        } else if let problem {
            ProviderNoticeCard(title: problem)
        } else if section.unreachable {
            ProviderNoticeCard(title: String(localized: "无法连接这个 Provider，以下为上次获取的目标。"))
        }
    }

    /// `entry` 为 nil 是点了卡片：开第一个入口。
    private func open(_ row: ProviderDirectory.Row, _ entry: ProviderEntryPoint? = nil, directory: ProviderDirectory) {
        guard let entry = entry ?? row.primaryEntry, row.offers(entry), opening == nil else { return }
        guard entry == .screen else {
            store.openProviderEntry {
                guard opening == nil else { return nil }
                opening = row.id
                defer { opening = nil }
                guard await directory.confirmOpening(row.target, for: entry) else { return nil }
                return MProviderEntryRequest(hostID: row.hostID, name: row.target.name, entry: entry,
                                             readOnly: row.target.isReadOnly)
            }
            return
        }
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

/// 一个目标的卡片（同主机卡片 `HostCard` 的版式）：种类图标、名字、分组与说明，尾部是终端、文件的图标按钮（有才放）。
struct ProviderTargetCard: View {
    let row: ProviderDirectory.Row
    var opening = false
    /// 连成一整块列表时是不是最后一行（`mDeviceChrome`）。
    var last = true
    /// nil = 点了卡片本身（开第一个入口）。
    var onOpen: (ProviderEntryPoint?) -> Void

    @Environment(\.mAccent) private var accent
    @Environment(\.mCardGridColumns) private var gridColumns
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let dimmed = !row.canOpen
        let tint = dimmed ? M.text3 : accent
        let large = dynamicTypeSize.isAccessibilitySize
        let caption = row.cardCaption
        let quick = opening ? [] : row.quickEntries
        Button { onOpen(nil) } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: Self.symbol(for: row.target))
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(tint)
                        .frame(width: 38, height: 38)
                        .background(tint.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: MRadius.md))
                        .overlay(alignment: .bottomTrailing) {
                            // 可不可用：图标右下角的角标，外面一圈卡面色和图标的底分开。
                            MDot(color: row.canOpen ? M.success : M.text4, size: 10)
                                .padding(2)
                                .background(M.card, in: Circle())
                                .offset(x: 4, y: 4)
                        }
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
                    } else if !quick.isEmpty {
                        // 尾部按钮浮在上面（按钮不套在按钮里），这里给它们留出位置。
                        Color.clear.frame(width: CGFloat(quick.count) * M.minTarget - 6, height: 1)
                    } else if row.canOpen {
                        MIcon(name: "chev", size: 14, color: M.text4, weight: .semibold)
                    }
                }
            }
            .mDeviceChrome(last: last)
        }
        .buttonStyle(MPressStyle())
        .disabled(!row.canOpen || opening)
        .accessibilityElement(children: .combine)
        // 角标是给眼睛看的：读屏靠这一句知道可不可用。
        .accessibilityValue(Text(row.status))
        .overlay(alignment: .trailing) {
            HStack(spacing: 0) {
                ForEach(quick, id: \.self) { entry in
                    Button { onOpen(entry) } label: {
                        Image(systemName: entry.systemImage)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(M.text3)
                            .frame(width: M.minTarget, height: M.minTarget)
                            .contentShape(Rectangle())
                            .contentShape(.hoverEffect, Circle())
                    }
                    .buttonStyle(MPressStyle())
                    .accessibilityLabel(Text(entry.actionTitle))
                }
            }
            .padding(.trailing, 8)
        }
    }

    nonisolated static func symbol(for target: ProviderTarget) -> String {
        switch target.knownKind {
        case .mac: "desktopcomputer"
        case .host: "server.rack"
        case .iosVM: "iphone"
        case nil: "questionmark.square.dashed"
        }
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
                                                         status: "只能观看", canOpen: true)) { _ in }
        .padding()
        .background(M.canvas)
}
