import AppKit
import Foundation

/// 独立远程窗口（代理进程）的互传：代理进程只管手势，内容由这边的 `RemoteShareController` 传。
@MainActor
enum RemoteWindowProxyShare {
    static func paste(into session: RemoteDesktopSession) {
        Task {
            if (try? await RemoteDesktopMacPasteSource.paste(into: session)) == true { return }
            session.send(.key(code: 9, down: true, modifiers: .command))
            session.send(.key(code: 9, down: false, modifiers: .command))
        }
    }

    /// 代理窗口成了当前窗口：报一声本机剪贴板，再把那台 Mac 之后的拖放清单转给它。
    static func focused(_ session: RemoteDesktopSession, windowID: UInt32, channel: WindowProxyChannel) {
        guard let share = RemoteShareController.attached(to: session) else { return }
        share.windowActivated()
        share.onProxyDragOffer = { offer in
            send(.drag(token: offer.token, names: RemoteShareName.unique(offer.items.map(\.name)),
                       folders: offer.items.map { $0.kind == .directory }), windowID: windowID, channel: channel)
        }
    }

    static func handle(_ message: WindowProxyWire.ShareFromProxy, session: RemoteDesktopSession, windowID: UInt32,
                       channel: WindowProxyChannel) {
        switch message {
        case .drop(let name, let x, let y, let failed):
            let board = NSPasteboard(name: NSPasteboard.Name(name))
            // 读出来的这一刻起，本进程才有权限打开这些文件（沙盒）。
            let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            board.releaseGlobally()
            guard let share = RemoteShareController.attached(to: session) else {
                RemoteShareStatus.shared.note(String(localized: "那台 Mac 上的 uTerm 版本不支持拖放文件，请先升级"))
                return
            }
            share.drop(urls, failed: failed, at: CGPoint(x: CGFloat(x), y: CGFloat(y)), session: session)
        case .tookDrag(let token):
            guard let share = RemoteShareController.attached(to: session), let stream = session.attachment?.channel else { return }
            share.proxyTookDrag(token: token, channel: stream)
        case .fetch(let requestID, let token, let index):
            Task {
                let share = session.client.shareController as? RemoteShareController
                let path = try? await share?.fetchedPath(token: token, index: index)
                send(.fetched(requestID: requestID, path: path), windowID: windowID, channel: channel)
            }
        }
    }

    private static func send(_ message: WindowProxyWire.ShareToProxy, windowID: UInt32, channel: WindowProxyChannel) {
        guard channel.isOpen, let data = try? JSONEncoder().encode(message) else { return }
        channel.send(kind: .shareToProxy, windowID: windowID, payload: data)
    }
}
