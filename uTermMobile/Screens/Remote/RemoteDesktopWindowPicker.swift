import SwiftUI

/// 远程桌面里的「窗口模式」：选只看哪一个窗口。打开时向 Mac 要一次窗口列表，下拉再要一次。
///
/// 选中后会话按那个窗口重开流（`RemoteDesktopSession.switchWindow`）：画面只有这一个窗口，Mac 会先把它提到最前。
struct RemoteDesktopWindowPicker: View {
    let session: RemoteDesktopSession
    /// 画布此刻的点尺寸：开着「调成这里的大小」时请 Mac 把窗口调成这么大。
    let canvasSize: CGSize
    @Environment(\.dismiss) private var dismiss
    @AppStorage(DefaultsKey.remoteDesktopFitWindow) private var fitsWindow = true
    @AppStorage(DefaultsKey.remoteDesktopWindowTextScale) private var textScale = RemoteDesktopWindowFit.defaultTextScale
    @Environment(\.displayScale) private var displayScale
    @AppStorage(DefaultsKey.remoteDesktopWindowKeepFront) private var keepsFront = false
    @AppStorage(DefaultsKey.remoteDesktopWindowIndependentInput) private var independentInput = true
    @State private var windows: [RemoteDesktopWindowSummary] = []
    /// Mac 列不出来时给的原因，或请求本身失败的原因。
    @State private var note: String?
    @State private var loading = true
    @State private var query = ""
    @State private var icons = RemoteDesktopWindowIcons()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { choose(nil) } label: {
                        HStack {
                            // 颜色写明：按钮里的 `.primary` 取的是强调色，整列都成了蓝字。
                            Text("整个屏幕").foregroundStyle(M.text)
                            Spacer(minLength: 12)
                            if session.windowID == nil { RemoteWindowCheckmark() }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(session.windowID == nil ? .isSelected : [])
                    NavigationLink {
                        RemoteWindowOptionsPage(supportsFront: session.supportsWindowFront,
                                                supportsInput: session.supportsWindowInput,
                                                // 正看着一个窗口时改这几项：马上按新的重调。
                                                onFitChange: refit)
                    } label: {
                        Text("窗口选项").foregroundStyle(M.text)
                    }
                    if session.supportsApps {
                        NavigationLink {
                            RemoteAppLauncherPage(client: session.client) { choose($0) }
                        } label: {
                            Text("打开 App").foregroundStyle(M.text)
                        }
                    }
                }
                .listRowBackground(M.card)
                RemoteWindowGroupSections(windows: windows, query: query, selectedID: session.windowID,
                                          loading: loading, note: note, icons: icons) { choose($0) }
            }
            // 底色和卡片用 App 自己的颜色，不用系统默认的半透明材质：这个弹层盖在 Mac 的画面上，
            // 半透明时下面亮的画面透上来，深色模式下整块发灰、字看不清。
            .scrollContentBackground(.hidden)
            .background(M.canvas)
            .navigationTitle("窗口模式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // iOS 26 把它画成玻璃胶囊：字用正文色，不染强调色（蓝字落在深灰玻璃上发闷）。
                    Button("取消") { dismiss() }.tint(M.text)
                }
            }
            .remoteWindowSearch($query, enabled: RemoteDesktopWindowGrouping.needsSearch(windows))
            .refreshable { await load() }
            .task { await load() }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(M.canvas)
    }

    private var fit: CGSize? {
        fitsWindow ? RemoteDesktopWindowFit.size(canvas: canvasSize, textScale: textScale, displayScale: displayScale) : nil
    }

    private func choose(_ id: UInt32?) {
        dismiss()
        let fit = fit, front = keepsFront, independent = independentInput
        Task { await session.switchWindow(to: id, fit: fit, keepFront: front, independentInput: independent) }
    }

    private func refit() {
        guard let id = session.windowID else { return }
        let fit = fit, front = keepsFront, independent = independentInput
        Task { await session.switchWindow(to: id, fit: fit, keepFront: front, independentInput: independent) }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let list = try await session.client.desktopWindows()
            windows = list.windows
            note = list.message
            icons = RemoteDesktopWindowIcons(list)
        } catch {
            note = error.localizedDescription
        }
    }
}

/// 选中的那一行右侧的勾。
struct RemoteWindowCheckmark: View {
    @Environment(\.mAccent) private var accent

    var body: some View {
        Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(accent)
    }
}

/// 窗口列表：按 App 分组，App 名作组标题。两处窗口模式页共用
///（Mac 面板里的 `MacWindowListPage`、远程桌面里的 `RemoteDesktopWindowPicker`）。
struct RemoteWindowGroupSections: View {
    let windows: [RemoteDesktopWindowSummary]
    let query: String
    /// 正在看的窗口（打勾）；没有在看时为 nil。
    let selectedID: UInt32?
    let loading: Bool
    /// Mac 列不出来时给的原因，或请求本身失败的原因。
    let note: String?
    /// 各 App 的图标；老 Mac 不发，这时只显示名字。
    var icons = RemoteDesktopWindowIcons()
    let onPick: (UInt32) -> Void

