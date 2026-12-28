import SwiftUI

/// 窗口模式里的「打开 App」页：搜那台 Mac 上装着的 App，点一个就在 Mac 上打开，窗口出来后只看它。
/// 从两处窗口模式页点进来（`RemoteDesktopWindowPicker`、`MacWindowListPage`）。
struct RemoteAppLauncherPage: View {
    let onOpen: (UInt32) -> Void

    @State private var launcher: RemoteAppLauncher
    @State private var searching = true
    @State private var launchTask: Task<Void, Never>?
    @AppStorage(DefaultsKey.remoteDesktopWindowIndependentInput) private var independentInput = true

    init(client: RemoteMacClient, onOpen: @escaping (UInt32) -> Void) {
        self.init(launcher: RemoteAppLauncher(client: client), onOpen: onOpen)
    }

    init(launcher: RemoteAppLauncher, onOpen: @escaping (UInt32) -> Void) {
        self.onOpen = onOpen
        _launcher = State(initialValue: launcher)
    }

    var body: some View {
        List {
            // 放在列表最上面：键盘弹着时底下的看不见。
            if let status {
                Section { status.foregroundStyle(M.text3) }.listRowBackground(M.card)
            }
            Section {
                ForEach(launcher.results) { app in
                    RemoteAppRow(app: app, launcher: launcher) { open(app) }
                }
            }
            .listRowBackground(M.card)
        }
        .scrollContentBackground(.hidden)
        .background(M.canvas)
        .overlay { RemoteAppLaunchWaiting(launcher: launcher) }
        .navigationTitle("打开 App")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $launcher.query, isPresented: $searching,
                    placement: .navigationBarDrawer(displayMode: .always), prompt: Text("搜索 App"))
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .onSubmit(of: .search) { if let first = launcher.results.first { open(first) } }
        .task { await launcher.load() }
        // 等窗口的时候退出去 = 不换过去；App 照样在 Mac 上开着。
        .onDisappear { launchTask?.cancel() }
    }

    private var status: Text? {
        if let note = launcher.note { return Text(verbatim: note) }
        if launcher.results.isEmpty { return launcher.isLoading ? Text("正在读取 App…") : Text("没有匹配的 App") }
        return nil
    }

    private func open(_ app: RemoteDesktopApp) {
        guard launcher.launching == nil else { return }
        searching = false
        launchTask = Task {
            guard let window = await launcher.launch(app, activate: !independentInput), !Task.isCancelled else { return }
            onOpen(window.id)
        }
    }
}

/// 一个 App：图标、名字、在不在跑。露出来才要图标。「打开 App」页和窗口列表的搜索结果共用。
struct RemoteAppRow: View {
    let app: RemoteDesktopApp
    let launcher: RemoteAppLauncher
    /// 没在跑的也写明「未运行」：和窗口混在一起列时，要一眼看出点了是去打开它。
    var marksStopped = false
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                Group {
                    if let icon = launcher.icons[app.id] { Image(uiImage: icon).resizable().interpolation(.high) } else { Color.clear }
                }
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
                Text(verbatim: app.name).foregroundStyle(M.text).lineLimit(1)
                Spacer(minLength: 8)
                if app.running {
                    Text("运行中").font(.footnote).foregroundStyle(M.text3).fixedSize()
                } else if marksStopped {
                    Text("未运行").font(.footnote).foregroundStyle(M.text3).fixedSize()
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onAppear { launcher.needIcon(app) }
    }
}

/// 等 Mac 把窗口拿出来（快的不到一秒，大 App 十几秒）：整页盖住列表。只把列表变灰、在行尾转个小圈看着像卡死了，
/// 滚到下面点的时候连顶上那句说明都看不见。没有在打开的就什么都不画。
struct RemoteAppLaunchWaiting: View {
    let launcher: RemoteAppLauncher

    var body: some View {
        if let app = launcher.launching {
            VStack(spacing: 16) {
                if let icon = launcher.icons[app.id] {
                    Image(uiImage: icon).resizable().interpolation(.high).frame(width: 64, height: 64).accessibilityHidden(true)
                }
                ProgressView().controlSize(.large)
                Text("正在打开 \(app.name)…").foregroundStyle(M.text).multilineTextAlignment(.center)
                Button("取消") { launcher.cancelLaunch() }
                    .buttonStyle(.bordered).tint(M.text)
                    .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // 底色铺到键盘下面：键盘收起的那一下，不让底下的列表露出来。
            .background { M.canvas.ignoresSafeArea() }
        }
    }
}
