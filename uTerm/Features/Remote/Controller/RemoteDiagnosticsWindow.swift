import AppKit
import SwiftUI
import UDesignKit

/// 网络诊断窗口：一台 Mac 一个。从「我的 Mac」里那台 Mac 的菜单打开。
nonisolated struct RemoteDiagnosticsWindowID: Hashable, Codable, Sendable {
    let macID: String
}

/// 对一台配对过的 Mac 把局域网、IPv6 直连、IPv4 直连、中继各测一遍，看实际会走哪条路、有多快。
/// 每条路都只走自己，不影响正在用的连接。状态在共享的 `RemotePathDiagnosticsModel`，和手机上的诊断页同一套。
struct RemoteDiagnosticsWindowView: View {
    let windowID: RemoteDiagnosticsWindowID?

    @Environment(RemoteMacDirectory.self) private var directory
    @State private var model = RemotePathDiagnosticsModel(log: RemotePathMatrixLog(defaults: RemoteLocalState.defaults))

    var body: some View {
        VStack(spacing: 0) {
            AppKitHost { WindowTitleBarView(title: title, fill: WS.canvasNSColor, separator: false) }.id(title).frame(height: WindowTitleBarView.height)
            RemoteDiagnosticsContent(model: model, macID: windowID?.macID) {
                await LocalShellService.shared.client.rdmaDiagnostics()
            }
            .udCard()
            .padding(.horizontal, UD.Layout.cardInset)
            .padding(.bottom, UD.Layout.cardInset)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(UD.pageBg)
        .background { WorkspaceWindowChrome(serverName: "", background: WS.canvasNSColor) }
        .background { WindowTitleBinding(title: title) }
        .frame(minWidth: 520, minHeight: 480)
        .onAppear {
            if directory.isActivated { directory.startBrowsing() } else { directory.activate() }
        }
        .onDisappear { model.stop() }
    }

    private var title: String {
        let name = windowID.flatMap { id in directory.macs.first { $0.id == id.macID }?.name }
        return name.map { String(localized: "网络诊断 · \($0)") } ?? String(localized: "网络诊断")
    }
}

/// 窗口正文。单独一层方便截图验收。
struct RemoteDiagnosticsContent: View {
    let model: RemotePathDiagnosticsModel
    let macID: String?
    var loadRDMA: (@Sendable () async -> LocalRDMADiagnostics?)? = nil

    @Environment(RemoteMacDirectory.self) private var directory
    @Environment(\.preferencesStore) private var store

    var body: some View {
        AppKitHost { RemoteDiagnosticsPage(model: model, macID: macID, directory: directory, store: store, loadRDMA: loadRDMA) }
            // 页面开着时持续刷新这台 Mac 在不在中继上。
            .task { await directory.keepLiveStatusFresh() }
    }

    nonisolated static func reachability(_ mac: RemoteMacDirectory.Mac, onLAN: Bool) -> String {
        mac.reachabilityLabel(.routes, onLocalNetwork: onLAN)
    }

    nonisolated static func rdmaStatusText(_ rdma: LocalRDMADiagnostics) -> String {
        guard rdma.supported else { return String(localized: "当前设备不支持") }
        return rdma.enabled ? String(localized: "已启用") : String(localized: "未启用")
    }

    nonisolated static func rdmaCableHint(port: LocalRDMAPortInfo, in rdma: LocalRDMADiagnostics) -> String? {
        guard port == rdma.cableUpgradeCandidate,
              let gbps = port.linkGbps,
              let maxGbps = rdma.maxReportedPortGbps else { return nil }
        return String(localized: "当前 \(gbps) Gbps，更换雷电 5 线缆可达 \(maxGbps) Gbps")
    }

    nonisolated static func rdmaInactiveFooter(_ rdma: LocalRDMADiagnostics) -> String? {
        guard rdma.inactivePortCount > 0 else { return nil }
        if rdma.activePorts.isEmpty {
            return String(localized: "\(rdma.inactivePortCount) 个端口未连接")
        }
        return String(localized: "其余 \(rdma.inactivePortCount) 个端口未连接")
    }