    var body: some View {
        let groups = RemoteDesktopWindowGrouping.groups(windows, matching: query)
        if groups.isEmpty {
            Section {
                if loading, windows.isEmpty {
                    HStack {
                        ProgressView()
                        Text("正在读取窗口…").foregroundStyle(M.text3)
                    }
                } else if let note, windows.isEmpty {
                    Text(verbatim: note).foregroundStyle(M.text3)
                } else if windows.isEmpty {
                    Text("没有可单独查看的窗口").foregroundStyle(M.text3)
                } else {
                    Text("没有匹配的窗口").foregroundStyle(M.text3)
                }
            }
            .listRowBackground(M.card)
        } else {
            ForEach(groups) { group in
                Section {
                    ForEach(group.windows, id: \.id) { window in
                        row(window)
                    }
                } header: {
                    HStack(spacing: 6) {
                        RemoteDesktopWindowIconView(image: icons[group.app])
                        Text(verbatim: group.app)
                    }
                    .textCase(nil)
                } footer: {
                    if let note, group.id == groups.last?.id { Text(verbatim: note) }
                }
                .listRowBackground(M.card)
            }
        }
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
}

private struct RemoteWindowSearch: ViewModifier {
    @Binding var query: String
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                               prompt: Text("搜索 App 或窗口"))
        } else {
            content
        }
    }
}

extension View {
    /// 窗口多的时候才给搜索框（`RemoteDesktopWindowGrouping.needsSearch`）。
    func remoteWindowSearch(_ query: Binding<String>, enabled: Bool) -> some View {
        modifier(RemoteWindowSearch(query: query, enabled: enabled))
    }
}

/// 窗口模式的选项页（适应屏幕大小、文字大小、保持在最前、独立键鼠、触摸屏模式），从两处窗口模式页点「窗口选项」进来。
/// 设置都是 `@AppStorage`，两处读写同一份。
struct RemoteWindowOptionsPage: View {
    /// Mac 认不认「保持在最前」「独立键鼠」（老版本不认就不给这两项）。
    let supportsFront: Bool
    let supportsInput: Bool
    /// 影响正看着的那个窗口的几项改了（触摸屏模式只管手势，不算）。
    var onFitChange: () -> Void = {}

    @AppStorage(DefaultsKey.remoteDesktopFitWindow) private var fitsWindow = true
    @AppStorage(DefaultsKey.remoteDesktopWindowTextScale) private var textScale = RemoteDesktopWindowFit.defaultTextScale
    @AppStorage(DefaultsKey.remoteDesktopWindowTouchMode) private var touchMode = false
    @AppStorage(DefaultsKey.remoteDesktopWindowKeepFront) private var keepsFront = false
    @AppStorage(DefaultsKey.remoteDesktopWindowIndependentInput) private var independentInput = true

    var body: some View {
        List {
            Section {
                option("适应屏幕大小", "结束后恢复原尺寸", isOn: $fitsWindow)
                if fitsWindow {
                    // 字越大，窗口调得越小（排得下的内容越少），整个画面放大铺满这里。
                    RemoteWindowTextScalePicker(selection: $textScale)
                }
            }
            .listRowBackground(M.card)
            Section {
                if supportsFront {
                    option("保持在最前", "会打断 Mac 前的使用者", isOn: $keepsFront)
                }
                if supportsInput {
                    option("独立键鼠", "不移动 Mac 的指针", isOn: $independentInput)
                }
                option("触摸屏模式", "直接点按，按住可悬停", isOn: $touchMode)
            }
            .listRowBackground(M.card)
        }
        .scrollContentBackground(.hidden)
        .background(M.canvas)
        .navigationTitle("窗口选项")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: fitsWindow) { _, _ in onFitChange() }
        .onChange(of: textScale) { _, _ in onFitChange() }
        .onChange(of: keepsFront) { _, _ in onFitChange() }
        .onChange(of: independentInput) { _, _ in onFitChange() }
    }

    private func option(_ title: LocalizedStringKey, _ detail: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(M.text)
                Text(detail).font(.footnote).foregroundStyle(M.text3)
            }
        }
        .tint(M.accent)
    }
}

/// 「文字大小」那一行，两处窗口模式的选项页共用。「最清晰」见 `RemoteDesktopWindowFit.sharpest`。
struct RemoteWindowTextScalePicker: View {
    @Binding var selection: Double

    var body: some View {
        Picker("文字大小", selection: $selection) {
            Text("最清晰").tag(RemoteDesktopWindowFit.sharpest)
            Text("小", comment: "远程窗口的文字大小").tag(0.8)
            Text("标准", comment: "远程窗口的文字大小").tag(1.0)
            Text("大", comment: "远程窗口的文字大小").tag(1.25)
            Text("特大", comment: "远程窗口的文字大小").tag(1.5)
        }
        .pickerStyle(.segmented)
    }
}
