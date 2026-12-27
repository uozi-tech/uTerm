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
        // 标题栏、侧栏、竖线是一整块，页面摆在它让出来的地方：分成几块各自嵌一次，打开窗口要多花几毫秒。
        AppKitHost {
            SettingsFrame(selection: Preference(SettingsTabSelection.key, default: SettingsSection.general.rawValue, store: store))
        }
        .overlay {
            // 裁剪：任何页面再溢出也只裁右边，不会盖住侧栏。
            Self.page(for: Self.section(stored: selectedTab))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()
                .padding(EdgeInsets(top: WindowTitleBarView.height, leading: SettingsFrame.sidebarWidth + 1, bottom: 0, trailing: 0))
        }
        .windowPageFrame(minWidth: 880, minHeight: 600)
    }
}

/// 设置窗口除页面以外的部分：标题栏、侧栏、竖线、窗口底色。位置都是定的，直接摆，不用约束。
private final class SettingsFrame: NSView {
    static let sidebarWidth: CGFloat = 200
    private let background = FillView(UDNSColor.bg), line = FillView(UDNSColor.border)
    private let titleBar: WindowTitleBarView
    private let sidebar: SettingsSidebar

    init(selection: Preference<String>) {
        let title = String(localized: "设置", comment: "设置窗口的标题")
        titleBar = WindowTitleBarView(title: title)
        sidebar = SettingsSidebar(selection: selection)
        super.init(frame: .zero)
        for view in [background, titleBar, sidebar, line] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            view.frame = NSRect(x: 0, y: 0, width: 880, height: WindowTitleBarView.height)
            addSubview(view)
        }
        addSubview(WorkspaceWindowChrome.ChromeView(serverName: title))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        guard !bounds.isEmpty else { return }
        let top = WindowTitleBarView.height, height = bounds.height - top, width = Self.sidebarWidth
        let isRightToLeft = userInterfaceLayoutDirection == .rightToLeft
        background.frame = bounds
        titleBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: top)
        sidebar.frame = NSRect(x: isRightToLeft ? bounds.width - width : 0, y: top, width: width, height: height)
        line.frame = NSRect(x: isRightToLeft ? bounds.width - width - 1 : width, y: top, width: 1, height: height)
    }
}

/// 设置窗口标识。改用普通 `Window`（而非 macOS `Settings`/Preferences 场景）打开，
/// 原因：Preferences 场景不可靠地忽略 `.windowStyle(.hiddenTitleBar)`，始终画系统标题栏，
/// 自绘 chrome（`WindowTitleBar` + `WorkspaceWindowChrome`）盖不住。改普通 Window 后
/// 与 Welcome / Keys / Groups 同构，chrome 才能真正接管。⌘, 由 `.appSettings` 命令组重绑。
nonisolated enum SettingsWindow {
    static let id = "settings"
}

/// 设置侧栏：宽 200；行 = 图标 + 13pt 文字，行高 32、圆角 7；选中 = accent 淡底 + accentInk，hover = UD.rowHover。
/// 组间 12pt 留白，不显示分组标题。窗口最矮时也摆得下全部的行，不用滚。
private final class SettingsSidebar: NSView {
    private var groups: [[SettingsSidebarRow]] = []
    private var observation: UDObservation?

    init(selection: Preference<String>) {
        super.init(frame: .zero)
        groups = SettingsView.sidebarGroups.map { $0.map { section in SettingsSidebarRow(section) { selection.value = section.rawValue } } }
        let rows = groups.flatMap { $0 }
        rows.forEach(addSubview)
        observation = UDObservation {
            let current = SettingsView.section(stored: selection.value)
            _ = UD.accentInk   // 换强调色时重画
            for row in rows {
                row.isSelected = row.section == current
                row.stateChanged()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        var y: CGFloat = 12
        for group in groups {
            for row in group {
                row.frame = NSRect(x: 10, y: y, width: max(0, bounds.width - 20), height: 32)
                y += 34
            }
            y += 10
        }
    }
}

/// 图标：单色 SF Symbol，选中随文字走 accentInk，未选中 `UD.text2`；不用彩色方块（user 定）。文字自己画。
private final class SettingsSidebarRow: HoverRow {
    let section: SettingsSection
    private let icon: UDSymbolView

    init(_ section: SettingsSection, onPress: @escaping () -> Void) {
        self.section = section
        icon = UDSymbolView(section.symbol, size: 14, color: UDNSColor.text2)
        super.init(section.sidebarTitle, onPress: onPress)
        translatesAutoresizingMaskIntoConstraints = true
        icon.translatesAutoresizingMaskIntoConstraints = true
        addSubview(icon)
    }

    override func stateChanged() {
        super.stateChanged()
        icon.color = isSelected ? UDNSColor.accentInk : UDNSColor.text2
    }

    override func layout() {
        super.layout()
        let size = icon.intrinsicContentSize, center = userInterfaceLayoutDirection == .rightToLeft ? bounds.width - 17 : 17
        icon.frame = backingAlignedRect(NSRect(x: center - size.width / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height), options: .alignAllEdgesNearest)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let style: UDTextStyle = isSelected ? .emphasis : .body, isRightToLeft = userInterfaceLayoutDirection == .rightToLeft
        var attributes = style.attributes(color: isSelected ? UDNSColor.accentInk : UDNSColor.text)
        if let paragraph = (attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
            paragraph.lineBreakMode = .byTruncatingTail
            paragraph.alignment = isRightToLeft ? .right : .left
            attributes[.paragraphStyle] = paragraph
        }
        let height = style.line, rect = NSRect(x: isRightToLeft ? 8 : 39, y: (bounds.height - height) / 2, width: bounds.width - 47, height: height)
        NSAttributedString(string: section.sidebarTitle, attributes: attributes).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}
