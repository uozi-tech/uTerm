import AppKit
import SwiftUI
import UDesignKit

/// macOS Settings 窗口（⌘,）—— 左侧栏 + 右详情。
///
/// 分区（`SettingsSection`）与 iOS 设置根页同一份信息架构；侧栏按三组排：
/// 通用 / 外观 / 终端，模型服务 … 命令行与技能，诊断 / 关于。组间留白，不显示分组标题。
struct SettingsView: View {
    @AppStorage(SettingsTabSelection.key) private var selectedTab = SettingsSection.general.rawValue
    @Environment(\.preferencesStore) private var store

    /// 侧栏分组（自上而下）。每个 macOS 可用的分区恰好出现一次（`SettingsCatalogTests` 钉住）。
    static let sidebarGroups: [[SettingsSection]] = [
        [.general, .appearance, .terminal],
        [.providers, .connection, .security, .sync, .remote, .cli],
        [.diagnostics, .about],
    ]

    /// macOS 设置窗里有页面的分区，按侧栏顺序。
    static let sections: [SettingsSection] = sidebarGroups.flatMap { $0 }

    /// 记住的分区不在本窗（iOS 才有的分区）时回到「通用」。
    static func section(stored raw: String) -> SettingsSection {
        let stored = SettingsTabSelection.tab(from: raw)
        return sections.contains(stored) ? stored : .general
    }

    /// 分区 → 页面。
    @ViewBuilder
    static func page(for section: SettingsSection) -> some View {
        switch section {
        case .general:     GeneralSettingsView()
        case .appearance:  AppearanceSettingsView()
        case .terminal:    TerminalSettingsView()
        case .providers:   ProvidersSettingsView()
        case .connection:  ConnectionSettingsView()
        case .security:    SecuritySettingsView()
        case .sync:        SyncSettingsView()
        case .remote:      RemoteControlSettingsView()
        case .cli:         CLISettingsView()
        case .diagnostics: DiagnosticsSettingsView()
        case .about:       AboutSettingsView()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            WindowTitleBar(title: String(localized: "设置", comment: "设置窗口的标题"))
            HStack(spacing: 0) {
                AppKitHost {
                    SettingsSidebar(selection: Preference(SettingsTabSelection.key, default: SettingsSection.general.rawValue, store: store))
                }
                .frame(width: 200)
                // 与 ProvidersSettingsView / KeyManagerView 同：UD.border 实色竖线区隔，不用系统 Divider。
                Rectangle().fill(UD.border).frame(width: 1)
                // 内容区。左上对齐并裁剪：任何页面再溢出也只裁右边，侧栏永远不会被挤出窗口
                // （曾经「模型服务」的固定宽输入框在 780 宽时把整个 HStack 撑宽、居中，侧栏左侧被裁掉约 20pt）。
                Self.page(for: Self.section(stored: selectedTab))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(UD.bg)
                    .clipped()
            }
        }
        // 用 minHeight（而非固定 height）让内容**铺满整窗**——与 Welcome / Keys 一致。
        // 固定 height:480 + .ignoresSafeArea(.top) 会把内容上提、底部空出一条未覆盖区，
        // 露出窗口默认（浅色）底，短内容的「通用」tab 上显成「底部 footer」。铺满后
        // 该条由 UD.bg 覆盖消失。窗口初始尺寸由 Scene 的 .defaultSize 决定。
        .frame(minWidth: 880, minHeight: 600)
        // 设计稿 settings.jsx：整窗内容坐在 `U.bg` 上（深 #000000）。其余主窗
        // （工作区 / SFTP / 表单 / 密钥）皆已 .background(UD.bg)，设置窗补齐对齐。
        // 自绘扁平 chrome：透明系统标题栏 + full-size content，红绿灯让位由 WindowTitleBar
        // 预留。取代原「系统原生标题栏」——后者暗夜下是更浅的系统灰，与设计稿底色 UD.bg 不符。
        .ignoresSafeArea(.container, edges: .top)
        .background(UD.bg)
        .background { WorkspaceWindowChrome(serverName: String(localized: "设置", comment: "设置窗口的标题")) }
    }
}

/// 设置窗口标识。改用普通 `Window`（而非 macOS `Settings`/Preferences 场景）打开，
/// 原因：Preferences 场景不可靠地忽略 `.windowStyle(.hiddenTitleBar)`，始终画系统标题栏，
/// 自绘 chrome（`WindowTitleBar` + `WorkspaceWindowChrome`）盖不住。改普通 Window 后
/// 与 Welcome / Keys / Groups 同构，chrome 才能真正接管。⌘, 由 `.appSettings` 命令组重绑。
nonisolated enum SettingsWindow {
    static let id = "settings"
}

/// 设置侧栏：宽 200、坐在 UD.bg 上；行 = 图标 + 13pt 文字，行高 32、圆角 7；
/// 选中 = accent 淡底 + accentInk，hover = UD.rowHover。组间 12pt 留白，不显示分组标题。
private final class SettingsSidebar: NSView {
    private var observation: UDObservation?

    init(selection: Preference<String>) {
        super.init(frame: .zero)
        var rows: [SettingsSection: SettingsSidebarRow] = [:]
        let groups = SettingsView.sidebarGroups.map { group in
            UDDialogStack.group(group.map { section in
                let row = SettingsSidebarRow(section) { selection.value = section.rawValue }
                rows[section] = row
                return row
            }, spacing: 2)
        }
        fill(with: FillView(UDNSColor.bg))
        fill(with: ScrollColumn(UDDialogStack.group(groups, spacing: 12), insets: NSEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)))
        observation = UDObservation {
            let current = SettingsView.section(stored: selection.value)
            _ = UD.accentInk   // 换强调色时重画
            for (section, row) in rows {
                row.isSelected = section == current
                row.stateChanged()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// 图标：单色 SF Symbol，选中随文字走 accentInk，未选中 `UD.text2`；不用彩色方块（user 定）。
private final class SettingsSidebarRow: HoverRow {
    private let icon: UDSymbolView
    private let label: UDLabel

    init(_ section: SettingsSection, onPress: @escaping () -> Void) {
        icon = UDSymbolView(section.symbol, size: 14, color: UDNSColor.text2)
        label = UDLabel(section.sidebarTitle, lines: 1, yieldsWidth: true)
        super.init(section.sidebarTitle, onPress: onPress)
        label.setAccessibilityElement(false)
        for view in [icon, label] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),
            icon.centerXAnchor.constraint(equalTo: leadingAnchor, constant: 17),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 37),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
        ])
    }

    override func stateChanged() {
        super.stateChanged()
        icon.color = isSelected ? UDNSColor.accentInk : UDNSColor.text2
        label.color = isSelected ? UDNSColor.accentInk : UDNSColor.text
        label.style = isSelected ? .emphasis : .body
    }
}
