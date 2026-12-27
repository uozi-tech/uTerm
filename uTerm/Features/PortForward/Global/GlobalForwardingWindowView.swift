import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// 全部主机的端口转发，只有一扇。界面在 `GlobalForwardingPage`。
struct GlobalForwardingWindowView: View {
    @Environment(\.modelContext) private var context
    @Environment(ForwardingCoordinator.self) private var coordinator
    @Environment(GlobalForwardingModel.self) private var model
    @Environment(HostKeyChallengeRelay.self) private var relay

    var body: some View {
        AppKitHost { GlobalForwardingPage(context: context, coordinator: coordinator, relay: relay, model: model) }
            .frame(minWidth: 680, minHeight: 560)
            .ignoresSafeArea(.container, edges: .top)
            .background(UD.bg)
            .background { WorkspaceWindowChrome(serverName: String(localized: "全局端口转发")) }
            .hostKeySheet(relay)
    }
}

/// 顶上是「启动时自动建立」的总开关和汇总，下面按主机分组列全部规则。
///
/// 每条规则一个「保持连接」：打开就立刻建立，以后随 uTerm 启动建立、断了自己重连；关掉就断开。和单台主机窗口里的
/// 「连接时自动启动」是两回事。
final class GlobalForwardingPage: ForwardingPage {
    private enum Item {
        case header(ServerProfile, isOnline: Bool, active: Int, total: Int, isFirst: Bool)
        case rule(ForwardRow.Content, ServerProfile)
    }

    @MainActor @Observable
    fileprivate final class Traffic { var stats: [UUID: GFTrafficStat] = [:] }

    private let model: GlobalForwardingModel
    private let profiles: ModelQuery<ServerProfile>
    private let rules: ModelQuery<ForwardingRule>
    private let traffic = Traffic()
    private var polling: Task<Void, Never>?

    init(context: ModelContext, coordinator: ForwardingCoordinator, relay: HostKeyChallengeRelay, model: GlobalForwardingModel) {
        self.model = model
        profiles = ModelQuery(context, sortBy: [SortDescriptor(\.sortOrder)])
        rules = ModelQuery(context, sortBy: [SortDescriptor(\.sortOrder)])
        super.init(context: context, coordinator: coordinator, relay: relay)
        fill(with: UDDialogStack.group([
            WindowTitleBarView(title: String(localized: "全局端口转发"), fill: UDNSColor.panel).pinned(height: WindowTitleBarView.height),
            banner(), FillView.hairline(), summary(), FillView.hairline(), list(),
        ], spacing: 0))
    }

    isolated deinit { polling?.cancel() }

    private var derived: GlobalForwardingDerived { GlobalForwardingDerived(profiles: profiles.items, rules: rules.items, coordinator: coordinator) }

    // MARK: - 顶上

