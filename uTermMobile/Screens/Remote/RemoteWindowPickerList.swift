import SwiftUI

/// 窗口模式列表的状态：那台 Mac 上开着的窗口、装着的 App、搜索词。两处窗口模式页共用
///（Mac 面板里的 `MacWindowListPage`、远程桌面里的 `RemoteDesktopWindowPicker`）。
@MainActor @Observable
final class RemoteWindowPickerModel {
    @ObservationIgnored private let client: RemoteMacClient
    @ObservationIgnored private let offersApps: () -> Bool
    let launcher: RemoteAppLauncher
    private(set) var windows: [RemoteDesktopWindowSummary] = []
    /// 各 App 的图标；老 Mac 不发，这时只显示名字。
    private(set) var icons = RemoteDesktopWindowIcons()
    /// Mac 列不出窗口时给的原因，或请求本身失败的原因。
    private(set) var note: String?
    /// App 列不出来的原因；窗口照常能搜。
    private(set) var appsNote: String?
    /// 上一次点的 App 没打开、或打开了没有窗口的原因；改了搜索词就收起。
    private(set) var launchNote: String?
    private(set) var loading = true
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            launcher.query = query
            launchNote = nil
        }
    }

    /// - Parameter offersApps: 能不能在那台 Mac 上打开 App（老版本不认、只能看不能控制时不行，这时只搜窗口）。连上之后才问。
    init(client: RemoteMacClient, offersApps: @escaping () -> Bool) {
        self.client = client
        self.offersApps = offersApps
        launcher = RemoteAppLauncher(client: client)
    }

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var content: RemoteWindowWallContent {
        RemoteWindowWallContent(windows: windows, matched: launcher.results, query: query)
    }

    /// 要列的窗口，按 App 分组。
    var groups: [RemoteDesktopWindowGroup] { RemoteDesktopWindowGrouping.groups(content.windows) }

    /// 搜到的、没有窗口的 App（多半没启动）。没打字时不列，整份清单在「打开 App」那一页。
    var apps: [RemoteDesktopApp] { isSearching ? content.apps : [] }

    /// 什么都没列出来时说什么。
    enum Empty: Equatable { case loadingWindows, loadingApps, note(String), noWindows, noMatch, noMatchingWindow }

    var empty: Empty? {
        guard groups.isEmpty, apps.isEmpty else { return nil }
        if loading, windows.isEmpty { return .loadingWindows }
        if isSearching, launcher.isLoading { return .loadingApps }
        if windows.isEmpty, let note { return .note(note) }
        guard isSearching else { return .noWindows }
        // App 没列出来就别说「没有匹配」：要找的那个可能只是没读到。
        if let appsNote { return .note(appsNote) }
        return offersApps() ? .noMatch : .noMatchingWindow
    }

    func load() async {
        loading = true
        await client.connect()
        async let apps: Void = loadApps()
        do {
            show(try await client.desktopWindows())
        } catch {
            note = error.localizedDescription
        }
        loading = false
        await apps
    }

    func show(_ list: RemoteDesktopWindowList) {
        windows = list.windows
        note = list.message
        icons = RemoteDesktopWindowIcons(list)
    }

    private func loadApps() async {
        guard offersApps() else { return }
        await launcher.load()
        appsNote = launcher.note
    }

    /// 在 Mac 上打开一个 App，返回它的窗口；没有窗口可看时返回 nil，原因在 `launchNote`。
    func launch(_ app: RemoteDesktopApp, activate: Bool) async -> RemoteDesktopWindowSummary? {
        launchNote = nil
        let window = await launcher.launch(app, activate: activate)
        if window == nil { launchNote = launcher.note }
        return window
    }
}

/// 窗口模式的列表：搜索框一直在，不论有几个窗口、读没读出来。
///
/// 没打字时是 `header`（各页自己的几行）加按 App 分组的窗口；打了字只列结果：对得上的窗口在前，没有窗口的 App 在后，
/// 点一个就在 Mac 上打开它，窗口出来后只看它（和 Mac 主控端的窗口墙 `RemoteWindowWall` 一致）。
struct RemoteWindowPickerList<Header: View>: View {
    @Bindable var model: RemoteWindowPickerModel
    /// 正在看的窗口（打勾）；没有在看时为 nil。
    let selectedID: UInt32?
    let onPick: (UInt32) -> Void
    @ViewBuilder let header: Header

