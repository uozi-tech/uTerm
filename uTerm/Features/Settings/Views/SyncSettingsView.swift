import AppKit
import SwiftUI
import UDesignKit

/// 设置 · 同步：iCloud 状态与同步诊断、Mac 主动发起的局域网全量加密同步、AI 会话保留窗口
/// （原「高级」里的「同步」与「历史」两组）。状态图标 / 色调 / 文案与 iOS 共用
/// `SyncStatusPresentation` / `SyncDiagnosticsPresentation` / `ChatRetentionPresentation`。
struct SyncSettingsView: View {
    /// Mac 作为局域网同步服务端，移动端通过 Bonjour 发现它。
    @Environment(LANSyncCoordinator.self) private var lanSync
    /// CloudKit 同步实时状态（订阅 NSPersistentCloudKitContainer 事件）。
    @Environment(CloudKitSyncMonitor.self) private var sync
    @Environment(\.preferencesStore) private var store
    @State private var showDiagnostics = false

    var body: some View {
        AppKitHost {
            SyncSettingsPage(lanSync: lanSync, sync: sync, store: store) { showDiagnostics = true }
        }
        .sheet(isPresented: $showDiagnostics) { SyncDiagnosticsView(sync: sync) }
    }
}

private final class SyncSettingsPage: SettingsPage {
    private let lanSync: LANSyncCoordinator
    private let sync: CloudKitSyncMonitor

    init(lanSync: LANSyncCoordinator, sync: CloudKitSyncMonitor, store: UserDefaults, showDiagnostics: @escaping () -> Void) {
        self.lanSync = lanSync
        self.sync = sync
        super.init(title: String(localized: "同步", comment: "设置分区"), subtitle: String(localized: "iCloud 后台同步与局域网快速同步"))
        install([cloudGroup(showDiagnostics), lanGroup(), historyGroup(store)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // 先过「是否登录 iCloud」门，再叠 monitor.phase；mac 不做本地回退，容器恒为 CloudKit。
    private static var loggedIntoiCloud: Bool { FileManager.default.ubiquityIdentityToken != nil }

    private func cloudGroup(_ showDiagnostics: @escaping () -> Void) -> NSView {
        let state = SlotView()
        let cloud = UDSettingsRowView(String(localized: "iCloud 同步"), trailing: state)
        let diagnostics = UDSettingsRowView(String(localized: "同步诊断"),
                                            trailing: UDButtonView(String(localized: "查看事件…"), style: .secondary, onPress: showDiagnostics))
        observe { [weak cloud, weak diagnostics, sync] in
            let loggedIn = Self.loggedIntoiCloud
            let status = sync.status(loggedIn: loggedIn)
            let look = SyncStatusPresentation.cloud(status)
            state.show(UDSettingsStatusView(symbol: look.symbol, tone: look.tone.udTone, text: status.label))
            cloud?.hint = SyncStatusPresentation.cloudHint(loggedIn: loggedIn)
            diagnostics?.hint = SyncStatusPresentation.diagnosticsSubtitle(status: status, lastError: sync.lastError)
        }
        return UDSettingsGroupView(title: "iCloud", rows: [cloud, diagnostics])
    }

    private func lanGroup() -> NSView {
        let state = SlotView()
        observe { [lanSync] in
            let look = SyncStatusPresentation.lan(lanSync.status)
            state.show(UDSettingsStatusView(symbol: look.symbol, tone: look.tone.udTone, text: lanSync.status.label))
        }
        let code = UDLabel(style: UDTextStyle(size: 16, line: 22, weight: .semibold, isMonospaced: true), lines: 1)
        code.isSelectable = true
        observe { [weak code, lanSync] in code?.text = lanSync.pairingCode }
        let status = UDSettingsRowView(String(localized: "发送状态", comment: "局域网同步的发送状态"), trailing: state)
        let pairing = UDSettingsRowView(String(localized: "配对码", comment: "局域网同步的配对码"),
                                        trailing: UDDialogStack.row([code, UDButtonView.copy { [lanSync] in lanSync.pairingCode }], spacing: 10))
        let group = UDSettingsGroupView(title: String(localized: "局域网", comment: "设置分组：局域网同步"), rows: [],
                                        footer: String(localized: "在 iPhone / iPad 的「局域网同步」中输入配对码，对方确认后开始传输。"))
        observe({ [lanSync] in lanSync.peers }, apply: { [weak group, lanSync] peers in
            let devices = peers.map { peer in
                UDSettingsListRowView(
                    icon: .symbol(settingsDeviceSymbol(for: peer.name)), tint: UDNSColor.accentInk, title: peer.name,
                    subtitle: String(localized: "已在局域网发现"),
                    trailing: [UDButtonView(String(localized: "发送同步", comment: "局域网同步：发送数据"), style: .secondary,
                                            systemImage: "arrow.up.circle") { lanSync.sendSync(to: peer) }])
            }
            group?.setRows([status] + devices + [pairing])
        })
        return group
    }

    private func historyGroup(_ store: UserDefaults) -> NSView {
        let days = Preference(ChatHistoryStore.retentionDaysKey, default: ChatHistoryStore.defaultRetentionDays, store: store)
        let group = UDSettingsGroupView(title: String(localized: "历史", comment: "设置分组：历史记录"), rows: [
            UDSettingsRowView(String(localized: "AI 对话保留"),
                              trailing: number(days, in: 0...3_650, width: 72,
                                               suffix: String(localized: "天", comment: "数值输入框后的单位：天"))),
        ])
        observe { [weak group] in group?.footer = ChatRetentionPresentation.footer(for: days.value, platform: .macOS) }
        return group
    }
}