    /// 粗估耗时：一条路通了约 3 秒（建连加 40 次往返），不通时等到超时约 8 秒，取中间值。
    nonisolated static func estimate(modes: Int, rounds: Int) -> String {
        let seconds = modes * max(1, rounds) * 5
        return seconds < 60 ? String(localized: "\(seconds) 秒") : String(localized: "\((seconds + 30) / 60) 分钟")
    }

    nonisolated static func context(_ run: [RemotePathProbeResult]) -> String? {
        RemotePathMatrixLog.context(run)
    }
}

private final class RemoteDiagnosticsPage: SettingsPage {
    @MainActor @Observable
    fileprivate final class State {
        var relayName: String?
        var rdma: LocalRDMADiagnostics?
        /// 展开着的历史；nil = 收着。
        var history: [[RemotePathProbeResult]]?
    }

    private let model: RemotePathDiagnosticsModel
    private let macID: String?
    private let directory: RemoteMacDirectory
    private let state = State()
    private let note: Preference<String>
    private let rounds: Preference<Int>
    /// 跳过的路（逗号分隔）。存跳过的而不是要测的：以后加了新路，默认就会测。
    private let skipped: Preference<String>
    private var loading: Task<Void, Never>?

    init(model: RemotePathDiagnosticsModel, macID: String?, directory: RemoteMacDirectory, store: UserDefaults, loadRDMA: (@Sendable () async -> LocalRDMADiagnostics?)?) {
        self.model = model
        self.macID = macID
        self.directory = directory
        note = Preference(DefaultsKey.remoteIceProbeNote, default: "", store: store)
        rounds = Preference(DefaultsKey.remotePathMatrixRounds, default: 3, store: store)
        skipped = Preference(DefaultsKey.remotePathMatrixSkippedModes, default: "", store: store)
        super.init(title: String(localized: "网络诊断"), subtitle: String(localized: "分别检测局域网、IPv6 直连、IPv4 直连和中继，不影响现有连接。"))
        install([targetGroup(), rdmaGroup(), runGroup(), resultsGroup(), settingsGroup(), historyGroup()])
        loading = Task { [model, state, directory] in
            state.relayName = directory.relayServerName()
            model.reloadHistory()
            await model.refreshNetwork()
            if let loadRDMA { state.rdma = await loadRDMA() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    isolated deinit { loading?.cancel() }

    private var mac: RemoteMacDirectory.Mac? { directory.macs.first { $0.id == macID && $0.expectedPeer != nil } }
    private var modes: [RemotePathProbeMode] { RemotePathProbeSkips(rawValue: skipped.value).enabledModes }

    private static func value(_ text: String, isMonospaced: Bool = false) -> UDLabel {
        let label = UDLabel(text, style: isMonospaced ? .code : .note, color: UDNSColor.text2, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        label.alignment = .right
        label.isSelectable = isMonospaced
        return label
    }

    // MARK: - 对象与环境

    private func targetGroup() -> NSView {
        let target = SlotView(), connection = SlotView(), interfaces = SlotView()
        let network = Self.value(""), relay = Self.value("")
        let publicOnly = UDSettingsRowView(String(localized: "只走公网"), hint: String(localized: "实际连接不使用局域网，诊断仍会检测。"), icon: "globe", trailing: Self.value(String(localized: "已打开")))
        observe { [weak self] in
            guard let self else { return }
            let mac = mac
            target.show(mac.map {
                UDSettingsListRowView(icon: .symbol("desktopcomputer"), tint: $0.isOnline ? UDNSColor.success : UDNSColor.text4, title: $0.name,
                                      subtitle: RemoteDiagnosticsContent.reachability($0, onLAN: directory.isOnLocalNetwork($0)))
            } ?? UDSettingsEmptyRowView(symbol: "desktopcomputer", text: String(localized: "这台 Mac 还没配对，或已被忘记。先在「我的 Mac」里配对。")))
            let ports = mac.map(directory.localNetworkInterfaces) ?? []
            interfaces.show(ports.isEmpty ? nil : UDSettingsRowView(String(localized: "局域网接口"), icon: "cable.connector", trailing: Self.value(ports.joined(separator: ", "), isMonospaced: true)))
            publicOnly.isHidden = !directory.internetOnly
        }
        observe { [weak self] in
            guard let self else { return }
            let active = mac.flatMap(directory.activeClient).flatMap { $0.state == .connected ? $0 : nil }
            connection.show(active.map { client in
                let port = client.activeInterfaceName.flatMap { $0.isEmpty ? nil : $0 }
                let text = [client.path?.label, port].compactMap(\.self).joined(separator: " · ")
                return UDSettingsRowView(String(localized: "当前连接"), icon: "link", trailing: Self.value(text.isEmpty ? String(localized: "已连接") : text))
            })
        }
        observe { [model, state] in
            network.text = model.network
            relay.text = state.relayName ?? String(localized: "未配置")
        }
        return UDSettingsGroupView(title: String(localized: "检测对象"), rows: [
            target, connection, interfaces, UDSettingsRowView(String(localized: "这台 Mac 的网络"), icon: "network", trailing: network),
            UDSettingsRowView(String(localized: "中继"), icon: "point.3.connected.trianglepath.dotted", trailing: relay), publicOnly,
        ])
    }

    // MARK: - 雷电 RDMA

    private func rdmaGroup() -> NSView {
        let group = UDSettingsGroupView(title: String(localized: "雷电 RDMA"), rows: [])
        observe({ [state] in state.rdma }, apply: { [weak group] rdma in
            group?.isHidden = rdma == nil
            guard let rdma else { return }
            let status = UDSettingsStatusView(symbol: nil, color: rdma.enabled ? UDNSColor.success : UDNSColor.text4, text: RemoteDiagnosticsContent.rdmaStatusText(rdma))
            group?.setRows([UDSettingsRowView(String(localized: "状态"), icon: "bolt.horizontal", trailing: rdma.supported ? status : Self.value(RemoteDiagnosticsContent.rdmaStatusText(rdma)))]
                + rdma.activePorts.map { port in
                    let text = port.linkGbps.map { String(localized: "已连接 · \($0) Gbps") } ?? String(localized: "已连接")
                    return UDSettingsRowView(port.deviceName, hint: RemoteDiagnosticsContent.rdmaCableHint(port: port, in: rdma), trailing: UDSettingsStatusView(symbol: nil, color: UDNSColor.success, text: text))
                })
            group?.footer = RemoteDiagnosticsContent.rdmaInactiveFooter(rdma)
        })
        return group
    }

    // MARK: - 运行

    private func runGroup() -> NSView {
        let start = UDButtonView(String(localized: "开始", comment: "开始检测")) { [weak self] in self?.run() }
        start.keyEquivalent = "\r"
        let idle = UDSettingsRowView(String(localized: "开始检测"), hint: " ", trailing: start)
        let progress = UDLabel(style: .note, color: UDNSColor.text2, lines: 1, yieldsWidth: true), bar = UDLinearBarView(height: 4)
        let stop = UDButtonView(String(localized: "停止", comment: "停止检测"), style: .secondary) { [model] in model.stop() }
        let running = UDSettingsBlockView(UDDialogStack.group([UDDialogStack.row([progress, stop], spacing: 8), bar], spacing: 8))
        observe { [weak self] in
            guard let self else { return }
            idle.isHidden = model.isRunning
            running.isHidden = !model.isRunning
            start.isEnabled = !model.isRunning && mac != nil && !modes.isEmpty
            progress.text = model.progressText
            bar.progress = Double(model.current.count) / Double(max(1, model.currentTotal))
            idle.hint = String(localized: "\(modes.count) 条路径，每条 \(rounds.value) 轮，约需 \(RemoteDiagnosticsContent.estimate(modes: modes.count, rounds: rounds.value))。")
        }
        return UDSettingsGroupView(rows: [idle, running])
    }

    private func run() {
        guard let mac, let probe = directory.pathMatrixRunner(for: mac) else { return }
        model.run(runner: probe.runner, peer: probe.peer, rounds: rounds.value, modes: modes, note: note.value)
    }

    // MARK: - 结果

    private func resultsGroup() -> NSView {
        let group = UDSettingsGroupView(rows: [])
        observe { [weak self, weak group] in
            guard let self, let group else { return }
            let results = model.shown, summaries = model.summaries
            group.isHidden = results.isEmpty
            group.title = model.resultsTitle
            group.footer = RemoteDiagnosticsContent.context(results)
            let verdict: [NSView] = model.isRunning ? [] : [Self.verdict(RemotePathVerdict.chosen(summaries, skipsLocalNetwork: directory.internetOnly), untested: model.untested,
                                                                         skipsLocalNetwork: directory.internetOnly)]
            group.setRows(verdict + summaries.map { Self.summary($0, results: results) })
        }
        return group
    }

    /// 结论：实际连接会走哪条路。
    private static func verdict(_ chosen: RemotePathProbeSummary?, untested: [RemotePathProbeMode], skipsLocalNetwork: Bool) -> NSView {
        let texts = UDDialogStack.group([
            UDLabel(RemotePathVerdict.title(chosen: chosen, untested: untested), style: UDTextStyle(size: 14, line: 20, weight: .semibold), yieldsWidth: true),
            UDLabel(RemotePathVerdict.detail(chosen: chosen, untested: untested, skipsLocalNetwork: skipsLocalNetwork), style: .note, color: UDNSColor.text2, yieldsWidth: true),
        ], spacing: 4)
        let row = UDDialogStack.row([UDSymbolView(chosen == nil ? "xmark.octagon.fill" : "checkmark.seal.fill", size: 18, color: chosen == nil ? UDNSColor.danger : UDNSColor.success), texts], spacing: 12)
        row.alignment = .top
        return UDSettingsBlockView(row)
    }

    /// 一条路的汇总：通过率着色，右边四个读数；没通过的写原因。
    private static func summary(_ summary: RemotePathProbeSummary, results: [RemotePathProbeResult]) -> NSView {
        let tone = switch summary.tone {
        case .passed: UDNSColor.success
        case .partial: UDNSColor.caution
        case .failed: UDNSColor.danger
        }
        let mode = UDLabel(summary.mode.label, style: .emphasis, lines: 1)
        mode.widthAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
        var line: [NSView] = [UDStatusDotView(color: tone, diameter: 7), mode, UDLabel("\(summary.successes)/\(summary.attempts)", style: .code, color: tone, lines: 1), UDDialogStack.spacer()]
        if summary.successes > 0 {
            line += [metric(String(localized: "建立"), summary.medianSetupMillis.map { "\($0) ms" }), metric(String(localized: "往返"), RemotePathProbeSummary.millis(summary.medianRoundTripMillis)),
                     metric("p95", RemotePathProbeSummary.millis(summary.medianP95Millis)), metric(String(localized: "丢包"), summary.meanLossPercent.map { "\($0)%" })]
        }
        var rows: [NSView] = [UDDialogStack.row(line, spacing: 10)]
        func detail(_ text: String, _ style: UDTextStyle) {
            let label = UDLabel(text, style: style, color: UDNSColor.text2, yieldsWidth: true), row = NSView()
            label.isSelectable = true
            row.fill(with: label, insets: NSEdgeInsets(top: 0, left: 17, bottom: 0, right: 0))
            rows.append(row)
        }
        if summary.mode == .localNetwork, let port = summary.interfaceName { detail(port, .code) }
        let failures = RemotePathProbeSummary.failures(of: summary.mode, in: results)
        if !failures.isEmpty { detail(failures, .note) }
        return UDSettingsBlockView(UDDialogStack.group(rows, spacing: 6))
    }

    private static func metric(_ title: String, _ value: String?) -> NSView {
        let stack = NSStackView(views: [UDLabel(title, style: .label, color: UDNSColor.text3, lines: 1), UDLabel(value ?? "–", style: .code, color: value == nil ? UDNSColor.text4 : UDNSColor.text, lines: 1)])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 1
        stack.widthAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true
        return stack
    }

    // MARK: - 设置

    private func settingsGroup() -> NSView {
        let toggles = RemotePathProbeMode.allCases.map { mode in
            let view = toggle(get: { [skipped] in RemotePathProbeSkips(rawValue: skipped.value)[enabled: mode] }, set: { [skipped] in
                var skips = RemotePathProbeSkips(rawValue: skipped.value)
                skips[enabled: mode] = $0
                skipped.value = skips.rawValue
            })
            return (row: UDSettingsRowView(mode.label, trailing: view), control: view)
        }
        let count = number(rounds, in: 1...10, width: 56, suffix: String(localized: "轮"))
        observe { [model] in
            for item in toggles { item.control.isEnabled = !model.isRunning }
            count.isEnabled = !model.isRunning
        }
        let field = UDTextFieldView(placeholder: String(localized: "选填"), text: note.value) { [note] in note.value = $0 }.pinned(width: 200)
        field.setAccessibilityLabel(String(localized: "备注"))
        return UDSettingsGroupView(title: String(localized: "检测设置"), rows: toggles.map(\.row) + [
            UDSettingsRowView(String(localized: "每条路径的轮数"), trailing: count),
            UDSettingsRowView(String(localized: "备注"), hint: String(localized: "随结果保存，如「公司 Wi-Fi ↔ 家里电信」。"), trailing: field),
        ])
    }

    // MARK: - 历史

    private func historyGroup() -> NSView {
        let show = UDButtonView("", style: .secondary) { [model, state] in state.history = state.history == nil ? RemotePathMatrixLog.runs(model.log.load()) : nil }
        let more = UDMoreButtonView(help: String(localized: "更多")) { [weak self] in [
            UDMenuItem(label: String(localized: "拷贝全部"), systemImage: "doc.on.doc") { if let self { Pasteboard.copy(self.model.log.exportAllText()) } },
            UDMenuItem(label: String(localized: "清空…"), systemImage: "trash", danger: true) { self?.clearHistory() },
        ] }
        let summary = UDSettingsRowView("", trailing: UDDialogStack.row([show, more], spacing: 6))
        let group = UDSettingsGroupView(title: String(localized: "历史记录"), rows: [summary], footer: String(localized: "仅保存在这台 Mac 上，保留最近 300 条。"))
        observe { [model, state] in
            let isEmpty = model.historyCount == 0
            summary.label = isEmpty ? String(localized: "还没有记录") : String(localized: "共 \(model.historyCount) 条结果")
            show.title = state.history == nil ? String(localized: "查看", comment: "查看历史记录") : String(localized: "收起", comment: "收起历史记录")
            show.isEnabled = !isEmpty
            more.isEnabled = !isEmpty
        }
        observe({ [state] in state.history }, apply: { [weak group] history in group?.setRows([summary] + (history ?? []).flatMap(Self.historyRun)) })
        return group
    }

    /// 历史里的一次检测：时间、网络与备注，下面各条路。
    private static func historyRun(_ run: [RemotePathProbeResult]) -> [NSView] {
        let date = UDLabel(run.first?.date.formatted(date: .abbreviated, time: .shortened) ?? "", style: FormParts.fieldTitle, color: UDNSColor.text2, lines: 1)
        date.setContentHuggingPriority(.required, for: .horizontal)
        let context = UDLabel(RemoteDiagnosticsContent.context(run) ?? "", style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        return [UDSettingsBlockView(UDDialogStack.row([date, context], spacing: 8))] + RemotePathProbeSummary.summarize(run).map { summary($0, results: run) }
    }

    private func clearHistory() {
        confirm(String(localized: "清空全部诊断记录？"), String(localized: "只删这台 Mac 上的记录。"), action: String(localized: "清空"), destructive: true) { [model, state] in
            model.clearHistory()
            state.history = nil
        }
    }
}
