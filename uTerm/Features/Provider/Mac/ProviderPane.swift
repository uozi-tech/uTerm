import AppKit
import SwiftUI
import UDesignKit

/// 欢迎窗口里的「Provider」：各个 Provider 给这台设备列出的目标，一个 Provider 一段，一个目标一张卡片，
/// 点卡片打开它的屏幕窗口。添加、重新授权、移除 Provider 在齿轮后面的管理面板里（`ProviderSettingsGroup`）。
struct ProviderPane: View {
    @Environment(ProviderDirectory.self) private var directory
    @Environment(ProviderEnrollment.self) private var enrollment: ProviderEnrollment?
    @Environment(\.openWindow) private var openWindow
    @State private var refreshing = false
    /// 账户管理面板（添加、重新授权、移除）开着。
    @State private var managing = false
    /// 这一次是从「添加 Provider」打开的：地址框直接拿到焦点。
    @State private var adding = false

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
            Text("Provider", comment: "设置分组：提供远程目标的服务")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(UD.text4)
                .tracking(0.3)
                .accessibilityAddTraits(.isHeader)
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

    private func sectionView(_ section: ProviderDirectory.Section) -> some View {
        VStack(alignment: .leading, spacing: 10) {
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
                Spacer(minLength: 0)
            }
            if section.rows.isEmpty {
                Text("此 Provider 未向这台设备提供目标。")
                    .font(.system(size: 12))
                    .foregroundStyle(UD.text3)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210, maximum: 320), spacing: 12, alignment: .top)],
                          alignment: .leading, spacing: 12) {
                    ForEach(section.rows) { row in
                        ProviderTargetCard(row: row) { open(row) }
                            .contextMenu {
                                Button("打开") { open(row) }.disabled(!row.canOpen)
                                Divider()
                                Button("刷新列表") { refresh() }
                            }
                    }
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

    private func open(_ row: ProviderDirectory.Row) {
        guard row.canOpen else { return }
        openWindow(value: ProviderViewerWindowID(rowID: row.id))
    }

    private func openSettings(adding: Bool = false) {
        self.adding = adding
        managing = true
    }
}

/// 一个目标的卡片：种类图标（右下角的角标是可不可用）、名字、分组与说明。打不开的灰掉，点了没反应。
private struct ProviderTargetCard: View {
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

    /// 名字下面那一行。没有内容时这一行也留着：同一排的卡片要一样高。
    private var subtitle: String { row.cardCaption ?? "" }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: UD.Layout.cardRadius, style: .continuous)
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 0) {
                SettingsListIcon.symbol(symbol, row.canOpen ? UD.accent : UD.text4)
                    .overlay(alignment: .bottomTrailing) {
                        // 角标外面一圈卡面色，和图标的底分开。
                        Circle()
                            .fill(row.canOpen ? UD.success : UD.text4)
                            .frame(width: 9, height: 9)
                            .overlay { Circle().strokeBorder(UD.panel, lineWidth: 2).padding(-2) }
                            .offset(x: 3, y: 3)
                    }
                Text(row.target.name)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(UD.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.top, 12)
                Text(verbatim: subtitle.isEmpty ? " " : subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(UD.text3)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.top, 2)
                    .accessibilityHidden(subtitle.isEmpty)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background { shape.fill(hover && row.canOpen ? UD.panelHover : UD.fillFaint) }
            .overlay { shape.strokeBorder(UD.border, lineWidth: 1) }
            .contentShape(shape)
        }
        .buttonStyle(.udPlain)
        .disabled(!row.canOpen)
        .opacity(row.canOpen ? 1 : 0.55)
        .onHover { hover = $0 }
        // 打不开的原因一行放不下时：悬停看全文。
        .help(row.canOpen ? row.target.detail ?? "" : row.status)
        .accessibilityElement(children: .combine)
        // 角标是给眼睛看的：读屏靠这一句知道可不可用。
        .accessibilityValue(Text(row.status))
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
            Text("添加 Provider 后，可远程查看和控制它提供的 Mac 与 iOS 虚拟机。")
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
