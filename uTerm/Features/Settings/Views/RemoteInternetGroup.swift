import AppKit
import SwiftData
import UDesignKit
import UniformTypeIdentifiers

/// 设置 › 远程控制 › 公网接入：导入自建中继的配置、允许经公网接入、按设备放行、保持唤醒。
final class RemoteInternetGroup: SettingsSectionView {
    @MainActor @Observable
    fileprivate final class State {
        var showsCode = false
        var showsPrompt = false
        var choosingHost = false
        /// 装着中继的主机。设置页之外（命令行）换了 / 导入了中继时也要重读。
        var managedHostID: UUID?
    }

    private let settings: RemoteControlSettings
    private let server: RemoteHostServer
    private let registry: TerminalSessionRegistry
    private let modelContext: ModelContext
    private let hosts: ModelQuery<ServerProfile>
    private let manager = RemoteRelayManager()
    private let state = State()

    init(_ context: RemoteSettingsContext) {
        settings = context.settings
        server = context.server
        registry = context.registry
        modelContext = context.modelContext
        hosts = ModelQuery(context.modelContext, sortBy: [SortDescriptor(\.name)])
        super.init()
        let settings = self.settings, server = self.server, state = self.state
        let deployPrompt = RemoteRelayAgentPromptBlock(purpose: .deploy, control: context.control, hosts: hosts, store: context.store)
        let updatePrompt = RemoteRelayAgentPromptBlock(purpose: .update, control: context.control, hosts: hosts, store: context.store)
        observe { [weak self, weak deployPrompt, weak updatePrompt] in
            let configured = server.relayConfig != nil
            deployPrompt?.isHidden = configured || !state.showsPrompt
            updatePrompt?.isHidden = !(configured && server.relayUpdates.updateAvailable && self?.managedHost == nil && state.showsPrompt)
        }
        let allow = UDSettingsRowView(String(localized: "允许经公网接入"),
                                      trailing: toggle(get: { settings.isInternetEnabled }, set: { settings.isInternetEnabled = $0 }))
        // 「保持唤醒」只拦闲置睡眠，合盖照样睡（系统规则，App 拦不住），紧贴开关说清楚。
        let awake = UDSettingsRowView(String(localized: "保持唤醒", comment: "不让 Mac 睡眠"),
                                      trailing: toggle(get: { settings.keepsAwakeForInternet }, set: { settings.keepsAwakeForInternet = $0 }))
        let lidNote = UDSettingsNoteView(tone: .muted, text: String(localized: "合盖仍会睡眠。要合盖使用，请接上电源和外接显示器。"))
        observe { [weak self, weak allow, weak awake, weak lidNote] in
            allow?.isHidden = server.relayConfig == nil
            let serving = self?.isServing ?? false
            awake?.isHidden = !serving
            lidNote?.isHidden = !serving
        }
        install([UDSettingsGroupView(title: String(localized: "公网接入"), rows: [
            blockRow(), relayRow(), deployPrompt, codeRow(), hostRow(), updateRow(), updatePrompt, notes(), allow, statusRow(), awake, lidNote,
        ], footer: String(localized: "跨网络连接。Mac 睡眠时不可用。"))])

        refreshInternetAccess()
        server.relayUpdates.refreshIfStale()
        observe({ server.relayConfig?.relayID }, apply: { [weak self] _ in self?.reloadManagedHost() })
    }

    /// 配了中继、允许公网接入，且这个构建能注册。
    private var isServing: Bool {
        server.relayConfig != nil && settings.isInternetEnabled && server.relayRegistrationBlock == nil
    }

    private var managedHost: ServerProfile? {
        state.managedHostID.flatMap { id in hosts.items.first { $0.id == id } }
    }

    // MARK: - 各行

    /// 这个构建为什么不注册中继（开发构建等）。
    private func blockRow() -> NSView {
        let slot = SlotView()
        observe { [server] in
            slot.show(server.relayRegistrationBlock.map { block in
                UDSettingsRowView(String(localized: "中继注册", comment: "设置项：中继注册状态"),
                                  hint: RemoteControlPresentation.relayRegistrationBlockHint(block),
                                  trailing: UDSettingsStatusView(symbol: "hammer.fill", tone: .warning,
                                                                 text: RemoteControlPresentation.relayRegistrationBlockLabel(block)))
            })
        }
        return slot
    }

    /// 中继：没配置时「导入配置」+「让 AI 部署」；配置后显示版本，其余动作收进更多菜单。
    private func relayRow() -> NSView {
        let slot = SlotView()
        observe { [weak self] in
            guard let self else { return }
            slot.show(server.relayConfig.map(self.configuredRelayRow) ?? self.missingRelayRow())
        }
        return slot
    }

