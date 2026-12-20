import AppKit
import SwiftUI
import UDesignKit

/// 收一台 Mac 的系统指标：没连着就连上（和窗口共用一条连接），断了接着重连，任务取消就放手。
@MainActor
@Observable
final class RemoteSystemMonitor {
    /// 折线的长度：约 2 分钟。
    static let historyLimit = 60

    private(set) var stats: RemoteSystemStats?
    /// CPU 占用，0…1，旧的在前。
    private(set) var cpuHistory: [Double] = []
    /// 上一次没连上的原因。
    private(set) var failure: String?
    /// 连上了，但那台 Mac 上的 uTerm 还不会报系统指标。
    private(set) var macNeedsUpdate = false

    /// 一直跑到任务取消。
    func run(_ mac: RemoteMacDirectory.Mac, directory: RemoteMacDirectory) async {
        let client = directory.acquireClient(for: mac)
        let watcher = UUID()
        client.watchSystemStats(watcher) { [weak self] in self?.receive($0) }
        defer {
            client.watchSystemStats(watcher, nil)
            directory.releaseClient(macID: mac.id)
        }

        var failures = 0
        while !Task.isCancelled {
            if client.state != .connected {
                stats = nil
                cpuHistory = []
                if client.canAutoReconnect { await client.connect(quietly: true) }
            }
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

    func receive(_ stats: RemoteSystemStats) {
        self.stats = stats
        guard let cpu = stats.cpu else { return }
        cpuHistory.append(cpu)
        if cpuHistory.count > Self.historyLimit { cpuHistory.removeFirst() }
    }
}

/// 「我的 Mac」详情里的系统监控。窗口看得见才连着收；最小化、被完全盖住、锁屏时放手。
struct RemoteSystemStatsSection: View {
    let mac: RemoteMacDirectory.Mac

    @Environment(RemoteMacDirectory.self) private var directory
    @State private var monitor = RemoteSystemMonitor()
    @State private var windowVisible = true

    private struct Session: Hashable {
        /// 重新配对后公钥变了，目录会换一个客户端：跟着换。
        let key: Data?
        let visible: Bool
    }

    var body: some View {
        RemoteSystemStatsView(monitor: monitor)
            .background(WindowVisibilityReader { windowVisible = $0 })
            .task(id: Session(key: mac.publicKey, visible: windowVisible)) {
                if windowVisible { await monitor.run(mac, directory: directory) }
            }
    }
}

/// 所在窗口看不看得见变了就回调。
private struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.onChange = onChange }

    final class Probe: NSView {
        var onChange: (@MainActor (Bool) -> Void)?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let newWindow else { return }
            center.addObserver(self, selector: #selector(occlusionChanged),
                               name: NSWindow.didChangeOcclusionStateNotification, object: newWindow)
        }

        @objc private func occlusionChanged() {
            onChange?(window?.occlusionState.contains(.visible) == true)
        }
    }
}

/// CPU、内存、磁盘、网络四行。
struct RemoteSystemStatsView: View {
    let monitor: RemoteSystemMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Text("系统监控").tracking(0.5).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if let stats = monitor.stats {
                    Text("已运行 \(UTermFormat.uptime(seconds: stats.uptime))", comment: "系统监控：开机到现在多久，如「2d 22h」")
                }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(UD.text3)
            if monitor.macNeedsUpdate {
                note(String(localized: "请将那台 Mac 上的 uTerm 更新到最新版。"))
            } else if monitor.stats == nil, let failure = monitor.failure {
                note(failure)
            } else {
                metrics(monitor.stats)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(UD.text3)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 还没收到时照样摆出各行、值写「—」，数据来了不跳版。
    @ViewBuilder
    private func metrics(_ stats: RemoteSystemStats?) -> some View {
        row("CPU", detail: stats.map(Self.cpuDetail), fraction: stats?.cpu) {
            Sparkline(samples: monitor.cpuHistory, color: UD.accent, capacity: RemoteSystemMonitor.historyLimit)
                .frame(height: 32)
                .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1) }
                .accessibilityHidden(true)
        }
        row(String(localized: "内存", comment: "系统监控"), detail: stats.flatMap(Self.memoryDetail),
            fraction: stats?.memoryFraction) { bar(stats?.memoryFraction) }
        row(String(localized: "磁盘", comment: "系统监控"), detail: stats.flatMap(Self.diskDetail),
            fraction: stats?.diskUsedFraction) { bar(stats?.diskUsedFraction) }
        HStack(spacing: 12) {
            Text("网络").foregroundStyle(UD.text2)
            Spacer(minLength: 0)
            rate("arrow.down", String(localized: "下载"), stats?.received)
            rate("arrow.up", String(localized: "上传"), stats?.sent)
        }
        .font(.system(size: 12))
    }

    private func row(_ label: String, detail: String?, fraction: Double?, @ViewBuilder mark: () -> some View) -> some View {
        VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label).foregroundStyle(UD.text2)
                Text(detail ?? "").font(.system(size: 11)).foregroundStyle(UD.text3).lineLimit(1)
                Spacer(minLength: 0)
                Text(fraction.map { UFormat.percent($0) } ?? UFormat.placeholder).foregroundStyle(UD.text)
            }
            .font(.system(size: 12))
            .monospacedDigit()
            .accessibilityElement(children: .combine)
            mark()
        }
    }

    private func bar(_ fraction: Double?) -> some View {
        UDLinearBar(progress: fraction ?? 0, color: UD.accent, height: 4).accessibilityHidden(true)
    }

    private func rate(_ symbol: String, _ label: String, _ bytesPerSecond: Double?) -> some View {
        let value = bytesPerSecond.map { UFormat.bytes(Int64(min(max($0, 0), 1e15))) + "/s" } ?? UFormat.placeholder
        return HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).foregroundStyle(UD.text3)
            Text(value).monospacedDigit().foregroundStyle(UD.text)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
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