    private func banner() -> NSView {
        let subtitle = UDLabel(style: .note, color: UDNSColor.text3, yieldsWidth: true)
        let reconnect = UDButtonView(String(localized: "重新连接"), style: .secondary, systemImage: "arrow.clockwise", height: 28) { [weak self] in
            guard let self else { return }
            model.runSequence(items: derived.launchItems, coordinator: coordinator, relay: relay, container: context.container)
        }
        let bar = UDIndeterminateBarView().pinned(width: 60)
        let toggle = toggle(get: { [model] in model.autoStartEnabled }, set: { [model] in model.autoStartEnabled = $0 })
        toggle.setAccessibilityLabel(String(localized: "uTerm 启动时自动建立隧道"))
        observe { [weak self, model] in
            guard let self else { return }
            let summary = derived.summary, failed = summary.failCount
            bar.isHidden = model.phase != .running
            reconnect.isHidden = model.phase != .done || failed == 0 || !model.autoStartEnabled
            switch model.phase {
            case .done:
                let up = String(localized: "\(summary.upCount) 条已建立"), down = String(localized: "\(failed) 条失败")
                subtitle.text = failed > 0 ? "\(up) · \(down)" : up
                subtitle.tint(up, UDNSColor.success)
                if failed > 0 { subtitle.tint(down, UDNSColor.danger) }
            case .running: subtitle.text = String(localized: "正在按顺序建立隧道…")
            case .idle:
                subtitle.text = model.autoStartEnabled ? String(localized: "打开 uTerm 时，\(summary.launchTotal) 条「保持连接」的隧道会自动建立")
                                                       : String(localized: "自动建立已关闭，隧道需手动开启")
            }
        }
        let texts = UDDialogStack.group([UDLabel(String(localized: "uTerm 启动时自动建立隧道"), style: UDTextStyle(size: 13, line: 18, weight: .medium), yieldsWidth: true), subtitle], spacing: 2)
        let view = NSView()
        view.fill(with: UDDialogStack.row([SymbolTile("bolt.fill", side: 34), texts, bar, reconnect, toggle], spacing: 14),
                  insets: NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16))
        return view
    }

    private func summary() -> NSView {
        let dot = UDStatusDotView(color: UDNSColor.success, diameter: 6)
        let active = UDLabel(style: .note, color: UDNSColor.text3, lines: 1), kept = UDLabel(style: .note, color: UDNSColor.text3, lines: 1)
        let total = UDLabel(style: .note, color: UDNSColor.text3, lines: 1)
        let add = UDButtonView(String(localized: "新建"), systemImage: "plus", height: 28)
        let picker = UDDropdownPanel(width: 320, alignment: .trailing) { [weak self] panel in
            self?.hostPicker { host in
                panel.close()
                self?.beginEdit(nil, on: host)
            } ?? NSView()
        }
        add.onPress = { [weak add] in if let add { picker.toggle(from: add) } }
        observe { [weak self] in
            guard let self else { return }
            let summary = derived.summary
            dot.color = summary.activeTotal > 0 ? UDNSColor.success : UDNSColor.text4
            active.text = String(localized: "\(summary.activeTotal) 条隧道活跃")
            kept.text = String(localized: "\(summary.launchTotal) 条保持连接")
            total.text = String(localized: "共 \(summary.ruleTotal) 条规则")
            add.isHidden = profiles.items.isEmpty
        }
        let view = NSView()
        view.fill(with: UDDialogStack.row([
            UDDialogStack.row([dot, active], spacing: 6), UDDialogStack.row([UDSymbolView("bolt.fill", size: 9, color: UDNSColor.accentInk), kept], spacing: 6),
            UDDialogStack.spacer(), total, add,
        ], spacing: 16), insets: NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16))
        return view
    }

    /// 先选主机再填规则；按分组列，点一台就走。
    private func hostPicker(_ choose: @escaping (ServerProfile) -> Void) -> NSView {
        let refs = profiles.items.map {
            QuickCommandHostRef(id: $0.id, name: QuickCommandTargets.displayName($0), group: $0.group, username: $0.username, host: $0.host, port: $0.port)
        }
        let list = HostPickerList(rows: HostPickerList.Row.grouped(refs, selectsGroups: false), kind: .action, maxHeight: 300) { [profiles] id in
            if let host = profiles.items.first(where: { $0.id == id }) { choose(host) }
        }
        let title = NSView()
        title.fill(with: UDLabel(String(localized: "选择主机 · 新建转发"), style: .label, color: UDNSColor.text3), insets: NSEdgeInsets(top: 8, left: 12, bottom: 6, right: 12))
        return UDDialogStack.group([title, FillView.hairline(), NSHostingView(rootView: list)], spacing: 0)
    }

    // MARK: - 列表

    private func list() -> NSView {
        let table = VariedListTable<Item, ForwardCell>(insets: NSEdgeInsets(top: 4, left: 0, bottom: 18, right: 0), height: {
            if case .header(_, _, _, _, let isFirst) = $0 { isFirst ? 32 : 40 } else { ForwardRow.height }
        }, make: { [weak self] in
            ForwardCell(actions: { server in
                .init(onToggle: { self?.keepConnected($0, $1, on: server) }, onRetry: { self?.retry($0, on: server) }, onEdit: { self?.beginEdit($0, on: server) })
            })
        }, configure: { cell, item in
            switch item {
            case .header(let host, let isOnline, let active, let total, _): cell.showHeader(host, isOnline: isOnline, active: active, total: total)
            case .rule(let content, let server): cell.showRule(content, on: server)
            }
        })
        let empty = EmptyStateView(symbol: "arrow.left.arrow.right", title: String(localized: "还没有端口转发规则"),
                                   message: String(localized: "点「新建」选一台主机，添加第一条转发规则。"))
        let area = NSView()
        area.setContentHuggingPriority(.init(1), for: .vertical)
        area.fill(with: table, insets: NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16))
        area.fill(with: empty)
        observe { [weak self] in
            guard let self else { return }
            let derived = derived, stats = traffic.stats
            let items = derived.sections.enumerated().flatMap { section, group -> [Item] in
                [.header(group.host, isOnline: derived.isOnline(group.host.id), active: derived.activeCount(group.host.id), total: group.rules.count, isFirst: section == 0)]
                    + group.rules.enumerated().map { index, rule in
                        .rule(.init(rule: rule, status: self.coordinator.status(rule.id), issue: self.coordinator.connectionIssue(rule.id)?.reason,
                                    position: .init(isFirst: index == 0, isLast: index == group.rules.count - 1), isGlobal: true, traffic: stats[rule.id]), group.host)
                    }
            }
            table.show(items)
            table.isHidden = items.isEmpty
            empty.isHidden = !items.isEmpty
        }
        return area
    }

    /// 只有拨开关才起停隧道：不观察 `launchAtAppStart`，iCloud 同步来的改动不能在这台机器上起停。
    private func keepConnected(_ rule: ForwardingRule, _ isOn: Bool, on server: ServerProfile) {
        rule.launchAtAppStart = isOn
        do {
            try context.save()
        } catch {
            AppLogger.error("保存「保持连接」失败：\(error)", category: "forwarding")
        }
        if !isOn {
            coordinator.stop(rule.id)
        } else if coordinator.status(rule.id) != .active {
            start(rule, on: server)
        }
    }

    private func beginEdit(_ rule: ForwardingRule?, on server: ServerProfile) {
        edit(rule, on: server, rules: rules.items.filter { $0.serverID == server.id })
    }

    override func tunnelRewired(_ rule: ForwardingRule, on server: ServerProfile) { if rule.launchAtAppStart { start(rule, on: server) } }
    override func rulesChanged() { rules.reload() }

    // MARK: - 流量

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        polling?.cancel()
        polling = window == nil ? nil : Task { [weak self, coordinator] in
            let clock = ContinuousClock()
            var last: (time: ContinuousClock.Instant, bytes: [UUID: TunnelBytes]) = (clock.now, [:])
            while !Task.isCancelled {
                let bytes = await coordinator.trafficSnapshot(), now = clock.now
                // 按真实间隔算速率：调度抖动、休眠唤醒都会让两次之间不止一秒。
                let elapsed = max(0.25, (now - last.time) / .seconds(1))
                let stats = bytes.reduce(into: [UUID: GFTrafficStat]()) { stats, item in
                    let previous = last.bytes[item.key]
                    // 隧道重启时计数清零，差是负的，按 0 算。
                    func rate(_ current: UInt64, _ before: UInt64?) -> UInt64 { UInt64(Double(before.map { current >= $0 ? current - $0 : 0 } ?? 0) / elapsed) }
                    stats[item.key] = GFTrafficStat(up: item.value.up, down: item.value.down, upRate: rate(item.value.up, previous?.up),
                                                    downRate: rate(item.value.down, previous?.down))
                }
                last = (now, bytes)
                guard let self else { return }
                if stats != traffic.stats { traffic.stats = stats }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// 列表的一格：主机那一行小标题，或者一条规则。
final class ForwardCell: NSView {
    private let actions: (ServerProfile) -> ForwardRow.Actions
    private let header = NSView()
    private let dot = UDStatusDotView(color: .clear, diameter: 7)
    private let name = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1)
    private let address = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private let count = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
    private var row: ForwardRow?
    private var server: ServerProfile?

    init(actions: @escaping (ServerProfile) -> ForwardRow.Actions) {
        self.actions = actions
        super.init(frame: .zero)
        name.setContentHuggingPriority(.required, for: .horizontal)
        let line = UDDialogStack.row([dot, name, address, count], spacing: 8)
        line.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(line)
        NSLayoutConstraint.activate([line.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 2), line.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -2),
                                     line.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -6)])
        fill(with: header)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func showHeader(_ host: ServerProfile, isOnline: Bool, active: Int, total: Int) {
        row?.isHidden = true
        header.isHidden = false
        dot.color = isOnline ? UDNSColor.success : UDNSColor.text4
        name.text = host.name.isEmpty ? host.host : host.name
        address.text = isOnline ? host.host : "\(host.host) · \(String(localized: "未连接"))"
        count.text = String(localized: "\(active)/\(total) 活跃")
    }

    func showRule(_ content: ForwardRow.Content, on server: ServerProfile) {
        header.isHidden = true
        // 动作绑着主机，格子换给别的主机用时重建这一行。
        if row == nil || self.server !== server {
            row?.removeFromSuperview()
            let row = ForwardRow(actions: actions(server))
            fill(with: row)
            self.row = row
            self.server = server
        }
        row?.isHidden = false
        row?.show(content)
    }
}

