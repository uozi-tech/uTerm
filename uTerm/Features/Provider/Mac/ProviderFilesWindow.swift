import Observation
import SwiftUI
import UDesignKit

/// Provider 目标的文件窗口的身份：一个目标最多一个（同一个值再开会带出已有的那个）。
nonisolated struct ProviderFilesWindowID: Codable, Hashable, Sendable {
    /// `ProviderDirectory.Row.hostID`。
    let hostID: UUID
}

/// 一个目标的文件窗口：SFTP 窗口的那套浏览器（`FileBrowserModel` + `SFTPBrowserView`），文件走目标的文件通道。
///
/// 每次建连都经 `ProviderDirectory.openFiles` 新拿一个会话：通道断了浏览器自己重连（或失败页上一键重新连接），
/// 留在原来的目录。只读的目标（`view`）照样能浏览、下载，改动被拒时说明是只读。
@MainActor
@Observable
final class ProviderFilesWindowModel {
    let hostID: UUID
    let browser = FileBrowserModel()
    @ObservationIgnored private let directory: ProviderDirectory
    @ObservationIgnored private var started = false

    init(hostID: UUID, directory: ProviderDirectory) {
        self.hostID = hostID
        self.directory = directory
    }

    var row: ProviderDirectory.Row? { directory.row(hostID: hostID) }

    func start() async {
        guard !started else { return }
        started = true
        let directory = self.directory, hostID = self.hostID
        await browser.connect(name: "provider", readOnly: row?.target.isReadOnly ?? false) {
            try await directory.openFiles(hostID: hostID)
        }
    }

    func dispose() {
        browser.dispose()
    }
}

struct ProviderFilesWindowView: View {
    let windowID: ProviderFilesWindowID?

    @Environment(ProviderDirectory.self) private var directory
    @Environment(\.closeWindow) private var closeWindow
    @State private var model: ProviderFilesWindowModel?
    /// 目标叫什么：窗口开着时目标可能从目录里没了，标题照旧。
    @State private var name: String?
    @State private var readOnly = false

    var body: some View {
        RemoteFilesWindowFrame(title: title, badge: readOnly ? ProviderCopy.readOnly : nil, contentID: model != nil) {
            model.map { SFTPBrowserPage(model: $0.browser, externalOpen: nil, openWorkspace: nil, openTerminal: nil) } ?? NSView()
        }
        .task { await start() }
        .onDisappear { model?.dispose() }
    }

    private var title: String {
        guard let name else { return String(localized: "文件") }
        return String(localized: "\(name) 的文件")
    }

    private func start() async {
        guard let windowID else {
            closeWindow()
            return
        }
        guard model == nil else { return }
        let row = directory.row(hostID: windowID.hostID)
        name = row?.target.name
        readOnly = row?.target.isReadOnly ?? false
        // 能改目标上的东西：和屏幕、终端一样先验本机的主人。
        if let row, !(await directory.confirmOpening(row.target, for: .files)) {
            if !Task.isCancelled { closeWindow() }
            return
        }
        guard !Task.isCancelled, model == nil else { return }
        let model = ProviderFilesWindowModel(hostID: windowID.hostID, directory: directory)
        self.model = model
        await model.start()
    }
}
