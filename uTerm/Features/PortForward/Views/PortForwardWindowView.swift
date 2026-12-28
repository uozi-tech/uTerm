import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// 一台主机的端口转发窗口。界面在 `PortForwardPage`。
struct PortForwardWindowView: View {
    let windowID: PortForwardWindowID?

    @Query private var profiles: [ServerProfile]
    @Environment(\.modelContext) private var context
    @Environment(ForwardingCoordinator.self) private var coordinator
    @State private var relay = HostKeyChallengeRelay()

    private var server: ServerProfile? { profiles.first { $0.id == windowID?.serverID } }

    var body: some View {
        content
            .frame(minWidth: 640, minHeight: 520)
            .ignoresSafeArea(.container, edges: .top)
            .background(UD.bg)
    }

    @ViewBuilder
    private var content: some View {
        if let server {
            let name = server.name.isEmpty ? server.host : server.name
            AppKitHost { PortForwardPage(server: server, context: context, coordinator: coordinator, relay: relay) }
                .id(server.id)
                .background { WorkspaceWindowChrome(serverName: ServerChromeTitle.portForwardWindowTitle(serverName: name, groupName: server.group)) }
                .hostKeySheet(relay)
                .task(id: windowID) {
                    // 打开窗口就建这条专用连接，拉起标了「连接时自动启动」的规则。
                    let rules = ForwardingRuleStore(context: context).rules(forServer: server.id)
                    coordinator.ensureSession(for: server, autostart: rules.filter(\.autostart).map(\.snapshot), relay: relay, modelContainer: context.container)
                }
        } else {
            AppKitHost {
                EmptyStateView(symbol: windowID == nil ? "clock" : "server.rack", title: windowID == nil ? String(localized: "正在恢复…") : String(localized: "主机已删除"))
            }
            .background { WorkspaceWindowChrome(serverName: String(localized: "端口转发")) }
        }
    }
}
