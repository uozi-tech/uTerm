import AppKit
import SwiftUI
import UDesignKit

/// Provider 查看器窗口的身份：一个目标最多一扇（同一个值再开会带出已有的那扇）。
nonisolated struct ProviderViewerWindowID: Codable, Hashable, Sendable {
    /// `ProviderDirectory.Row.id`。
    let rowID: String
}

/// 一个 Provider 目标的查看器窗口：黑底、顶上一条细栏，下面全是画面，画面上按状态盖遮罩。
struct ProviderViewerWindow: View {
    let windowID: ProviderViewerWindowID?

    @Environment(ProviderDirectory.self) private var directory
    @Environment(\.dismiss) private var dismiss
    @State private var model: ProviderViewerModel?
    /// 打不开时给的一句话（目标不在了、暂不可用）。
    @State private var unavailable: String?
    @State private var note: String?
    @State private var noteTask: Task<Void, Never>?
    @State private var composing = false
    @State private var composedText = ""

    private var targetName: String {
        model?.target.name ?? windowID.flatMap { directory.row(id: $0.rowID)?.target.name } ?? "Provider"
    }

    var body: some View {
        VStack(spacing: 0) {
            ProviderViewerTitleBar { title } trailing: { toolbar }
            ZStack {
                Color.black
                if let model {
                    ProviderViewerCanvas(model: model, contentSize: model.contentSize, canControl: model.canControl,
                                         profile: model.profile, onPasteNote: { show($0) })
                    phaseOverlay(model)
                } else if let unavailable {
                    notice(spinner: false, title: unavailable, detail: nil) {
                        UDButton(title: String(localized: "关闭")) { dismiss() }
                    }
                }
            }
            .overlay(alignment: .top) { banners }
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(Color.black)
        .environment(\.colorScheme, .dark)
        .background { RemoteDesktopDarkWindowAppearance() }
        .background { WorkspaceWindowChrome(serverName: "", background: .black) }
        .background { WindowTitleBinding(title: targetName) }
        // ⌘W 关这扇窗口，不发给目标（本机窗口的监听比画布先拿到按键）。
        .background { WorkspaceCloseShortcutInstaller { window in window.performClose(nil) } }
        .background {
            ProviderWindowStateObserver { miniaturized in
                model?.setPaused(miniaturized)
            }
        }
        .frame(minWidth: 420, minHeight: 360)
        .task { await start() }
        .onDisappear { model?.close() }
    }

    private func start() async {
        guard let windowID else {
            dismiss()
            return
        }
        guard model == nil else { return }
        var row = directory.row(id: windowID.rowID)
        if row == nil {
            await directory.refresh()
            row = directory.row(id: windowID.rowID)
        }
        guard let row else {
            unavailable = String(localized: "这个目标不在了，或你已没有它的权限。")
            return
        }
        guard row.canOpen else {
            unavailable = row.status
            return
        }
        guard await directory.confirmOpening(row.target) else {
            if !Task.isCancelled { dismiss() }
            return
        }
        // 验证框还开着时窗口可能已经被关掉：这时不再开会话。
        guard !Task.isCancelled, model == nil else { return }
        guard let viewer = directory.makeViewer(for: row) else {
            unavailable = ProviderCopy.stopped(.needsAuthorization)
            return
        }
        model = viewer
        viewer.start()
    }

    // MARK: - 顶栏

    private var title: some View {
        HStack(spacing: 7) {
            Text(targetName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
            if let model, model.phase == .streaming, model.input == .viewOnly {
                HStack(spacing: 4) {
                    Image(systemName: "eye.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text("只能观看", comment: "远程目标的权限")
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background { Capsule().fill(Color.white.opacity(0.18)) }
                .accessibilityElement(children: .combine)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder private var toolbar: some View {
        if let model, model.profile == .touch {
            let enabled = model.canControl
            if model.target.has(.text) {
                barButton("keyboard", help: String(localized: "发送文字")) { composing = true }
                    .disabled(!enabled)
                    .popover(isPresented: $composing, arrowEdge: .bottom) { composer(model) }
            }
            if model.target.has(.hardware) {
                barButton("house", help: String(localized: "主屏幕", comment: "iOS 设备的主屏幕键")) {
                    press(.home, on: model)
                }
                .disabled(!enabled)
                barButton("lock", help: String(localized: "锁定", comment: "iOS 设备的电源键")) {
                    press(.power, on: model)
                }
                .disabled(!enabled)
                barButton("speaker.wave.3", help: String(localized: "调高音量")) { press(.volumeUp, on: model) }
                    .disabled(!enabled)
                barButton("speaker.wave.1", help: String(localized: "调低音量")) { press(.volumeDown, on: model) }
                    .disabled(!enabled)
            }
        }
    }

    private func press(_ key: ProviderInputMessage.Hardware, on model: ProviderViewerModel) {
        model.send(.hardware(key, down: true))
        model.send(.hardware(key, down: false))
    }

    private func barButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
                .frame(width: 28, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .help(help)
        .accessibilityLabel(Text(help))
    }

    private func composer(_ model: ProviderViewerModel) -> some View {
        let tooLong = composedText.utf8.count > ProviderInputMessage.maxTextBytes
        return VStack(alignment: .leading, spacing: 10) {
            Text("发送文字")
                .font(.system(size: 13, weight: .semibold))
            Text("输入到目标上当前的输入框。")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            TextEditor(text: $composedText)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.08)))
                .frame(width: 320, height: 120)
            if tooLong {
                Text("文字太长，请分几次发送。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(UD.danger)
            }
            HStack {
                Spacer()
                UDButton(title: String(localized: "取消"), style: .secondary) { composing = false }
                    .keyboardShortcut(.cancelAction)
                UDButton(title: String(localized: "发送", comment: "把文字发到远程目标")) {
                    model.paste(composedText)
                    composedText = ""
                    composing = false
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(composedText.isEmpty || tooLong || !model.canControl)
            }
        }
        .padding(14)
    }

    // MARK: - 遮罩

    @ViewBuilder private func phaseOverlay(_ model: ProviderViewerModel) -> some View {
        switch model.phase {
        case .connecting:
            notice(spinner: true, title: String(localized: "正在连接…"), detail: nil) { EmptyView() }
        case .reconnecting(let detail):
            notice(spinner: true, title: String(localized: "连接断开，正在重连…"), detail: detail) { EmptyView() }
        case .suspended:
            notice(spinner: false, title: String(localized: "已暂停", comment: "远程画面暂停"),
                   detail: String(localized: "窗口回到前台后继续。")) { EmptyView() }
        case .stopped(let reason, let detail):
            notice(spinner: false, title: ProviderCopy.stopped(reason), detail: detail) {
                UDButton(title: String(localized: "关闭")) { dismiss() }
            }
        case .streaming:
            EmptyView()
        }
    }

    private func notice<Buttons: View>(spinner: Bool, title: String, detail: String?,
                                       @ViewBuilder buttons: () -> Buttons) -> some View {
        ZStack {
            Color.black.opacity(0.75)
            VStack(spacing: 12) {
                if spinner { UDIndeterminateBar().frame(width: 140) }
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                        .textSelection(.enabled)
                }
                HStack(spacing: 10) { buttons() }
                    .padding(.top, 4)
            }
            .padding(24)
        }
    }

    // MARK: - 提示

    @ViewBuilder private var banners: some View {
        VStack(spacing: 8) {
            if let model, let notice = model.notice {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text(notice)
                        .font(.system(size: 12.5, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        model.dismissNotice()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.udPlain)
                    .help(String(localized: "关闭"))
                    .accessibilityLabel(Text("关闭"))
                }
                .foregroundStyle(.white)
                .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 7)
                .background { Capsule().fill(.black.opacity(0.8)) }
                .frame(maxWidth: 520)
            }
            if let note {
                Text(note)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background { Capsule().fill(.black.opacity(0.75)) }
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .padding(.top, 10)
    }

    private func show(_ text: String) {
        noteTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { note = text }
        noteTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { note = nil }
        }
    }
}

/// 顶上那条栏：黑底、可拖动窗口。标题居中，按钮靠右，左边让出红绿灯。
private struct ProviderViewerTitleBar<Title: View, Trailing: View>: View {
    @ViewBuilder var title: () -> Title
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        ZStack {
            title()
                .padding(.horizontal, 90)
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                trailing()
            }
            .padding(.trailing, 10)
        }
        .frame(height: 38)
        .frame(maxWidth: .infinity)
        .background { WindowDragHandle(fill: .black) }
    }
}

/// 盯着所在窗口的最小化：最小化时暂停画面，Provider 因此知道没人在看。
private struct ProviderWindowStateObserver: NSViewRepresentable {
    let onMiniaturizedChange: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView() }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onMiniaturizedChange = onMiniaturizedChange
    }

    final class ObserverView: NSView {
        var onMiniaturizedChange: (Bool) -> Void = { _ in }
        private weak var observed: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window !== observed else { return }
            let center = NotificationCenter.default
            if let observed {
                center.removeObserver(self, name: NSWindow.didMiniaturizeNotification, object: observed)
                center.removeObserver(self, name: NSWindow.didDeminiaturizeNotification, object: observed)
            }
            observed = window
            guard let window else { return }
            center.addObserver(self, selector: #selector(miniaturized),
                               name: NSWindow.didMiniaturizeNotification, object: window)
            center.addObserver(self, selector: #selector(deminiaturized),
                               name: NSWindow.didDeminiaturizeNotification, object: window)
        }

        @objc private func miniaturized(_ note: Notification) { onMiniaturizedChange(true) }
        @objc private func deminiaturized(_ note: Notification) { onMiniaturizedChange(false) }
    }
}
