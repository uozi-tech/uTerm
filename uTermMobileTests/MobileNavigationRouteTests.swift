import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 按值推的导航（`NavigationLink(value:)` + `navigationDestination(for:)`）：每个路由在**真的那一页**
/// 的栈里推进去，都落到对应的页面上。
///
/// 目的地登记漏了或放错地方（懒加载容器里、别的栈里）时，SwiftUI 只在控制台打一行警告、推一个空页
/// 或什么都不推——编译器和别的用例都看不出来，所以这里逐个路由把栈开到那一页，读导航控制器的层数与顶层标题。
@MainActor
final class MobileNavigationRouteTests: XCTestCase {
    override func tearDown() async throws {
        MobileProbeWindow.closeAll()
        try await super.tearDown()
    }

    // MARK: - 夹具

    /// 把根视图之外再包一层栈的页（二级页自己登记目的地）开到 `path`。
    private struct RouteHost<Root: View>: View {
        @State var path: NavigationPath
        @ViewBuilder var root: Root
        var body: some View { NavigationStack(path: $path) { root } }
    }

    private func navigationController(in vc: UIViewController?) -> UINavigationController? {
        guard let vc else { return nil }
        if let nav = vc as? UINavigationController { return nav }
        for child in vc.children {
            if let found = navigationController(in: child) { return found }
        }
        return navigationController(in: vc.presentedViewController)
    }

