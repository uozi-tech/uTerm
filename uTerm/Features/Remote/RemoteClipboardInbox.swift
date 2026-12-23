import AppKit
import os

/// App 报给被控端的：本机剪贴板正往哪几台 Mac 同步，最近一次本机拷贝是哪个版本、什么时候。
nonisolated struct RemoteClipboardSyncNote: Codable, Equatable, Sendable {
    var peers: [UUID]
    var change: Int
    /// Unix 毫秒。0 = 开始同步之前就在剪贴板里的。
    var copiedAt: Int64
}

/// 别的 Mac 拷贝的内容写进本机剪贴板之前过一道（被控端，一个进程一个）。
///
/// 看着本机剪贴板的是 App（`RemoteClipboardSync`），往里写的是被控端，两边都拷贝了时谁算数就要对一下：App 每看到一次本机
/// 拷贝就把版本号和时刻报过来，这里拿它和对面那份的拷贝时刻比，后拷贝的算数。对面那台用同样两个时刻比，结论一致，
/// 不会互相盖掉。
@MainActor
final class RemoteClipboardInbox {
    /// App 正把本机的拷贝推给它们。开着远程桌面画面时，那一路自己的剪贴板回传就不用再发一遍。
    nonisolated let pushedPeers = OSAllocatedUnfairLock<Set<UUID>>(initialState: [])

    private struct Received {
        let token: UUID
        let copiedAt: Int64
        let peer: UUID
        let isText: Bool
        let write: @MainActor () -> Void
        var rewrites = 0
    }

    private let localID: UUID
    private let board: any RemoteShareBoard
    private var local: RemoteClipboardSyncNote?
    private var received: Received?
    private var waiting: Task<Void, Never>?
    private var guarding: Task<Void, Never>?

    /// 剪贴板里有一份 App 还没报的本机拷贝：等它报来再比，过了这么久没报就不等了。
    static let noteWait: Duration = .milliseconds(300)
    /// 对面那次拷贝，苹果的通用剪贴板也会送来一份通告，晚到的话会把已经写好的顶掉。写完之后盯这么久，被顶掉就重写。
    static let guardFor: Duration = .seconds(6)
    /// 看一眼只比版本号。隔得久了，被顶掉的那一下正好粘贴，等的就是 iCloud。
    static let guardInterval: Duration = .milliseconds(30)
    /// 2026-12-22 真机：一次拷贝它会来通告三次以上。
    static let maxRewrites = 12

    init(localID: UUID, board: any RemoteShareBoard) {
        self.localID = localID
        self.board = board
    }

    /// nil = App 走了，不再有人看着本机的剪贴板。
    func note(_ note: RemoteClipboardSyncNote?) {
        pushedPeers.withLock { $0 = Set(note?.peers ?? []) }
        local = note
    }

    func stop() {
        waiting?.cancel()
        guarding?.cancel()
        received = nil
        note(nil)
    }

    /// 对面拷贝了一份。该写时调 `write`；本机后来又拷贝过就不写。
    func receive(token: UUID, time: RemoteCopyTime, from peer: UUID, isText: Bool, write: @escaping @MainActor () -> Void) {
        let copiedAt = time.local()
        // 几台 Mac 都往这儿推：比已经收下的还早就不要了。
        if let received, received.copiedAt > copiedAt { return }
        let next = Received(token: token, copiedAt: copiedAt, peer: peer, isText: isText, write: write)
        waiting?.cancel()
        waiting = nil
        guard let wins = isNewer(next) else {
            received = next
            guarding?.cancel()
            waiting = Task { [weak self] in
                guard (try? await Task.sleep(for: Self.noteWait)) != nil, let self, self.isNewer(next) ?? true else { return }
                self.accept(next)
            }
            return
        }
        if wins { accept(next) }
    }

    /// 比本机的拷贝晚。nil = 本机剪贴板里有一份 App 还没报的。
    private func isNewer(_ next: Received) -> Bool? {
        guard let local else { return true }
        let types = board.types
        // 里面是互传来的、接力的通告、空的：都不是本机的人刚拷的。
        if types.isEmpty || types.contains(SharePasteboard.marker.rawValue) || types.contains(RemoteSystemClipboard.remoteClipboardType) {
            return true
        }
        guard local.change == board.changeCount else { return nil }
        if local.copiedAt == next.copiedAt { return next.peer.uuidString > localID.uuidString }
        return next.copiedAt > local.copiedAt
    }

    private func accept(_ next: Received) {
        received = next
        // 承诺由辅助程序放，过一会儿才换版本号：在那之前看见的还是旧的。
        var seen = board.changeCount
        next.write()
        guarding?.cancel()
        guarding = Task { [weak self] in
            let deadline = ContinuousClock.now + Self.guardFor
            while ContinuousClock.now < deadline {
                guard (try? await Task.sleep(for: Self.guardInterval)) != nil, let self,
                      self.keep(next.token, seen: &seen) else { return }
            }
        }
    }

    /// 看一眼写进去的还在不在。回 false = 不用再看了。
    private func keep(_ token: UUID, seen: inout Int) -> Bool {
        guard var held = received, held.token == token else { return false }
        let change = board.changeCount
        guard change != seen else { return true }
        seen = change
        let types = board.types
        if types.contains(SharePasteboard.marker.rawValue) { return true }
        guard types.contains(RemoteSystemClipboard.remoteClipboardType), Self.isSameKind(types, isText: held.isText) else {
            // 本机又拷贝了别的。空的可能是正在写，再看一次。
            return types.isEmpty
        }
        guard held.rewrites < Self.maxRewrites else { return false }
        held.rewrites += 1
        received = held
        AppLogger.notice("跨屏剪贴板：被通用剪贴板的通告顶掉，重写第 \(held.rewrites) 次（通告的类型：\(types.joined(separator: " "))）",
                         category: RemoteLog.category)
        held.write()
        return true
    }

    /// 通告说的多半是同一次拷贝：文字对文字，图片、文件对图片、文件。对不上的是别的设备（如 iPhone）刚拷的，不动它。
    static func isSameKind(_ announced: [String], isText: Bool) -> Bool {
        let hasText = !Set(RemoteClipboardContents.types).isDisjoint(with: announced)
        let hasData = announced.contains(NSPasteboard.PasteboardType.fileURL.rawValue)
            || !Set(RemoteShareClipboard.imageTypes).isDisjoint(with: announced)
        // 两样都没认出来：看不出是什么，按同一次算。
        return hasText == hasData || hasText == isText
    }
}
