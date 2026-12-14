import SwiftUI
import UIKit

/// 看 / 控制 Provider 的一个目标，全屏覆盖。画面在上、操作条在下：iOS 虚拟机从画面底边上划回主屏幕，
/// 操作条隔在画面与屏幕底边之间，这一划才不会被系统的回主屏幕手势抢走。
struct ProviderViewerScreen: View {
    let model: ProviderViewerModel
    let onClose: () -> Void

    @State private var keys = RemoteDesktopKeyState()
    @State private var keyboardVisible = false
    /// 指针档的键盘条（修饰键、方向键、功能键）。它的面板打开时会收起软键盘，所以单独记着，不跟着软键盘走。
    @State private var keyBarShown = false
    @State private var onScreen = false
    @Environment(\.scenePhase) private var scenePhase

    private var profile: ProviderInputProfile { model.profile ?? .pointer }

    /// 这个目标现在收不了输入：只有观看权限、输入被拒或路数满了。
    private var viewOnly: Bool {
        guard model.target.acceptsInput else { return true }
        switch model.input {
        case .viewOnly, .busy: return true
        case .connecting, .ready, .closed: return false
        }
    }

    private var showsKeyBar: Bool {
        keyBarShown && profile == .pointer && !viewOnly
    }

    var body: some View {
        VStack(spacing: 0) {
            ProviderViewerCanvas(model: model, keys: keys, keyboardVisible: $keyboardVisible,
                                 contentSize: model.contentSize, profile: profile, interactive: model.canControl,
                                 reportsViewport: !keyboardVisible && !showsKeyBar)
                .overlay { phaseOverlay }
                .overlay(alignment: .top) { topOverlay }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if showsKeyBar {
                RemoteDesktopKeyBar(keys: keys, keyboardShown: $keyboardVisible) { model.sendKeyboardInput($0) }
            }
            // 键盘条自己有收起软键盘的键：两条都在时只留它，软键盘收起后操作条再回来。
            if !(showsKeyBar && keyboardVisible) {
                bottomBar
            }
        }
        .background(Color.black.ignoresSafeArea())
        .modifier(ProviderViewerHidesStatusBar())
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .bottom)
        // 黑底：配色一律按深色解析，否则浅色模式下的次要文字落在黑底上看不见。
        .environment(\.colorScheme, .dark)
        .onAppear {
            onScreen = true
            model.start()
            UIApplication.shared.isIdleTimerDisabled = Self.keepsScreenAwake(model.phase)
        }
        .onDisappear {
            onScreen = false
            UIApplication.shared.isIdleTimerDisabled = false
            model.close()
        }
        .onChange(of: scenePhase) { _, phase in
            model.setPaused(phase != .active)
        }
        .onChange(of: Self.keepsScreenAwake(model.phase)) { _, awake in
            guard onScreen else { return }
            UIApplication.shared.isIdleTimerDisabled = awake
        }
        .onChange(of: viewOnly) { _, viewOnly in
            guard viewOnly else { return }
            keyboardVisible = false
            keyBarShown = false
        }
    }

    /// 看着画面、或短暂断开等着重连时不自动锁屏；停下来要人处理时交还系统。
    nonisolated static func keepsScreenAwake(_ phase: ProviderViewerModel.Phase) -> Bool {
        switch phase {
        case .connecting, .streaming, .reconnecting: return true
        case .suspended, .stopped: return false
        }
    }

    private func close() {
        keyboardVisible = false
        keyBarShown = false
        onClose()
    }

    // MARK: - 操作条

    private var bottomBar: some View {
        HStack(spacing: 4) {
            if !viewOnly, profile == .touch, model.target.has(.hardware) {
                hardwareButton(.home, symbol: "house", label: String(localized: "主屏幕", comment: "iOS 设备的主屏幕按钮"))
                hardwareButton(.power, symbol: "lock", label: String(localized: "锁定", comment: "iOS 设备的电源键"))
                hardwareButton(.volumeDown, symbol: "speaker.wave.1", label: String(localized: "音量减"))
                hardwareButton(.volumeUp, symbol: "speaker.wave.3", label: String(localized: "音量加"))
            }
            Text(model.target.name)
                .font(M.sans(13, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 6)
                .accessibilityHidden(true)
            if !viewOnly {
                let open = profile == .pointer ? keyBarShown : keyboardVisible
                barButton(symbol: open ? "keyboard.chevron.compact.down" : "keyboard",
                          label: open ? String(localized: "收起键盘") : String(localized: "键盘"), action: toggleKeyboard)
                    .disabled(!model.canControl)
            }
            barButton(symbol: "xmark", label: String(localized: "关闭", comment: "关闭按钮"), action: close)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(Color.black)
    }

    private func toggleKeyboard() {
        if profile == .pointer {
            keyBarShown.toggle()
            keyboardVisible = keyBarShown
        } else {
            keyboardVisible.toggle()
        }
    }

    private func hardwareButton(_ name: ProviderInputMessage.Hardware, symbol: String, label: String) -> some View {
        barButton(symbol: symbol, label: label) {
            model.send(.hardware(name, down: true))
            model.send(.hardware(name, down: false))
        }
        .disabled(!model.canControl)
    }

    private func barButton(symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: M.minTarget, height: M.minTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
        .accessibilityLabel(Text(verbatim: label))
    }

    // MARK: - 遮罩

    @ViewBuilder private var phaseOverlay: some View {
        switch model.phase {
        case .streaming:
            EmptyView()
        case .connecting:
            RemoteDesktopNoticeCard(spinner: true, title: String(localized: "正在连接…"), message: nil) {
                closeButton
            }
        case .reconnecting(let detail):
            RemoteDesktopNoticeCard(spinner: true, title: String(localized: "连接断开，正在重新连接…"), message: detail,
                                    dim: model.contentSize != nil) {
                closeButton
            }
        case .suspended:
            RemoteDesktopNoticeCard(spinner: false, title: String(localized: "已暂停"),
                                    message: String(localized: "回到这里后接着显示。"), dim: true) {
                EmptyView()
            }
        case .stopped(let reason, let detail):
            RemoteDesktopNoticeCard(spinner: false, title: ProviderCopy.stopped(reason), message: detail) {
                closeButton
            }
        }
    }

    private var closeButton: some View {
        MBtn(title: String(localized: "关闭", comment: "关闭按钮"), kind: .secondary, height: 40, action: close)
            .fixedSize()
    }

    @ViewBuilder private var topOverlay: some View {
        VStack(spacing: 8) {
            if let notice = model.notice {
                noticeBanner(notice)
            }
            if viewOnly, model.phase == .streaming {
                Text("只能观看", comment: "远程目标的权限")
                    .font(M.sans(12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.black.opacity(0.6), in: Capsule())
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
    }

    private func noticeBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle")
                .foregroundStyle(.white.opacity(0.8))
                .accessibilityHidden(true)
            Text(text)
                .font(M.sans(13))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                model.dismissNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("关闭提示"))
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: MRadius.lg))
        .frame(maxWidth: 520)
    }
}

/// 全屏查看器藏状态栏。iOS 27 起 `statusBarHidden` 换成了工具栏可见性的 `.statusBar` 位置，更早的系统照旧。
private struct ProviderViewerHidesStatusBar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 27.0, *) {
            content.toolbarVisibility(.hidden, for: .statusBar)
        } else {
            content.statusBarHidden(true)
        }
    }
}
