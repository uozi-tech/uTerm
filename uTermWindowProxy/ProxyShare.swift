import AppKit
import Foundation

/// 独立远程窗口的文件拖进、拖出：拖放手势在代理进程里做，内容交给主程序传。
@MainActor
final class ProxyShare {
    var send: (WindowProxyWire.ShareFromProxy) -> Void = { _ in }
    /// 左键已经拖出窗口、清单还没到：到了就接。
    private var pendingBegin: (() -> Void)?
    private var drag: (token: UUID, names: [String], folders: [Bool])?
    private var fetches: [UUID: CheckedContinuation<URL, Error>] = [:]

    /// 按下、抬起左键：上一次的清单不作数了。
    func reset() {
        drag = nil
        pendingBegin = nil
    }

    func receive(_ message: WindowProxyWire.ShareToProxy) {
        switch message {
        case .drag(let token, let names, let folders):
            guard names.count == folders.count else { return }
            drag = (token, names, folders)
            pendingBegin?()
        case .fetched(let requestID, let path):
            guard let waiter = fetches.removeValue(forKey: requestID) else { return }
            if let path {
                waiter.resume(returning: URL(fileURLWithPath: path))
            } else {
                waiter.resume(throwing: CocoaError(.userCancelled))
            }
        }
    }

    func drop(_ info: any NSDraggingInfo, at point: (Float, Float)) -> Bool {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("uTermWindowProxy", isDirectory: true)
        return RemoteShareDragIn.read(info, folder: folder) { [weak self] urls, failed in
            let name = "com.uozi.uTerm.drop.\(UUID().uuidString)"
            let board = NSPasteboard(name: NSPasteboard.Name(name))
            board.clearContents()
            guard urls.isEmpty || board.writeObjects(urls.map { $0 as NSURL }) else { return }
            self?.send(.drop(board: name, x: point.0, y: point.1, failed: failed))
        }
    }

    /// 左键按着拖出了窗口。接成本机的拖放时先调 `released`（那边的左键由主程序松开）。清单还没到就等它，回 false。
    func dragOut(from view: NSView, event: NSEvent, released: @escaping () -> Bool) -> Bool {
        let begin = { [weak self, weak view] in
            guard let self, let view, let drag = self.drag else { return }
            self.reset()
            guard released() else { return }
            let items = drag.names.indices.map { index in
                RemoteSharePromiseProvider(name: drag.names[index], isFolder: drag.folders[index]) { [weak self] in
                    guard let self else { throw CocoaError(.userCancelled) }
                    return try await self.fetch(token: drag.token, index: index)
                }
            }
            self.send(.tookDrag(token: drag.token))
            RemoteShareDragSource.begin(items, from: view, event: event) {}
        }
        guard drag != nil else {
            pendingBegin = begin
            return false
        }
        begin()
        return true
    }

    private func fetch(token: UUID, index: Int) async throws -> URL {
        let requestID = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            fetches[requestID] = continuation
            send(.fetch(requestID: requestID, token: token, index: index))
        }
    }
}