    @AppStorage(DefaultsKey.remoteDesktopWindowIndependentInput) private var independentInput = true
    @FocusState private var searchFocused: Bool
    @State private var launchTask: Task<Void, Never>?

    var body: some View {
        List {
            // 放在列表最上面：键盘弹着时底下的看不见。
            if let note = model.launchNote {
                Section { Text(verbatim: note).foregroundStyle(M.text3) }.listRowBackground(M.card)
            }
            if !model.isSearching { header }
            windowSections
            appSection
            if let empty = model.empty {
                Section { emptyRow(empty) }.listRowBackground(M.card)
            }
        }
        // 底色和卡片用 App 自己的颜色，不用系统默认的半透明材质：远程桌面里这个弹层盖在 Mac 的画面上，
        // 半透明时下面亮的画面透上来，深色模式下整块发灰、字看不清。
        .scrollContentBackground(.hidden)
        .background(M.canvas)
        .overlay { RemoteAppLaunchWaiting(launcher: model.launcher) }
        .searchable(text: $model.query, placement: .navigationBarDrawer(displayMode: .always), prompt: Text("搜索 App 或窗口"))
        .searchFocused($searchFocused)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .onSubmit(of: .search) { openFirst() }
        .refreshable { await model.load() }
        .task { await model.load() }
        // 等窗口的时候退出去 = 不换过去；App 照样在 Mac 上开着。
        .onDisappear { launchTask?.cancel() }
    }

    @ViewBuilder private var windowSections: some View {
        let groups = model.groups
        ForEach(groups) { group in
            Section {
                ForEach(group.windows, id: \.id) { window in
                    row(window)
                }
            } header: {
                HStack(spacing: 6) {
                    if let icon = model.icons[group.app] {
                        Image(uiImage: icon).resizable().interpolation(.high).frame(width: 18, height: 18).accessibilityHidden(true)
                    }
                    Text(verbatim: group.app)
                }
                .textCase(nil)
            } footer: {
                if let note = model.note, group.id == groups.last?.id { Text(verbatim: note) }
            }
            .listRowBackground(M.card)
        }
    }

    @ViewBuilder private var appSection: some View {
        let apps = model.apps
        if !apps.isEmpty {
            Section {
                ForEach(apps) { app in
                    RemoteAppRow(app: app, launcher: model.launcher, marksStopped: true) { launch(app) }
                }
            } header: {
                Text("打开 App").textCase(nil)
            }
            .listRowBackground(M.card)
        }
    }

    @ViewBuilder private func emptyRow(_ empty: RemoteWindowPickerModel.Empty) -> some View {
        Group {
            switch empty {
            case .loadingWindows: HStack { ProgressView(); Text("正在读取窗口…") }
            case .loadingApps: HStack { ProgressView(); Text("正在读取 App…") }
            case .note(let note): Text(verbatim: note)
            case .noWindows: Text("没有可单独查看的窗口")
            case .noMatch: Text("没有匹配「\(model.query)」的结果")
            case .noMatchingWindow: Text("没有匹配的窗口")
            }
        }
        .foregroundStyle(M.text3)
    }

    private func row(_ window: RemoteDesktopWindowSummary) -> some View {
        let selected = selectedID == window.id
        return Button { onPick(window.id) } label: {
            HStack(spacing: 10) {
                Text(verbatim: window.menuTitle).foregroundStyle(M.text).lineLimit(1)
                Spacer(minLength: 8)
                Text(verbatim: window.sizeText).font(.footnote).monospacedDigit().foregroundStyle(M.text3)
                if selected { RemoteWindowCheckmark() }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// 键盘上的「搜索」：直接打开第一条结果。
    private func openFirst() {
        guard model.isSearching else { return }
        if let window = model.groups.first?.windows.first {
            onPick(window.id)
        } else if let app = model.apps.first {
            launch(app)
        }
    }

    private func launch(_ app: RemoteDesktopApp) {
        guard model.launcher.launching == nil else { return }
        // 只收键盘，搜索词留着：没打开时原因和结果都还在。
        searchFocused = false
        launchTask = Task {
            guard let window = await model.launch(app, activate: !independentInput), !Task.isCancelled else { return }
            onPick(window.id)
        }
    }
}
