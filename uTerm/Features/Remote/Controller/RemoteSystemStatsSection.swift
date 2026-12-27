import AppKit
import UDesignKit

/// 看一台 Mac 的系统指标：没连着就连上（和窗口共用一条连接），断了接着重连，任务取消就放手。
@MainActor
@Observable
final class RemoteSystemMonitor {
    private(set) var feed: RemoteSystemStatsFeed?
    /// 没连上的原因，连上就清掉。
    private(set) var failure: String?
    /// 连上了，但那台 Mac 上的 uTerm 还不会报系统指标。
    private(set) var macNeedsUpdate = false

    /// 一直跑到任务取消。
    func run(_ mac: RemoteMacDirectory.Mac, directory: RemoteMacDirectory) async {
        let client = directory.acquireClient(for: mac)
        feed = client.systemStats
        client.watchSystemStats(true)
        defer {
            client.watchSystemStats(false)
            directory.releaseClient(macID: mac.id)
        }

        var failures = 0
        while !Task.isCancelled {
            if client.state != .connected, client.canAutoReconnect { await client.connect(quietly: true) }
            switch client.state {
            case .connected:
                failure = nil
                failures = 0
                macNeedsUpdate = !client.supportsSystemStats
            case .failed(let message):
                failure = message
                failures += 1
            case .idle, .connecting, .awaitingApproval:
                break
            }
            _ = await client.retryGate.wait(failures == 0 ? .seconds(1)
                : RemoteReconnectPolicy.delay(failures: failures, outage: .zero, watched: true))
        }
    }
}

/// 「我的 Mac」详情里的系统监控。窗口看得见才连着收；最小化、被完全盖住、锁屏时放手。
final class RemoteSystemStatsSection: SettingsSectionView {
    private let mac: RemoteMacDirectory.Mac
    private let directory: RemoteMacDirectory
    private let monitor = RemoteSystemMonitor()
    private var running: Task<Void, Never>?

    init(mac: RemoteMacDirectory.Mac, directory: RemoteMacDirectory) {
        self.mac = mac
        self.directory = directory
        super.init()
        // 刚打开、还没接上时先用这台 Mac 上次的数。
        fill(with: RemoteSystemStatsView(feed: { [monitor] in monitor.feed ?? directory.existingClient(macID: mac.id)?.systemStats },
                                         problem: { [monitor] in
                                             monitor.macNeedsUpdate ? String(localized: "请将那台 Mac 上的 uTerm 更新到最新版。") : monitor.failure
                                         }))
    }