/// 汇总、组头和启动序列要的数据，一遍算完：每条规则只查一次状态。
@MainActor
struct GlobalForwardingDerived {
    let sections: [GFGroup<ServerProfile, ForwardingRule>]
    let counts: GFDerivedCounts
    let launchItems: [GlobalForwardingModel.LaunchItem]

    var summary: GFSummary { counts.summary }

    init(profiles: [ServerProfile], rules: [ForwardingRule],
         coordinator: ForwardingCoordinator) {
        sections = gfGroupByHost(hosts: profiles, rules: rules,
                                 hostID: { $0.id }, ruleServerID: { $0.serverID })
        counts = gfDerivedCounts(rules: rules,
                                 ruleServerID: { $0.serverID },
                                 status: { coordinator.status($0.id) },
                                 launchFlag: { $0.launchAtAppStart })
        // 按 `sections` 顺序展开 —— 序列推进顺序与列表自上而下一致（规则的全局
        // sortOrder 是按主机各自计数的，直接 filter 会跨主机交错）。
        launchItems = sections.flatMap { group in
            group.rules.filter(\.launchAtAppStart).map {
                GlobalForwardingModel.LaunchItem(rule: $0.snapshot, server: group.host)
            }
        }
    }

    func isOnline(_ hostID: UUID) -> Bool { counts.onlineHosts.contains(hostID) }
    func activeCount(_ hostID: UUID) -> Int { counts.activeByHost[hostID] ?? 0 }
}

