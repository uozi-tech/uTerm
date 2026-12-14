import SwiftUI

/// 设置标签导航栈里的二级页。各分区的行用 `NavigationLink(value:)` 推它，
/// 目的地只在 `SettingsScreen` 的栈根上登记一次（`navigationDestination(for:)`）。
/// 改前是 `NavigationLink { 目的地 }`：根页每算一次 body 就把八个目的地各构造一遍
/// （网络诊断页的 init 还会新建一个诊断模型再丢掉），按值推只在真推进去时才建。
///
/// 二级页自己再往下推的（模型服务 › 编辑、分组 › 详情、网络诊断 › 历史）由那一页登记自己的路由类型，
/// 因为那几页也会挂在别的栈里（Agent 输入区的 sheet、主机页「我的 Mac」的诊断 sheet）。
enum SettingsRoute: Hashable, CaseIterable {
    case terminalPhrases
    case providers
    case connection
    case vpns
    case keys
    case groups
    case fingerprints
    case myDevices
    case remoteProviders
    case networkDiagnostics

    @ViewBuilder var destination: some View {
        switch self {
        case .terminalPhrases:    TerminalPhrasesScreen()
        case .providers:          ProvidersScreen()
        case .connection:         ConnectionSettingsScreen()
        case .vpns:               VPNsScreen()
        case .keys:               KeysScreen()
        case .groups:             GroupsScreen()
        case .fingerprints:       FingerprintsView()
        case .myDevices:          RemoteMyDevicesScreen()
        case .remoteProviders:    ProviderSettingsScreen()
        case .networkDiagnostics: RemoteNetworkDiagnosticsScreen()
        }
    }
}
