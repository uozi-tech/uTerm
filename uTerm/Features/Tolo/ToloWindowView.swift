import SwiftUI
import UDesignKit

/// 内嵌 Tolo 的窗口，只有一扇：值都相等，再开就是带到前台。
nonisolated struct ToloWindowID: Codable, Hashable, Sendable {}

struct ToloWindowView: View {
    let host: ToloHost

    var body: some View {
        RemoteFilesWindowFrame(title: "Tolo", badge: ToloNativeView.isBundled ? host.isNative ? ToloInterface.native : ToloInterface.web : nil) {
            ZStack {
                Group {
                    if host.isNative { ToloSurface(view: host.native) } else { ToloSurface(view: host.page) }
                }
                .opacity(host.phase == .ready ? 1 : 0)
                switch host.phase {
                case .ready: EmptyView()
                case .opening: UDIndeterminateBar().frame(width: 140)
                case .stopped:
                    RemoteMacStateView(systemImage: "stop.circle", title: String(localized: "没有在运行", comment: "后台程序的状态"), detail: "") {
                        UDButton(title: String(localized: "启动")) { host.retry() }
                    }
                case .failed(let message):
                    RemoteMacStateView(systemImage: "exclamationmark.triangle", title: String(localized: "Tolo 没有启动"), detail: message) {
                        UDButton(title: String(localized: "重试")) { host.retry() }
                    }
                }
            }
        }
        .onAppear { host.windowOpened() }
        .onDisappear { host.windowClosed() }
    }
}

/// 网页或原生界面归 `ToloHost` 所有：应用锁盖上、窗口关了，没写完的都还在。
private struct ToloSurface<Surface: NSView>: NSViewRepresentable {
    let view: Surface

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) { attach(to: container) }

    private func attach(to container: NSView) {
        guard view.superview !== container else { return }
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
    }
}

/// 「打开 Tolo」这一项；包里没带它时没有。
struct OpenToloButton: View {
    var body: some View {
        if ToloHost.isBundled { Button("打开 Tolo") { ToloHost.openWindow?() } }
    }
}
