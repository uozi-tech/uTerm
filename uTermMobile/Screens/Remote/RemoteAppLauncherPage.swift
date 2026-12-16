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
                    row(app).onAppear { launcher.needIcon(app) }
                }
            }
            .listRowBackground(M.card)
        }
        .scrollContentBackground(.hidden)
        .background(M.canvas)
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
        if let app = launcher.launching { return Text("正在打开 \(app.name)…") }
        if let note = launcher.note { return Text(verbatim: note) }
        if launcher.results.isEmpty { return launcher.isLoading ? Text("正在读取 App…") : Text("没有匹配的 App") }
        return nil
    }

    private func row(_ app: RemoteDesktopApp) -> some View {
        Button { open(app) } label: {
            HStack(spacing: 12) {
                Group {
                    if let icon = launcher.icons[app.id] { icon.resizable().interpolation(.high) } else { Color.clear }
                }
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
                Text(verbatim: app.name).foregroundStyle(M.text).lineLimit(1)
                Spacer(minLength: 8)
                if launcher.launching == app {
                    ProgressView()
                } else if app.running {
                    Text("运行中").font(.footnote).foregroundStyle(M.text3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(launcher.launching != nil)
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