    private func configuredRelayRow(_ config: RemoteRelayConfig) -> NSView {
        let more = UDMoreButtonView(help: String(localized: "更多操作")) { [weak self] in self?.relayMenu(config) ?? [] }
        return UDSettingsListRowView(icon: .symbol("server.rack"), tint: UDNSColor.accentInk, title: String(localized: "中继"),
                                     subtitle: RemoteControlPresentation.relaySubtitle(config, version: server.relayUpdates.runningVersion),
                                     trailing: [more])
    }

    private func missingRelayRow() -> NSView {
        UDSettingsListRowView(icon: .symbol("server.rack"), tint: UDNSColor.text3, title: String(localized: "中继"),
                              subtitle: RemoteControlPresentation.relayHint(nil), trailing: [
                                  promptButton(String(localized: "让 AI 部署…")),
                                  UDButtonView(String(localized: "导入配置")) { [weak self] in self?.importRelayConfig() },
                              ])
    }

    private func promptButton(_ title: String) -> UDButtonView {
        UDButtonView(state.showsPrompt ? String(localized: "收起", comment: "收起展开的内容") : title, style: .secondary) { [state] in
            state.showsPrompt.toggle()
        }
    }

    private func relayMenu(_ config: RemoteRelayConfig) -> [UDMenuItem] {
        [
            UDMenuItem(label: String(localized: "测试连接"), systemImage: "stethoscope") { [manager, server] in
                Task { await manager.check(config, updates: server.relayUpdates) }
            },
            UDMenuItem(label: state.showsCode ? String(localized: "收起二维码") : String(localized: "显示二维码"),
                       systemImage: "qrcode") { [state] in state.showsCode.toggle() },
            UDMenuItem(label: String(localized: "分享到我的设备…"), systemImage: "square.and.arrow.up") { [weak self] in
                self?.shareRelayLink(config)
            },
            UDMenuItem(label: String(localized: "导出配置文件…"), systemImage: "doc.badge.arrow.up") { [weak self] in
                self?.exportRelayConfig(config)
            },
            UDMenuItem(label: String(localized: "指定所在主机…"), systemImage: "link") { [state] in state.choosingHost.toggle() },
            UDMenuItem(label: String(localized: "更换配置…"), systemImage: "arrow.triangle.2.circlepath") { [weak self] in
                self?.importRelayConfig()
            },
            .divider(),
            UDMenuItem(label: String(localized: "移除中继…"), systemImage: "trash", danger: true) { [weak self] in
                self?.confirmRemove()
            },
        ]
    }

    private func codeRow() -> NSView {
        let slot = SlotView()
        observe { [server, state] in
            slot.show(state.showsCode ? server.relayConfig?.url.map {
                PairingQRCodeView(text: $0.absoluteString, caption: String(localized: "配置含成员密钥，仅供自己的设备扫描。"))
            } : nil)
        }
        return slot
    }

    private func hostRow() -> NSView {
        // 选了就写进这台中继的记录（按 `relayID`）；换中继时重读的那一次不写，免得写到别的中继名下。
        let picker = UDPickerView<UUID?>(selection: nil, options: [], menuWidth: 240, menuAlignment: .trailing) { [server, state] id in
            guard let config = server.relayConfig else { return }
            server.relayManagedHosts.set(id, for: config.relayID)
            state.managedHostID = id
        }
        let row = UDSettingsRowView(String(localized: "所在主机", comment: "中继装在哪台主机上"), hint: String(localized: "用于更新中继"),
                                    trailing: picker)
        observe { [weak picker, weak row, hosts, server, state] in
            picker?.options = [(nil, String(localized: "不指定"))] + hosts.items.filter { !$0.sftpOnly }.map { (Optional($0.id), $0.name) }
            picker?.selection = state.managedHostID
            row?.isHidden = server.relayConfig == nil || !state.choosingHost
        }
        return row
    }

    private func updateRow() -> NSView {
        let slot = SlotView()
        observe { [weak self] in
            guard let self else { return }
            let updates = server.relayUpdates
            guard server.relayConfig != nil, updates.updateAvailable, let latest = updates.latestVersion else {
                slot.show(nil)
                return
            }
            let host = managedHost
            let action = host == nil
                ? promptButton(String(localized: "让 AI 更新…"))
                : UDButtonView(String(localized: "更新", comment: "更新中继到新版本"), isLoading: manager.updatePhase == .running) { [weak self] in
                    self?.confirmUpdate()
                }
            slot.show(UDSettingsRowView(String(localized: "有新版本 \(latest)"),
                                        hint: RemoteControlPresentation.relayUpdateHint(running: updates.runningVersion, host: host?.name),
                                        trailing: action))
        }
        return slot
    }

