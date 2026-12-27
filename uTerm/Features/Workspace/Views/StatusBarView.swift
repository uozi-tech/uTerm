import AppKit
import SwiftUI
import UDesignKit
import UPaneGroups

/// 底部状态栏，直接画在窗口画布上，不铺底色、不画线，26 高。
/// 左：连接状态点 · 平台 · 地址 · 传输；右：在线时长 · 负载与 CPU（可点）· 内存（可点）· 磁盘 · 时间。
/// 取不到遥测时右边写标签页、窗格的个数。
final class StatusBarView: SettingsSectionView {
    private let workspace: WorkspaceModel
    private let profiles: ModelQuery<ServerProfile>

    init(workspace: WorkspaceModel, profiles: ModelQuery<ServerProfile>) {
        self.workspace = workspace
        self.profiles = profiles
        super.init()
        let dot = UDStatusDotView(color: .clear, diameter: 6)
        dot.setAccessibilityElement(true)
        dot.setAccessibilityRole(.image)
        let platform = Metric("shippingbox", NSColor(UD.mPlatform)), endpoint = Metric("server.rack", NSColor(UD.mEndpoint)), uptime = Metric("clock", NSColor(UD.mUptime)),
            load = Metric("waveform.path.ecg", NSColor(UD.mLoad)), cpu = Metric("cpu", NSColor(UD.mCPU)), memory = Metric("memorychip", NSColor(UD.mMem)),
            disk = Metric("internaldrive", NSColor(UD.mDisk)), time = Metric("calendar", NSColor(UD.mEndpoint))
        let counts = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
        // 窗口窄时先截地址。
        endpoint.yields()
        let telemetry = workspace.telemetryModel
        let cpuButton = Self.chart(UDDialogStack.row([load, cpu], spacing: 8), help: String(localized: "查看 CPU 与负载历史")) {
            let t = telemetry.display
            return HistoryPanel(title: String(localized: "CPU 与负载"), color: NSColor(UD.mCPU), summary: { Self.cpuLoadSummary(load: t.load, cpuPercent: t.cpuPercent ?? 0, cores: t.cores) }, history: { telemetry.cpuHistory })
        }
        let memoryButton = Self.chart(memory, help: String(localized: "查看内存占用历史")) {
            HistoryPanel(title: String(localized: "内存占用"), color: NSColor(UD.mMem), summary: { Self.memoryText(telemetry.display) ?? "" }, history: { telemetry.memHistory })
        }
        fill(with: UDDialogStack.row([dot, platform, endpoint, TransfersDock(model: workspace.fileBrowserModel), Self.syncChip(workspace.externalOpen, in: self), UDDialogStack.spacer(),
                                      uptime, cpuButton, memoryButton, disk, time, counts], spacing: 10), insets: NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10))
        _ = pinned(height: 26)

