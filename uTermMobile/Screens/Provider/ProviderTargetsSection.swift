import SwiftUI

/// 主机页「我的 Mac」下面：每个添加过的 Provider 一组，列出它给的目标。能打开的点了先过订阅门禁与本机验证，
/// 再全屏打开查看器（`MobileStore.openProviderViewer`）；打不开的（不可用、只是还没授权、需要更新的 uTerm）变灰、点了没反应。
struct ProviderTargetsSection: View {
    /// 可选：样式画廊、探针等直接渲染主机页的地方不注入它，那时整块不显示。
    @Environment(ProviderDirectory.self) private var injected: ProviderDirectory?
    @Environment(MobileStore.self) private var store: MobileStore?
    @Environment(\.scenePhase) private var scenePhase
    /// 正在验证 / 打开的那一行：系统验证框出来之前连点两下不会开两个查看器。
    @State private var opening: String?

    var body: some View {
        if let directory = injected, !directory.isEmpty {
            content(directory)
        }
    }

    private func content(_ directory: ProviderDirectory) -> some View {
        VStack(spacing: 0) {
            ForEach(directory.sections) { section in
                MInsetGroup(header: section.account.name, footer: footer(section, directory)) {
                    if section.rows.isEmpty {
                        ProviderRow(symbol: "rectangle.dashed", title: emptyTitle(section), dimmed: true, last: true)
                    } else {
                        ForEach(section.rows) { row in
                            targetRow(row, directory: directory, last: row.id == section.rows.last?.id)
                        }
                    }
                }
            }
        }
        .task {
            _ = ProviderNetworkPath.shared
            await directory.refresh()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await directory.refresh() }
        }
    }

    private func emptyTitle(_ section: ProviderDirectory.Section) -> String {
        section.account.isAuthorized
            ? String(localized: "这个 Provider 没有给你任何目标")
            : String(localized: "需要重新授权")
    }

    private func footer(_ section: ProviderDirectory.Section, _ directory: ProviderDirectory) -> String? {
        if let problem = directory.problems[section.account.id] { return problem }
        if !section.account.isAuthorized {
            return String(localized: "这台设备在这个 Provider 上的授权已失效。到「设置 › 远程控制 › Provider」里重新授权。")
        }
        if section.unreachable {
            return String(localized: "现在连不上这个 Provider，列出的是上次取到的目标。")
        }
        return nil
    }

    private func targetRow(_ row: ProviderDirectory.Row, directory: ProviderDirectory, last: Bool) -> some View {
        Button {
            open(row, directory: directory)
        } label: {
            ProviderRow(symbol: Self.symbol(for: row.target), title: row.target.name, lines: [row.status],
                        dimmed: !row.canOpen, last: last) {
                if opening == row.id {
                    ProgressView()
                } else if row.canOpen {
                    MIcon(name: "chev", size: 14, color: M.text4, weight: .semibold)
                }
            }
        }
        .buttonStyle(MRowStyle())
        .disabled(!row.canOpen)
    }

    nonisolated static func symbol(for target: ProviderTarget) -> String {
        switch target.knownKind {
        case .mac: "desktopcomputer"
        case .iosVM: "iphone"
        case nil: "questionmark.square.dashed"
        }
    }

    private func open(_ row: ProviderDirectory.Row, directory: ProviderDirectory) {
        guard row.canOpen, opening == nil, let store else { return }
        store.openProviderViewer {
            // 订阅页买成功后会再跑一次：这时可能已经有一行在开了。
            guard opening == nil else { return nil }
            opening = row.id
            defer { opening = nil }
            guard await directory.confirmOpening(row.target) else { return nil }
            return directory.makeViewer(for: row, options: ProviderViewerOptions.current())
        }
    }
}
