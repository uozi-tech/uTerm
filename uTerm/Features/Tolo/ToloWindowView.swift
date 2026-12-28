import SwiftUI
import UDesignKit

/// 内嵌 Tolo 的窗口，只有一扇：值都相等，再开就是带到前台。
nonisolated struct ToloWindowID: Codable, Hashable, Sendable {}

struct ToloWindowView: View {
    let host: ToloHost

    var body: some View { AppKitHost { ToloWindowPage(host: host) }.windowPageFrame(minWidth: 760, minHeight: 460) }
}

/// 界面归 `ToloHost` 所有：应用锁盖上、窗口关了，没写完的都还在。
final class ToloWindowPage: WindowPage {
    private let host: ToloHost
    private let surface = NSView()

    init(host: ToloHost) {
        self.host = host
        super.init()
        let content = NSView(), message = PageSlot()
        content.fill(with: surface)
        content.fill(with: message)
        layOut(titleBar: Self.titleBar("Tolo"), content: content, hostsExtension: true)
        wire([WorkspaceWindowChrome.ChromeView(background: WS.canvasNSColor)])
        bindTitle { "Tolo" }
        observe(distinct: { host.phase }, apply: { [weak self] phase in
            self?.surface.alphaValue = phase == .ready ? 1 : 0
            // 正常时整个去掉：扩展的画面上面不能盖着任何东西（`CardView`）。
            message.isHidden = phase == .ready
            message.show(Self.message(phase, host: host))
        })
    }

    private static func message(_ phase: ToloHost.Phase, host: ToloHost) -> NSView? {
        func log() -> NSView {
            UDButtonView(String(localized: "显示日志"), style: .secondary) { NSWorkspace.shared.activateFileViewerSelecting([ToloHost.log]) }
        }
        return switch phase {
        case .ready: nil
        case .opening: CenteredView(UDIndeterminateBarView().pinned(width: 140))
        case .stopped:
            StatusMessage.view(symbol: "stop.circle", title: String(localized: "没有在运行", comment: "后台程序的状态"),
                               buttons: [UDButtonView(String(localized: "启动")) { host.retry() }])
        case .failed(let message):
            StatusMessage.view(symbol: "exclamationmark.triangle", title: String(localized: "Tolo 没有启动"), detail: message,
                               buttons: [UDButtonView(String(localized: "重试")) { host.retry() }, log()])
        case .interfaceLost(let message):
            StatusMessage.view(symbol: "exclamationmark.triangle", title: String(localized: "Tolo 的界面没有显示出来"),
                               detail: message + "\n" + String(localized: "会话还在后台，不受影响。"),
                               buttons: [UDButtonView(String(localized: "重新加载")) { host.retry() }, log()])
        }
    }

    override func appeared() {
        let view = host.interface
        view.frame = surface.bounds
        view.autoresizingMask = [.width, .height]
        surface.addSubview(view)
        host.windowOpened()
    }

    override func closed() { host.windowClosed() }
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
