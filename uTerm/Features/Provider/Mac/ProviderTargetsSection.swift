import AppKit
import SwiftUI
import UDesignKit

/// 「我的 Mac」列表里 Provider 给的目标：每个 Provider 一段，双击打开查看器窗口。
/// Provider 的目标没有详情栏，也不进列表的选中状态。什么时候取目录由所在的「我的 Mac」栏决定。
struct ProviderTargetsSection: View {
    let directory: ProviderDirectory

    @Environment(\.openWindow) private var openWindow
    @State private var refreshing = false

    var body: some View {
        ForEach(directory.sections) { section in
            header(section)
                .padding(.top, 10)
            if section.rows.isEmpty {
                Text("这个 Provider 没有给这台设备列出任何目标。")
                    .font(.system(size: 12))
                    .foregroundStyle(UD.text3)
                    .padding(.horizontal, ServerRowLayout.contentPadding)
                    .padding(.vertical, 6)
            }
            ForEach(section.rows) { row in
                ProviderTargetRow(row: row, onOpen: { open(row) })
                    .contextMenu {
                        Button("打开") { open(row) }.disabled(!row.canOpen)
                        Divider()
                        Button("刷新列表") { refresh() }
                    }
            }
        }
    }

    private func header(_ section: ProviderDirectory.Section) -> some View {
        HStack(spacing: 6) {
            Text(section.account.name)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(UD.text4)
                .tracking(0.3)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            if section.unreachable || directory.problems[section.account.id] != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9.5))
                    .foregroundStyle(UD.caution)
                    .help(directory.problems[section.account.id] ?? String(localized: "连不上这个 Provider，列出的是上次取到的目标。"))
            }
            Spacer(minLength: 6)
            UDRefreshButton(isRefreshing: refreshing, size: 22, label: Text("刷新列表")) { refresh() }
                .help(Text("刷新列表"))
        }
        .padding(.leading, ServerRowLayout.contentPadding)
        .padding(.trailing, 12)
        .padding(.bottom, 2)
    }

    private func refresh() {
        guard !refreshing else { return }
        refreshing = true
        Task {
            await directory.refresh(force: true)
            refreshing = false
        }
    }

    private func open(_ row: ProviderDirectory.Row) {
        guard row.canOpen else { return }
        openWindow(value: ProviderViewerWindowID(rowID: row.id))
    }
}

/// 一个目标：图标 + 名字 + 状态。打不开的灰掉，点了没反应。
///
/// 双击打开：只挂一个单击手势，在里面读 `NSApp.currentEvent?.clickCount`（同「我的 Mac」的行），
/// 不用 `onTapGesture(count: 2)`——它会让单击也等满系统双击间隔。
private struct ProviderTargetRow: View {
    let row: ProviderDirectory.Row
    let onOpen: () -> Void

    @State private var hover = false

    private var symbol: String {
        switch row.target.knownKind {
        case .mac: return "desktopcomputer"
        case .iosVM: return "iphone"
        case nil: return "questionmark.square.dashed"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            SettingsListIcon.symbol(symbol, row.canOpen ? UD.accent : UD.text4)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.target.name)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(UD.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(row.status)
                    .font(.system(size: 12))
                    .foregroundStyle(UD.text3)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 6)
        }
        .padding(ServerRowLayout.contentPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hover && row.canOpen ? Color.primary.opacity(0.028) : .clear)
        .opacity(row.canOpen ? 1 : 0.55)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture {
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { onOpen() }
        }
        .help(row.target.detail ?? "")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text("打开")) { onOpen() }
    }
}
