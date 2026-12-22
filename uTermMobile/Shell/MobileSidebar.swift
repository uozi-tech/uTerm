import SwiftData
import SwiftUI

extension EnvironmentValues {
    /// 左边有自绘的侧栏（iPad 横屏）：首页不再放筛选条，由侧栏选看哪一部分设备。
    @Entry var mHasSidebar: Bool = false
}

/// iPad 宽窗口的侧栏：贴边、上下到底、直角，和内容之间只有一条竖线；结构同 Mac 的欢迎页（页面在上，设备与主机分组在下）。
///
/// 自己画而不用系统的 `.sidebarAdaptable`：系统的侧栏是悬浮的圆角玻璃板，改不成贴边（2026-12-22 用户定）。
/// 它摆在同一棵 `TabView` 的左边、系统标签栏藏起来（见 `MobileTabShell`），窗口变窄收起它时各标签的内容不重建。
struct MobileSidebar: View {
    static let width: CGFloat = 260
    /// 窗口至少这么宽才摆侧栏：右边还放得下两列卡片，Code 的列表与对话也还能并排。iPad 横屏都够，竖屏多半不够。
    static let minWindowWidth: CGFloat = 1000

    /// 这个窗口要不要侧栏。iPhone（含展开的 Duo）都不要。
    static func fits(windowWidth: CGFloat, idiom: UIUserInterfaceIdiom) -> Bool {
        idiom == .pad && windowWidth >= minWindowWidth
    }

    @Environment(MobileStore.self) private var store
    @Query(sort: [SortDescriptor(\ServerProfile.sortOrder)]) private var hosts: [ServerProfile]
    @Query(sort: [SortDescriptor(\ServerGroup.sortOrder)]) private var groups: [ServerGroup]

    var body: some View {
        let colors = ServerGroupTint.colors(for: groups)
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                brand
                HomeFilterReader(hosts: hosts.uniquedByID()) { options in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(MTab.allCases) { page($0) }
                            let devices = options.filter { $0.filter != .all && !$0.isGroup }
                            if !devices.isEmpty {
                                caption(String(localized: "home.devices", defaultValue: "设备", comment: "iPad 侧栏分组：按种类看能连的设备"))
                                ForEach(devices) { device($0, colors: colors) }
                            }
                            let hostGroups = options.filter(\.isGroup)
                            if !hostGroups.isEmpty {
                                caption(String(localized: "分组"))
                                ForEach(hostGroups) { device($0, colors: colors) }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 14)
                    }
                    .scrollIndicators(.hidden)
                }
                // 后台运行中的并行执行：别的形态挂在标签栏上方，这里标签栏藏着，放在侧栏底部。
                if !store.parallelSessions.isEmpty {
                    ParallelRunAccessory()
                        .frame(height: 52)
                        .background(M.card, in: RoundedRectangle(cornerRadius: MRadius.card))
                        .padding(.horizontal, 10).padding(.vertical, 8)
                }
            }
            .frame(maxWidth: .infinity)
            Rectangle().fill(M.border).frame(width: 1).ignoresSafeArea()
        }
        .frame(width: Self.width)
        .background { M.surface.ignoresSafeArea() }
        // 键盘出来时侧栏不动。
        .ignoresSafeArea(.keyboard)
        // 行高固定的导航：字到辅助功能档不再变大（同系统标签栏）。
        .dynamicTypeSize(...M.barTextLimit)
    }

    private var brand: some View {
        HStack(spacing: 8) {
            Text(verbatim: "uTerm").font(M.sans(22, weight: .bold)).foregroundStyle(M.text)
            Spacer(minLength: 0)
            Button { store.showPalette = true } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(M.text2)
                    .frame(width: M.minTarget, height: M.minTarget)
                    .contentShape(Rectangle())
                    .contentShape(.hoverEffect, Circle())
            }
            .buttonStyle(MPressStyle())
            .accessibilityLabel(Text("命令面板"))
        }
        .padding(.leading, 20).padding(.trailing, 8)
        .padding(.top, 8).padding(.bottom, 6)
    }

    private func caption(_ title: String) -> some View {
        Text(verbatim: title)
            .font(M.sans(12, weight: .semibold)).foregroundStyle(M.text3)
            .padding(.leading, 10).padding(.top, 18).padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private func page(_ tab: MTab) -> some View {
        MobileSidebarRow(title: tab.label, count: nil,
                         selected: store.tab == tab && (tab != .home || store.homeFilter == .all)) {
            Image(uiImage: MTabGlyph.image(for: tab))
        } action: {
            if tab == .home { store.homeFilter = .all }
            store.tab = tab
        }
    }

    private func device(_ option: HomeFilterOption, colors: [String: Color]) -> some View {
        MobileSidebarRow(title: option.title, count: option.count,
                         selected: store.tab == .home && store.homeFilter == option.filter) {
            if case .group(let name) = option.filter {
                Circle().fill(ServerGroupTint.color(for: name, colors: colors) ?? M.text4).frame(width: 8, height: 8)
            } else {
                Image(systemName: option.symbol).font(.system(size: 15, weight: .medium))
            }
        } action: {
            store.homeFilter = option.filter
            store.tab = .home
        }
    }
}

extension HomeFilterOption {
    var isGroup: Bool {
        if case .group = filter { true } else { false }
    }

    /// 侧栏里的图标（分组是一个色点，不用它）。
    var symbol: String {
        switch filter {
        case .all, .group: "square.grid.2x2"
        case .pinned: "star"
        case .recent: "clock"
        case .macs: "laptopcomputer"
        case .hosts: "server.rack"
        case .provider: "display"
        }
    }
}

private struct MobileSidebarRow<Icon: View>: View {
    let title: String
    let count: Int?
    let selected: Bool
    @ViewBuilder let icon: Icon
    let action: () -> Void

    @Environment(\.mAccent) private var accent

    init(title: String, count: Int?, selected: Bool, @ViewBuilder icon: () -> Icon, action: @escaping () -> Void) {
        self.title = title
        self.count = count
        self.selected = selected
        self.icon = icon()
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                icon.frame(width: 26)
                Text(verbatim: title)
                    .font(M.sans(15, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let count {
                    Text(verbatim: "\(count)").font(M.sans(12.5)).foregroundStyle(M.text3).monospacedDigit()
                }
            }
            .foregroundStyle(selected ? accent : M.text)
            .padding(.horizontal, 10)
            .frame(minHeight: M.minTarget)
            .background(selected ? M.rowSelected : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(MRowStyle())
        .clipShape(RoundedRectangle(cornerRadius: MRadius.md))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: MRadius.md))
        .hoverEffect(.highlight)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