        observe { [weak self] in
            guard let self else { return }
            // 活动组的前台标签；Code 标签页取右边正显示的那个终端（看着记录时没有点）。
            let status = workspace.focusedTerminalSession().map { ConnectionStatusDisplay(state: $0.connectionState) }
            dot.isHidden = status == nil
            if let status {
                dot.color = NSColor(status.tint.color)
                dot.toolTip = status.label
                dot.setAccessibilityLabel(status.label)
            }
            endpoint.text = self.endpoint
        }
        observe {
            let t = telemetry.display, isLive = t.reachable
            platform.text = t.platform
            uptime.text = isLive ? t.uptime : nil
            load.text = isLive ? t.load : nil
            cpu.text = isLive ? t.cpuPercent.map(Self.percent) : nil
            cpuButton.isHidden = load.isHidden && cpu.isHidden
            cpuButton.isEnabled = !cpu.isHidden
            cpuButton.setAccessibilityLabel(Self.cpuLoadSummary(load: t.load, cpuPercent: t.cpuPercent ?? 0, cores: t.cores))
            memory.text = isLive ? Self.memoryText(t) : nil
            memoryButton.isHidden = memory.isHidden
            memoryButton.setAccessibilityLabel(String(localized: "内存 \(Self.memoryText(t) ?? "")"))
            disk.text = isLive ? t.diskUsedText.map { text in t.diskPercent.map { "\(text) · \(Self.percent($0))" } ?? text } : nil
            time.text = isLive ? t.timestamp : nil
            // 没连上、没有遥测。
            counts.isHidden = isLive || workspace.terminalTabs.isEmpty
            counts.text = String(localized: "\(workspace.terminalTabs.tabs.count) 个标签页 · \(workspace.terminalTabs.paneCount) 个窗格")
        }
    }

    private var endpoint: String? {
        guard let pane = workspace.terminalTabs.activePane?.payload else { return nil }
        return profiles.items.first { $0.id == pane.serverProfileID }?.displayEndpoint
    }

    static func cpuLoadSummary(load: String?, cpuPercent: Double, cores: Int?) -> String {
        var parts: [String] = []
        if let load { parts.append(String(localized: "负载 \(load)", comment: "状态栏：主机平均负载")) }
        if let cores { parts.append(String(localized: "\(cores) 核", comment: "状态栏：CPU 核数")) }
        parts.append("CPU \(percent(cpuPercent))")
        return parts.joined(separator: " · ")
    }

    /// 遥测百分比是 0…100，`UFormat.percent` 吃 0…1。
    static func percent(_ value: Double) -> String { UFormat.percent(value / 100) }

    private static func memoryText(_ t: TelemetryModel.Display) -> String? {
        guard let text = t.memUsedText, let percent = t.memPercent else { return nil }
        return "\(text) · \(Self.percent(percent))"
    }

    /// 「打开」出去、保存后自动回传的文件，有才显示。
    private static func syncChip(_ coordinator: ExternalOpenCoordinator, in page: SettingsSectionView) -> NSView {
        let slot = SlotView()
        page.observe(distinct: { coordinator.sessions.isEmpty }, apply: { slot.show($0 ? nil : ExternalSyncChipView(coordinator: coordinator)) })
        return slot
    }

    /// 点了弹最近两分钟的曲线。
    private static func chart(_ content: NSView, help: String, panel make: @escaping () -> NSView) -> HoverRow {
        let button = HoverRow("")
        button.radius = 5
        button.toolTip = help
        button.fill(with: UDDialogStack.row([content]), insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
        button.setContentHuggingPriority(.required, for: .horizontal)
        let panel = UDDropdownPanel(width: 304, alignment: .trailing) { _ in make() }
        button.onPress = { [weak button] in button.map(panel.toggle(from:)) }
        return button.pinned(height: 20) as! HoverRow
    }

    /// 图标加数字，语义色。没有值时不占位。
    private final class Metric: NSStackView {
        private let label: UDLabel

        init(_ symbol: String, _ color: NSColor) {
            label = UDLabel(style: .metric, color: color, lines: 1, truncation: .byTruncatingMiddle)
            super.init(frame: .zero)
            spacing = 3
            for view in [UDSymbolView(symbol, size: 11, color: color), label] as [NSView] { addArrangedSubview(view) }
            setHuggingPriority(.required, for: .horizontal)
            isHidden = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func yields() { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }

        var text: String? {
            get { isHidden ? nil : label.text }
            set {
                if isHidden != (newValue == nil) { isHidden = newValue == nil }
                if let newValue, label.text != newValue { label.text = newValue }
            }
        }
    }

    private final class HistoryPanel: SettingsSectionView {
        init(title: String, color: NSColor, summary: @escaping () -> String, history: @escaping () -> [Double]) {
            super.init()
            let value = UDLabel(style: .metric, color: color, lines: 1), chart = SparklineView(color: color), grid = Grid()
            let waiting = UDLabel(String(localized: "采集中…"), style: .label, color: UDNSColor.text3, lines: 1)
            grid.fill(with: chart)
            grid.fill(with: CenteredView(waiting))
            func end(_ text: String) -> NSView { UDLabel(text, style: .label, color: UDNSColor.text3, lines: 1) }
            fill(with: UDDialogStack.group([
                UDDialogStack.row([UDLabel(title, style: UDTextStyle(size: 12, line: 17, weight: .medium), lines: 1), UDDialogStack.spacer(), value], spacing: 8), grid.pinned(height: 80),
                UDDialogStack.row([end(String(localized: "2 分钟前")), UDDialogStack.spacer(), end(String(localized: "现在"))]),
            ], spacing: 8), insets: NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12))
            observe {
                let samples = history()
                value.text = summary()
                chart.samples = samples.map { $0 / 100 }
                waiting.isHidden = samples.count >= 2
            }
        }

        /// 25 / 50 / 75 三条线。
        private final class Grid: NSView {
            override func draw(_ dirtyRect: NSRect) {
                UDNSColor.border.setFill()
                for fraction in [0.25, 0.5, 0.75] { NSRect(x: 0, y: (bounds.height * fraction).rounded(), width: bounds.width, height: 1).fill() }
            }
        }
    }
}