    deinit { running?.cancel() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let newWindow { center.addObserver(self, selector: #selector(visibilityChanged), name: NSWindow.didChangeOcclusionStateNotification, object: newWindow) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        run(window != nil)
    }

    @objc private func visibilityChanged() { run(window?.occlusionState.contains(.visible) == true) }

    private func run(_ isVisible: Bool) {
        guard isVisible != (running != nil) else { return }
        running?.cancel()
        running = isVisible ? Task { [monitor, mac, directory] in await monitor.run(mac, directory: directory) } : nil
    }
}

/// CPU、内存、磁盘、网络四行。
final class RemoteSystemStatsView: SettingsSectionView {
    /// - Parameter problem: 收不到时的原因，有它就不摆数字。
    init(feed: @escaping () -> RemoteSystemStatsFeed?, problem: @escaping () -> String? = { nil }) {
        super.init()
        let title = UDLabel(String(localized: "系统监控"), style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        title.markAsHeading()
        let uptime = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
        let note = UDLabel(style: .note, color: UDNSColor.text2, yieldsWidth: true)
        let history = SparklineView(color: UDNSColor.accentInk, capacity: RemoteSystemStats.historyLimit).pinned(height: 32)
        let memoryBar = UDLinearBarView(height: 4), diskBar = UDLinearBarView(height: 4)
        for bar in [memoryBar, diskBar] { bar.setAccessibilityElement(false) }
        let cpu = Metric("CPU", UDDialogStack.group([history, FillView.hairline()], spacing: 0))
        let memory = Metric(String(localized: "内存", comment: "系统监控"), memoryBar), disk = Metric(String(localized: "磁盘", comment: "系统监控"), diskBar)
        let received = Rate("arrow.down", String(localized: "下载")), sent = Rate("arrow.up", String(localized: "上传"))
        let network = UDDialogStack.row([UDLabel(String(localized: "网络"), style: .note, color: UDNSColor.text2, lines: 1), UDDialogStack.spacer(), received, sent], spacing: 12)
        let metrics = UDDialogStack.group([cpu, memory, disk, network], spacing: 12)
        fill(with: UDDialogStack.group([UDDialogStack.row([title, uptime], spacing: 6), note, metrics], spacing: 12))

        // 还没收到时照样摆出各行、值写「—」，数据来了不跳版。
        observe {
            let feed = feed(), stats = feed?.latest, problem = problem()
            uptime.text = stats.map { String(localized: "已运行 \(UTermFormat.uptime(seconds: $0.uptime))", comment: "系统监控：开机到现在多久，如「2d 22h」") } ?? ""
            FormParts.show(problem, in: note)
            metrics.isHidden = problem != nil
            history.samples = feed?.cpuHistory ?? []
            cpu.show(stats.map(Self.cpuDetail), stats?.cpu)
            memory.show(stats.flatMap(Self.memoryDetail), stats?.memoryFraction)
            disk.show(stats.flatMap(Self.diskDetail), stats?.diskUsedFraction)
            memoryBar.progress = stats?.memoryFraction ?? 0
            diskBar.progress = stats?.diskUsedFraction ?? 0
            received.show(stats?.received)
            sent.show(stats?.sent)
        }
    }

    private final class Metric: NSView {
        private let title: String
        private let detail = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        private let value = UDLabel(style: .metric, lines: 1)

        init(_ title: String, _ mark: NSView) {
            self.title = title
            super.init(frame: .zero)
            let label = UDLabel(title, style: .note, color: UDNSColor.text2, lines: 1)
            label.setContentHuggingPriority(.required, for: .horizontal)
            fill(with: UDDialogStack.group([UDDialogStack.row([label, detail, value], spacing: 8), mark], spacing: 6))
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func show(_ detail: String?, _ fraction: Double?) {
            self.detail.text = detail ?? ""
            value.text = fraction.map { UFormat.percent($0) } ?? UFormat.placeholder
            setAccessibilityLabel([title, detail ?? "", value.text].filter { !$0.isEmpty }.joined(separator: " "))
        }
    }

    private final class Rate: NSView {
        private let value = UDLabel(style: .metric, lines: 1)

        init(_ symbol: String, _ title: String) {
            super.init(frame: .zero)
            fill(with: UDDialogStack.row([UDSymbolView(symbol, size: 9, weight: .semibold, color: UDNSColor.text3), value], spacing: 4))
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
            setAccessibilityLabel(title)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func show(_ bytesPerSecond: Double?) {
            value.text = bytesPerSecond.map { UFormat.bytes(Int64(min(max($0, 0), 1e15))) + "/s" } ?? UFormat.placeholder
            setAccessibilityValue(value.text)
        }
    }

    private static func cpuDetail(_ stats: RemoteSystemStats) -> String {
        let cores = String(localized: "\(stats.cores) 核", comment: "状态栏：CPU 核数")
        guard let load = stats.load else { return cores }
        return cores + " · " + String(localized: "负载 \(String(format: "%.2f", load))", comment: "状态栏：主机平均负载")
    }

    private static func memoryDetail(_ stats: RemoteSystemStats) -> String? {
        stats.memoryUsed.map { UFormat.bytes(Int64(clamping: $0)) + " / " + UFormat.bytes(Int64(clamping: stats.memoryTotal)) }
    }

    private static func diskDetail(_ stats: RemoteSystemStats) -> String? {
        stats.diskAvailable.map {
            String(localized: "可用 \(UFormat.bytes(Int64(clamping: $0)))", comment: "系统监控：磁盘剩余空间，如「可用 311 GB」")
        }
    }
}
