import Foundation
import Observation
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 窗口模式里「打开 App」的状态：那台 Mac 上装着的 App、搜索、选中项、图标、正在打开哪个。
/// Mac 主控端的面板与 iOS 的页面共用，两端只画。
@MainActor @Observable
final class RemoteAppLauncher {
    @ObservationIgnored private let client: RemoteMacClient
    @ObservationIgnored private var search = RemoteAppSearch([])
    /// 出现在屏幕上、还没去要图标的；攒一小会儿一起要。
    @ObservationIgnored private var wantedIcons: [String] = []
    /// 要过的（不管要没要到），不重复要。
    @ObservationIgnored private var askedIcons: Set<String> = []
    @ObservationIgnored private var iconTask: Task<Void, Never>?

    private(set) var results: [RemoteDesktopApp] = []
    private(set) var icons: [String: Image] = [:]
    private(set) var isLoading = false
    /// 列不出来、打不开的原因。
    private(set) var note: String?
    /// 正在打开的那个；这期间不接第二个，界面换成等待的样子。
    private(set) var launching: RemoteDesktopApp?
    /// 此刻这次打开的记号：取消之后迟到的结果对不上号，不作数。
    @ObservationIgnored private var launchID: UUID?
    /// 键盘选中的那一行。
    var selectedID: String?
    var query = "" {
        didSet { if query != oldValue { refresh() } }
    }

    init(client: RemoteMacClient) { self.client = client }

    var selected: RemoteDesktopApp? { results.first { $0.id == selectedID } }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            show(try await client.desktopApps())
        } catch {
            note = error.localizedDescription
        }
    }

    func show(_ list: RemoteDesktopAppList) {
        search = RemoteAppSearch(list.apps)
        note = list.message
        refresh()
    }

    /// 上下移动选中项，到头停住。
    func move(by delta: Int) {
        guard !results.isEmpty else { return }
        let current = results.firstIndex { $0.id == selectedID } ?? (delta > 0 ? -1 : results.count)
        selectedID = results[min(max(current + delta, 0), results.count - 1)].id
    }

    /// 某一行露出来了：要它的图标。
    func needIcon(_ app: RemoteDesktopApp) {
        guard askedIcons.insert(app.id).inserted else { return }
        wantedIcons.append(app.id)
        guard iconTask == nil else { return }
        iconTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(40))
            await self?.fetchIcons()
        }
    }

    /// 打开一个 App，返回它的窗口。没打开、打开了但没有窗口返回 nil，原因在 `note` 里；等的时候取消了也返回 nil。
    ///
    /// `activate`：要不要让它成为 Mac 的当前 App（见 `RemoteDesktopAppLaunchRequest.activate`）。
    func launch(_ app: RemoteDesktopApp, activate: Bool) async -> RemoteDesktopWindowSummary? {
        guard launching == nil else { return nil }
        let id = UUID()
        launchID = id
        launching = app
        note = nil
        do {
            let result = try await client.launchDesktopApp(app.id, activate: activate)
            guard launchID == id else { return nil }
            cancelLaunch()
            if let window = result.window { return window }
            note = result.message ?? String(localized: "\(app.name) 已打开，但没有显示窗口。可切换到整个屏幕查看。")
        } catch {
            guard launchID == id else { return nil }
            cancelLaunch()
            note = error.localizedDescription
        }
        return nil
    }

    /// 不等了，回到列表。App 照样在那台 Mac 上开着，只是不换过去。
    func cancelLaunch() {
        launchID = nil
        launching = nil
    }

    private func refresh() {
        results = search.results(query)
        selectedID = results.first?.id
    }

    private func fetchIcons() async {
        defer { iconTask = nil }
        while !wantedIcons.isEmpty {
            // 后露出来的先要：滚得快时先补眼前这一屏。
            let batch = Array(wantedIcons.suffix(RemoteDesktopAppsRequest.iconBatch))
            wantedIcons.removeLast(batch.count)
            guard let data = try? await client.desktopAppIcons(batch) else {
                // 断线了：放回去，下次露出来再要。
                askedIcons.subtract(batch + wantedIcons)
                wantedIcons = []
                return
            }
            for (id, png) in data { icons[id] = Image(remotePNG: png) }
        }
    }
}

extension Image {
    /// 那台 Mac 送来的图标（PNG）；解不开返回 nil。
    init?(remotePNG data: Data) {
        #if canImport(UIKit)
        guard let image = UIImage(data: data) else { return nil }
        self.init(uiImage: image)
        #elseif canImport(AppKit)
        guard let image = NSImage(data: data) else { return nil }
        self.init(nsImage: image)
        #endif
    }
}
