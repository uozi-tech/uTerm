import AppKit
import SwiftUI

/// Provider 查看器窗口的身份：一个目标最多一扇（同一个值再开会带出已有的那扇）。
nonisolated struct ProviderViewerWindowID: Codable, Hashable, Sendable {
    /// `ProviderDirectory.Row.id`。
    let rowID: String
}

/// 一个 Provider 目标的屏幕窗口。画面、顶栏、遮罩、键鼠都是远程桌面的那一套（`RemoteDesktopContent`），
/// 这里只管开窗口前的那几步：找到目标、按设置做本机验证、建一个由 Provider 供画面的会话。
struct ProviderViewerWindow: View {
    let windowID: ProviderViewerWindowID?

    @Environment(ProviderDirectory.self) private var directory
    @Environment(\.closeWindow) private var closeWindow
    @State private var model: RemoteDesktopWindowModel?
    /// 打不开时给的一句话（目标不在了、暂不可用）。
    @State private var unavailable: String?

    private var targetName: String {
        model?.client.macName ?? windowID.flatMap { directory.row(id: $0.rowID)?.target.name } ?? "Provider"
    }

    var body: some View {
        Group {
            if let model {
                RemoteDesktopContent(model: model)
            } else {
                RemoteDesktopEmptyWindow(title: targetName, message: unavailable)
            }
        }
        // 目标可能是竖着的手机：窗口要能比看 Mac 屏幕时窄得多，不然两边全是黑边。
        .remoteDesktopWindowChrome(title: String(localized: "\(targetName) 的屏幕"), minWidth: 400, minHeight: 320)
        .background {
            ProviderWindowStateObserver { miniaturized in
                model?.session.setBackgrounded(miniaturized)
            }
        }
        .task { await start() }
        .onDisappear { model?.close() }
    }

    private func start() async {
        guard let windowID else {
            closeWindow()
            return
        }
        guard model == nil else { return }
        let rowID = windowID.rowID
        var row = directory.row(id: rowID)
        if row == nil {
            await directory.refresh()
            row = directory.row(id: rowID)
        }
        guard let row else {
            unavailable = String(localized: "目标已不存在，或你无权访问。")
            return
        }
        guard row.offers(.screen) else {
            unavailable = row.canOpen ? String(localized: "这个目标没有画面。") : row.status
            return
        }
        guard await directory.confirmOpening(row.target) else {
            if !Task.isCancelled { closeWindow() }
            return
        }
        // 验证框还开着时窗口可能已经被关掉：这时不再开会话。
        guard !Task.isCancelled, model == nil else { return }
        let size = RemoteDesktopWindowModel.initialRequestedPixels(defaultWindowCanvas: CGSize(width: 1180, height: 742))
        let maxFPS = NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60
        guard let session = await directory.openDesktopSession(
            rowID: rowID, maxWidth: size.width, maxHeight: size.height,
            pointScale: size.scale, displayTextScale: RemoteDesktopTextScale.stored(),
            maxFrameRate: maxFPS, cursorImages: true
        ) else {
            unavailable = String(localized: "目标已不存在，或你无权访问。")
            return
        }
        guard !Task.isCancelled, model == nil else {
            session.endLifecycle()
            return
        }
        let model = RemoteDesktopWindowModel(client: session.client, session: session)
        self.model = model
        await model.start()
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