    /// 更新与测试的结果。
    private func notes() -> NSView {
        let slot = SlotView()
        observe { [manager, server] in
            guard server.relayConfig != nil else {
                slot.show(nil)
                return
            }
            var notes = [RemoteControlPresentation.relayUpdateNote(manager.updatePhase)].compactMap { $0 }
                .map { UDSettingsNoteView(tone: $0.tone.udTone, text: $0.text) }
            if manager.isChecking {
                notes.append(UDSettingsNoteView(tone: .muted, text: String(localized: "正在测试连接…")))
            } else if let check = manager.lastCheck {
                notes += RemoteControlPresentation.relayCheckNotes(check).map { UDSettingsNoteView(tone: $0.tone.udTone, text: $0.text) }
            }
            slot.show(notes.isEmpty ? nil : UDDialogStack.group(notes, spacing: 0))
        }
        return slot
    }

    private func statusRow() -> NSView {
        let slot = SlotView()
        observe { [weak self] in
            guard let self, isServing else {
                slot.show(nil)
                return
            }
            let relay = server.relayState, look = RemoteControlPresentation.relayStatus(relay)
            var trailing: [NSView] = [UDSettingsStatusView(symbol: look.symbol, tone: look.tone.udTone,
                                                           text: RemoteControlPresentation.relayStatusLabel(relay))]
            if relay == .superseded {
                trailing.append(UDButtonView(String(localized: "重新连接"), style: .secondary) { [server] in server.reconnectRelay() })
            }
            slot.show(UDSettingsRowView(String(localized: "中继状态", comment: "设置项：中继连接状态"),
                                        hint: RemoteControlPresentation.relayStatusHint(relay),
                                        trailing: UDDialogStack.row(trailing, spacing: 10)))
        }
        return slot
    }

    // MARK: - 动作

    private func refreshInternetAccess() {
        server.updateInternetAccess(enabled: settings.isEnabled && settings.isInternetEnabled,
                                    keepAwake: settings.keepsAwakeForInternet)
    }

    private func reloadManagedHost() {
        state.managedHostID = server.relayConfig.flatMap { server.relayManagedHosts.host(for: $0.relayID) }
    }

    private func confirmUpdate() {
        guard let host = managedHost else { return }
        confirm(String(localized: "更新中继？"), String(localized: "将在「\(host.name)」上更新并重启中继，现有连接会短暂断开。"),
                action: String(localized: "更新", comment: "更新中继到新版本")) { [weak self] in
            guard let self, let config = server.relayConfig else { return }
            Task {
                await self.manager.update(config, on: host, container: self.modelContext.container, registry: self.registry,
                                          updates: self.server.relayUpdates)
            }
        }
    }

    /// 会关掉公网接入、删掉中继配置（含成员密钥）。
    private func confirmRemove() {
        confirm(String(localized: "移除中继？"), String(localized: "将关闭公网接入，并删除这台 Mac 上的中继配置。"),
                action: String(localized: "移除"), destructive: true) { [weak self] in
            guard let self else { return }
            settings.isInternetEnabled = false
            server.clearRelayConfig()
            state.showsCode = false
            refreshInternetAccess()
        }
    }

    /// AirDrop / 信息 / 隔空投送给自己的设备。链接含成员密钥，手机上的 uTerm 打开它会先确认再导入。
    private func shareRelayLink(_ config: RemoteRelayConfig) {
        guard let url = config.url, let view = window?.contentView else { return }
        let anchor = NSRect(x: view.bounds.maxX - 60, y: view.bounds.maxY - 120, width: 1, height: 1)
        NSSharingServicePicker(items: [url]).show(relativeTo: anchor, of: view, preferredEdge: .minY)
    }

    private static let configEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private func exportRelayConfig(_ config: RemoteRelayConfig) {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "uterm-relay.json"
        panel.allowedContentTypes = [.json]
        panel.message = String(localized: "这份文件含成员密钥，只发给自己的设备。")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try Self.configEncoder.encode(config).write(to: url, options: .atomic)
            } catch {
                self?.explain(String(localized: "无法导出中继配置"), error.localizedDescription)
            }
        }
    }

    private func importRelayConfig() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            if let problem = self.importRelayConfig(from: url) { self.explain(String(localized: "无法导入中继配置"), problem) }
        }
    }

    /// 返回出错说明，成功为 nil。
    private func importRelayConfig(from url: URL) -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            guard let config = RemoteRelayConfig(importing: try Data(contentsOf: url)) else {
                return String(localized: "这不是 uterm-relay 的配置文件。在中继所在的主机上运行 uterm-relay config 生成。")
            }
            guard server.importRelayConfig(config) else { return String(localized: "保存到钥匙串失败。") }
            refreshInternetAccess()
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
