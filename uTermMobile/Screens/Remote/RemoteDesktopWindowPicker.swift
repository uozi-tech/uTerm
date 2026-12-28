import SwiftUI

/// 远程桌面里的「窗口模式」：选只看哪一个窗口。列表和搜索见 `RemoteWindowPickerList`。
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
    @AppStorage(DefaultsKey.remoteDesktopWindowIndependentInput) private var independentInput = true
    @State private var model: RemoteWindowPickerModel

    init(session: RemoteDesktopSession, canvasSize: CGSize) {
        self.session = session
        self.canvasSize = canvasSize
        _model = State(initialValue: RemoteWindowPickerModel(client: session.client, offersApps: { session.supportsApps }))
    }

    var body: some View {
        NavigationStack {
            RemoteWindowPickerList(model: model, selectedID: session.windowID, onPick: { choose($0) }) {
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
                        RemoteWindowOptionsPage(supportsInput: session.supportsWindowInput,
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
            }
            .navigationTitle("窗口模式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // iOS 26 把它画成玻璃胶囊：字用正文色，不染强调色（蓝字落在深灰玻璃上发闷）。
                    Button("取消") { dismiss() }.tint(M.text)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(M.canvas)
    }

    private var fit: CGSize? {
        fitsWindow ? RemoteDesktopWindowFit.size(canvas: canvasSize, textScale: textScale, displayScale: displayScale) : nil
    }

    private func choose(_ id: UInt32?) {
        dismiss()
        let fit = fit, independent = independentInput
        Task { await session.switchWindow(to: id, fit: fit, independentInput: independent) }
    }

    private func refit() {
        guard let id = session.windowID else { return }
        let fit = fit, independent = independentInput
        Task { await session.switchWindow(to: id, fit: fit, independentInput: independent) }
    }
}

/// 选中的那一行右侧的勾。
struct RemoteWindowCheckmark: View {
    @Environment(\.mAccent) private var accent

    var body: some View {
        Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(accent)
    }
}

/// 窗口模式的选项页（适应屏幕大小、文字大小、独立键鼠、触摸屏模式），从两处窗口模式页点「窗口选项」进来。
/// 设置都是 `@AppStorage`，两处读写同一份。
struct RemoteWindowOptionsPage: View {
    /// Mac 认不认「独立键鼠」（老版本不认就不给这一项）。
    let supportsInput: Bool
    /// 影响正看着的那个窗口的几项改了（触摸屏模式只管手势，不算）。
    var onFitChange: () -> Void = {}

    @AppStorage(DefaultsKey.remoteDesktopFitWindow) private var fitsWindow = true
    @AppStorage(DefaultsKey.remoteDesktopWindowTextScale) private var textScale = RemoteDesktopWindowFit.defaultTextScale
    @AppStorage(DefaultsKey.remoteDesktopWindowTouchMode) private var touchMode = false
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
