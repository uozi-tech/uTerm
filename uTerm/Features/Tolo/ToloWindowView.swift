import SwiftUI
import UDesignKit

/// 内嵌 Tolo 的窗口，只有一扇：值都相等，再开就是带到前台。
nonisolated struct ToloWindowID: Codable, Hashable, Sendable {}

struct ToloWindowView: View {
    let host: ToloHost

    var body: some View {
        RemoteFilesWindowFrame(title: "Tolo", hostsExtension: true) {
            ZStack {
                ToloSurface(view: host.interface).opacity(host.phase == .ready ? 1 : 0)
                switch host.phase {
                case .ready: EmptyView()
                case .opening: UDIndeterminateBar().frame(width: 140)
                case .stopped:
                    RemoteMacStateView(systemImage: "stop.circle", title: String(localized: "没有在运行", comment: "后台程序的状态"), detail: "") {
                        UDButton(title: String(localized: "启动")) { host.retry() }
                    }
                case .failed(let message):
                    RemoteMacStateView(systemImage: "exclamationmark.triangle", title: String(localized: "Tolo 没有启动"), detail: message) {
                        HStack(spacing: 8) {
                            UDButton(title: String(localized: "重试")) { host.retry() }
                            UDButton(title: String(localized: "显示日志"), style: .secondary) { NSWorkspace.shared.activateFileViewerSelecting([ToloHost.log]) }
                        }
                    }
                case .interfaceLost(let message):
                    RemoteMacStateView(systemImage: "exclamationmark.triangle", title: String(localized: "Tolo 的界面没有显示出来"),
                                       detail: message + "\n" + String(localized: "会话还在后台，不受影响。")) {
                        HStack(spacing: 8) {
                            UDButton(title: String(localized: "重新加载")) { host.retry() }
                            UDButton(title: String(localized: "显示日志"), style: .secondary) { NSWorkspace.shared.activateFileViewerSelecting([ToloHost.log]) }
                        }
                    }
                }
            }
        }
        .onAppear { host.windowOpened() }
        .onDisappear { host.windowClosed() }
    }
}

/// 和 `udCard` 一样的卡片，只是描边画在内容下面、让出一圈。扩展的画面上面盖着任何一层，哪怕透明、不接点击，
/// 系统就把鼠标交给 uTerm 而不是扩展：画面正常，点什么都没反应（2026-12-28 用真实鼠标逐种试过，裁圆角没有影响）。
struct ToloCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: UD.Layout.cardRadius - 1, style: .continuous))
            .padding(1)
            .background {
                let shape = RoundedRectangle(cornerRadius: UD.Layout.cardRadius, style: .continuous)
                ZStack {
                    shape.fill(UD.panel)
                    shape.strokeBorder(UD.cardRing, lineWidth: 1)
                }
            }
    }
}

/// 界面归 `ToloHost` 所有：应用锁盖上、窗口关了，没写完的都还在。
private struct ToloSurface: NSViewRepresentable {
    let view: NSView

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

/// 「打开 Tolo」的图标、标题和动作：标题栏、「＋」菜单、命令面板、欢迎窗口共用。包里没带它时这些入口都不出。
@MainActor
enum ToloEntry {
    static let icon = "chevron.left.forwardslash.chevron.right"
    static var title: String { String(localized: "打开 Tolo") }
    static var isOffered: Bool { ToloHost.isBundled }
    /// `directory`：对应到 Tolo 里的项目，给了就开一个新会话页。
    static func open(directory: String? = nil) { ToloHost.shared.show(directory: directory) }
}

/// 菜单栏「文件」里的「打开 Tolo」。
struct OpenToloButton: View {
    var body: some View {
        if ToloEntry.isOffered { Button(ToloEntry.title) { ToloEntry.open() } }
    }
}
