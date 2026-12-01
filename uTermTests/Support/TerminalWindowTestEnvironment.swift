import SwiftData
import SwiftUI
@testable import uTerm

extension View {
    /// 终端窗口（`TerminalWindowView` / `LocalShellWindowView`）挂起来要的环境：注册表、端口转发、一个只在内存里、
    /// 不连 iCloud 的主机库（`@Query` 读它）。
    @MainActor
    func terminalWindowTestEnvironment(registry: TerminalSessionRegistry = TerminalSessionRegistry(),
                                       container injected: ModelContainer? = nil) -> some View {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        // swiftlint:disable:next force_try
        let container = try! injected ?? ModelContainer(for: Schema(ModelRegistry.types), configurations: config)
        // 配对的 Mac 的名单只在内存里（不读真身份、不开始局域网浏览）。
        let macs = RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()),
                                      adoptsRelayAsDefault: false)
        return environment(registry)
            .environment(ForwardingCoordinator())
            .environment(macs)
            .modelContainer(container)
    }
}
