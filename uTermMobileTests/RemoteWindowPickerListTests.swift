import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 窗口模式的列表：搜索框一直在；打了字还能找到那台 Mac 上没启动的 App（2026-12-26 user 定）。图挂成附件给人眼验收。
@MainActor
final class RemoteWindowPickerListTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    private let calculator = RemoteDesktopApp(id: "/a/Calculator.app", name: "计算器", aliases: ["Calculator"])
    private let notes = RemoteDesktopApp(id: "/a/Notes.app", name: "备忘录", aliases: ["Notes"], running: true)
    private let wechat = RemoteDesktopApp(id: "/a/WeChat.app", name: "微信", aliases: ["WeChat"], running: true)
    private let longName = RemoteDesktopApp(id: "/a/Long.app", name: "Calibration Assistant for Professional Displays and Projectors")
    private let chat = RemoteDesktopWindowSummary(id: 1, app: "微信", title: "聊天", width: 800, height: 600)
    private let source = RemoteDesktopWindowSummary(id: 2, app: "Xcode", title: "calc.swift", width: 1400, height: 900)

    // MARK: - 列什么

    func testBlankQueryListsOnlyWindows() {
        let model = makeModel(windows: [chat, source])
        XCTAssertEqual(windowIDs(model), [1, 2])
        XCTAssertEqual(model.apps, [], "没打字时不混进 App，整份清单在「打开 App」页")
        model.query = "  "
        XCTAssertFalse(model.isSearching)
        XCTAssertEqual(model.apps, [])
    }

    func testQueryFindsWindowsAndAppsThatAreNotRunning() {
        let model = makeModel(windows: [chat, source])
        model.query = "calc"
        XCTAssertEqual(windowIDs(model), [2])
        XCTAssertEqual(model.apps, [calculator])
        XCTAssertNil(model.empty)
        model.query = "jsq"
        XCTAssertEqual(model.apps, [calculator], "中文名按拼音也找得到")
        model.query = "wx"
        XCTAssertEqual(windowIDs(model), [1], "窗口跟着 App 的拼音、别名走")
        XCTAssertEqual(model.apps, [], "已经有窗口的不再单列")
    }

    func testFindsAppsWhenNoWindowIsOpen() {
        let model = makeModel(windows: [])
        model.query = "calc"
        XCTAssertEqual(model.apps, [calculator])
        XCTAssertNil(model.empty)
    }

    // MARK: - 列不出来时

    /// 老版本的 Mac、只能看不能控制：不去要 App 列表，窗口照常能搜。
    func testMacWithoutAppSupportStillSearchesWindows() async {
        let model = RemoteWindowPickerModel(client: unreachableClient(), offersApps: { false })
        await model.load()
        model.show(RemoteDesktopWindowList(requestID: UUID(), windows: [chat, source]))
        XCTAssertNil(model.appsNote, "没去要，也就没有报错")
        model.query = "xcode"
        XCTAssertEqual(windowIDs(model), [2])
        model.query = "计算器"
        XCTAssertEqual(model.empty, .noMatchingWindow)
    }

    func testFailuresExplainThemselves() async {
        let model = RemoteWindowPickerModel(client: unreachableClient(), offersApps: { true })
        XCTAssertEqual(model.empty, .loadingWindows)
        await model.load()
        guard case .note = model.empty else { return XCTFail("连不上要说原因：\(String(describing: model.empty))") }
        model.show(RemoteDesktopWindowList(requestID: UUID(), windows: [chat]))
        model.query = "计算器"
        guard case .note = model.empty else { return XCTFail("App 没读到时不能说没有匹配：\(String(describing: model.empty))") }
    }

    func testFailedLaunchKeepsReasonUntilQueryChanges() async {
        let model = makeModel(windows: [chat])
        model.query = "calc"
        let window = await model.launch(calculator, activate: false)
        XCTAssertNil(window)
        XCTAssertNotNil(model.launchNote)
        XCTAssertEqual(model.apps, [calculator], "结果还在，可以再点")
        model.query = "没有这个"
        XCTAssertNil(model.launchNote)
        XCTAssertEqual(model.empty, .noMatch, "上一次打开失败的原因不混进新的搜索")
    }

    // MARK: - 界面

    func testSearchFieldIsAlwaysThere() async throws {
        for (name, windows) in [("none", []), ("one", [chat])] {
            let model = makeModel(windows: windows)
            let field = try await present(model, .light)
            XCTAssertNotNil(field, "\(name)：没有搜索框")
            attach("picker-\(name)")
        }
    }

    func testResultsInLight() async throws { try await checkResults(.light, "light") }
    func testResultsInDark() async throws { try await checkResults(.dark, "dark") }
    func testResultsInNarrowWidth() async throws { try await checkResults(.light, "narrow", width: 320) }

    private func checkResults(_ style: UIUserInterfaceStyle, _ name: String, width: CGFloat? = nil) async throws {
        let model = makeModel(windows: [chat, source])
        let presented = try await present(model, style, width: width)
        let field = try XCTUnwrap(presented, "没有搜索框")
        field.becomeFirstResponder()
        field.insertText("cal")
        for _ in 0..<40 where model.query != "cal" { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(Set(model.apps), [calculator, longName])
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(field.isFirstResponder, "结果换了，键盘不能掉")
        attach("picker-results-\(name)")
    }

    // MARK: - 夹具

    private func makeModel(windows: [RemoteDesktopWindowSummary]) -> RemoteWindowPickerModel {
        let model = RemoteWindowPickerModel(client: unreachableClient(), offersApps: { true })
        model.show(RemoteDesktopWindowList(requestID: UUID(), windows: windows))
        model.launcher.show(RemoteDesktopAppList(requestID: UUID(), apps: [calculator, notes, wechat, longName]))
        return model
    }

    private func unreachableClient() -> RemoteMacClient {
        RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                        identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
    }

    private func windowIDs(_ model: RemoteWindowPickerModel) -> [UInt32] { model.groups.flatMap(\.windows).map(\.id) }

    private func present(_ model: RemoteWindowPickerModel, _ style: UIUserInterfaceStyle, width: CGFloat? = nil) async throws -> UITextField? {
        window?.isHidden = true
        let client = unreachableClient()
        let root = NavigationStack { MacWindowListPage(model: model, client: client) { _ in } }
            .environment(\.mAccent, M.accentInk)
            .tint(M.accentInk)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        if let width { window.frame.size.width = width }
        window.overrideUserInterfaceStyle = style
        window.rootViewController = UIHostingController(rootView: root)
        window.windowLevel = .alert + 1
        window.makeKeyAndVisible()
        self.window = window
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(150))
            if let field = window.firstTextField, field.window != nil, !field.bounds.isEmpty {
                try await Task.sleep(for: .milliseconds(500))
                return field
            }
        }
        return nil
    }

    private func attach(_ name: String) {
        guard let window else { return }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private extension UIView {
    var firstTextField: UITextField? {
        (self as? UITextField) ?? subviews.lazy.compactMap(\.firstTextField).first
    }
}