    /// 挂上 `view`，等导航栈推到 `depth` 层，返回那时的导航控制器。
    private func mountAndWait<V: View>(_ view: V, depth: Int, file: StaticString = #filePath,
                                       line: UInt = #line) async throws -> UINavigationController {
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760), placement: .offScreen,
                                                 rootView: view)
        var nav: UINavigationController?
        for _ in 0..<40 {
            nav = navigationController(in: window.rootViewController)
            if let nav, nav.viewControllers.count >= depth, nav.topViewController?.navigationItem.title != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let found = try XCTUnwrap(nav, "没找到导航控制器", file: file, line: line)
        XCTAssertEqual(found.viewControllers.count, depth, "栈没推到预期的层数", file: file, line: line)
        return found
    }

    private func title(_ nav: UINavigationController) -> String? { nav.topViewController?.navigationItem.title }

    private func container() throws -> ModelContainer {
        let c = try MobileFixtures.modelContainer(seed: .smoke)
        c.mainContext.insert(AIProvider(name: "DeepSeek", kind: .openai, baseURL: "https://api.deepseek.com",
                                        model: "", sortOrder: 0))
        try c.mainContext.save()
        return c
    }

    private func settings(_ path: NavigationPath, _ c: ModelContainer) -> some View {
        SettingsScreen(path: path)
            .environment(MobileStore())
            .environment(CloudKitSyncMonitor())
            .environment(LANSyncCoordinator(role: .receiver, preferences: SharedPreferencesSync(),
                                            dataStore: LANSyncDataStore(container: c)))
            .environment(RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())))
            .environment(RemoteDeviceGroupService(makeModel: { _ in nil }, makeFastChannel: { _, _ in nil }))
            .environment(ProviderDirectory())
            .modelContainer(c)
    }

    // MARK: - 设置栈

    /// 每个 `SettingsRoute` 推进去的页的标题。新加路由忘了在这里写，`allCases` 会让用例红。
    private func expectedTitle(_ route: SettingsRoute) -> String {
        switch route {
        case .terminalPhrases:    String(localized: "键盘条短语")
        case .providers:          String(localized: "模型服务")
        case .connection:         String(localized: "settings.connection", defaultValue: "连接")
        case .vpns:               "VPN"
        case .keys:               String(localized: "SSH 密钥")
        case .groups:             String(localized: "分组")
        case .fingerprints:       String(localized: "已知主机指纹")
        case .myDevices:          String(localized: "我的设备")
        case .remoteProviders:    "Provider"
        case .networkDiagnostics: String(localized: "网络诊断")
        }
    }

    func testEverySettingsRoutePushesItsScreen() async throws {
        let c = try container()
        for route in SettingsRoute.allCases {
            let nav = try await mountAndWait(settings(NavigationPath([route]), c), depth: 2)
            XCTAssertEqual(title(nav), expectedTitle(route), "\(route)")
            MobileProbeWindow.closeAll()
        }
    }

    /// 二级页自己登记的路由，挂在设置栈里也认得（登记不在栈根、在被推进来的那一页上）。
    func testSecondLevelRoutesResolveInsideTheSettingsStack() async throws {
        let c = try container()
        let provider = try XCTUnwrap(try c.mainContext.fetch(FetchDescriptor<AIProvider>()).first)
        let group = try XCTUnwrap(try c.mainContext.fetch(FetchDescriptor<ServerGroup>()).first)

        var path = NavigationPath()
        path.append(SettingsRoute.providers)
        path.append(ProvidersRoute.edit(provider))
        var nav = try await mountAndWait(settings(path, c), depth: 3)
        XCTAssertEqual(title(nav), provider.name)
        MobileProbeWindow.closeAll()

        path = NavigationPath()
        path.append(SettingsRoute.groups)
        path.append(GroupsRoute.detail(group))
        nav = try await mountAndWait(settings(path, c), depth: 3)
        XCTAssertEqual(title(nav), group.name)
        MobileProbeWindow.closeAll()

        for (route, expected) in [(NetworkDiagnosticsRoute.connectHistory, String(localized: "最近的连接")),
                                  (.pathHistory, String(localized: "历史记录"))] {
            path = NavigationPath()
            path.append(SettingsRoute.networkDiagnostics)
            path.append(route)
            nav = try await mountAndWait(settings(path, c), depth: 3)
            XCTAssertEqual(title(nav), expected, "\(route)")
            MobileProbeWindow.closeAll()
        }
    }

    // MARK: - 别的栈

    /// 模型服务页以 sheet 打开时自带一层栈（Agent 输入区「管理模型服务…」），编辑页照样推得进去。
    func testProvidersScreenRegistersEditInItsOwnSheetStack() async throws {
        let c = try container()
        let provider = try XCTUnwrap(try c.mainContext.fetch(FetchDescriptor<AIProvider>()).first)
        let nav = try await mountAndWait(
            RouteHost(path: NavigationPath([ProvidersRoute.edit(provider)])) { ProvidersScreen() }.modelContainer(c),
            depth: 2)
        XCTAssertEqual(title(nav), provider.name)
    }

    /// 网络诊断页挂在「我的 Mac」诊断 sheet 自己的栈里时，两页历史也推得进去。
    func testDiagnosticsRoutesResolveInItsOwnStack() async throws {
        let directory = RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let nav = try await mountAndWait(
            RouteHost(path: NavigationPath([NetworkDiagnosticsRoute.pathHistory])) { RemoteNetworkDiagnosticsScreen() }
                .environment(directory),
            depth: 2)
        XCTAssertEqual(title(nav), String(localized: "历史记录"))
    }

    func testCommandRoutePushesDetail() async throws {
        let c = try container()
        let cmd = try XCTUnwrap(try c.mainContext.fetch(FetchDescriptor<QuickCommand>()).first)
        let nav = try await mountAndWait(
            CommandsScreen(path: NavigationPath([CommandsRoute.detail(cmd)])).environment(MobileStore()).modelContainer(c),
            depth: 2)
        XCTAssertEqual(title(nav), cmd.name)
    }

    /// 添加链接（确认之后）：首页一建出来就弹出 Provider 的管理页，并消费掉这次请求。
    func testProviderLinkPresentsManagePageOnHome() async throws {
        defer { MobileProbeWindow.closeAll() }
        let store = MobileStore()
        store.openProviderLink(try XCTUnwrap(ProviderEndpoint("https://example.com")))
        // 管理页一出现就开始添加：换成不出网的传输，免得测试真去连那个地址。
        let directory = ProviderDirectory(transport: OfflineProviderTransport())
        let (window, host) = MobileProbeWindow.make(
            placement: .visibleOnScreen,
            rootView: HomeScreen().environment(store).environment(directory)
                .modelContainer(try MobileFixtures.modelContainer(seed: .smoke)))
        _ = window
        var sheet: UIViewController?
        for _ in 0..<50 where sheet == nil {
            try await Task.sleep(for: .milliseconds(100))
            sheet = host.presentedViewController
        }
        XCTAssertNotNil(sheet, "管理页没有弹出来")
        XCTAssertNil(store.providerLink)
        host.dismiss(animated: false)
    }

    /// 文件操作单整栈隐藏导航栏（自绘页头），导航项的标题仍在。没登记目的地时 SwiftUI 会推一个没标题的占位页，
    /// 所以只数层数不够，要核标题。
    func testFileActionRoutesPushInsideTheSheetStack() async throws {
        let entry = RemoteEntry(name: "notes.txt", posixPermissions: 0o100644, size: 3, modifiedAt: nil)
        for (route, expected) in [(FileActionRoute.permissions, String(localized: "权限", comment: "文件权限")),
                                  (.info, String(localized: "简介", comment: "文件简介"))] {
            let sheet = FileActionSheet(entry: entry, fullPath: "/tmp/notes.txt",
                                        onEnter: {}, onCopyPath: {}, onRename: {}, onDownload: {},
                                        onChmod: { _ in }, onDelete: {}, path: [route])
            let nav = try await mountAndWait(sheet, depth: 2)
            XCTAssertEqual(title(nav), expected, "\(route)")
            MobileProbeWindow.closeAll()
        }
    }
}

private struct OfflineProviderTransport: ProviderHTTPTransport {
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse { throw URLError(.notConnectedToInternet) }
}
