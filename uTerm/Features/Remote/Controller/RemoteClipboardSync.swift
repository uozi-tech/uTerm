import AppKit
import Foundation

/// 跨屏开着时，本机一拷贝就推给对面那台 Mac（App 里一个，由 `RemoteScreenBridgeCoordinator` 管着）。
///
/// 文字、富文本、网址整份推过去，对面当场写进剪贴板，⌘V 时读的就是它自己本机的；图片、文件、大段文字走互传的承诺
///（`RemoteShareController`）。对面那台也有一个，管反方向。没有对端连着时不看剪贴板。
@MainActor
final class RemoteClipboardSync {
    private let pasteboard: NSPasteboard
    private let folder: URL
    private let reader: RemotePasteboardReader
    /// 告诉本机的被控端：正推给谁、最近一次本机拷贝是什么时候（见 `RemoteClipboardInbox`）。
    private let report: @MainActor (RemoteClipboardSyncNote?) -> Void
    private let watcher: RemoteClipboardWatcher
    private var peers: [UUID: RemoteShareController] = [:]
    private var last: (change: Int, copiedAt: Int64) = (0, 0)
    private var stoppedAt: ContinuousClock.Instant?
    private var activation: NSObjectProtocol?
    private var pasteMonitor: Any?
    /// 已经替 uTerm 自己先取过一遍的那个版本。
    private var warmed: Int?
    /// 断开这么短又连上（换网络、对面重启 uTerm）：中间拷贝的补推过去。
    static let resumeWindow: Duration = .seconds(60)

    init(pasteboard: NSPasteboard = .general, folder: URL = RemoteShareController.defaultFolder,
         activity: RemoteClipboardWatcher.Activity = .live,
         report: @escaping @MainActor (RemoteClipboardSyncNote?) -> Void) {
        self.pasteboard = pasteboard
        reader = .agent(board: pasteboard.name == .general ? nil : pasteboard.name.rawValue)
        self.folder = folder
        self.report = report
        watcher = RemoteClipboardWatcher(pasteboard, activity: activity)
        watcher.onChange = { [weak self] in self?.changed($0) }
    }

    /// 能同步的对端变了。
    func setPeers(_ clients: [UUID: RemoteMacClient]) {
        guard clients.count != peers.count || clients.contains(where: { peers[$0.key]?.isAttached(to: $0.value) != true }) else { return }
        let wasIdle = peers.isEmpty
        let old = peers
        peers = clients.mapValues { RemoteShareController.attached(to: $0) }
        for share in old.values where !peers.values.contains(where: { $0 === share }) { share.isClipboardSynced = false }
        peers.values.forEach { $0.isClipboardSynced = true }
        guard !peers.isEmpty else {
            if !wasIdle { stop() }
            return
        }
        if wasIdle { start() }
        report(note)
    }

    private var note: RemoteClipboardSyncNote {
        RemoteClipboardSyncNote(peers: peers.keys.sorted { $0.uuidString < $1.uuidString }, change: last.change, copiedAt: last.copiedAt)
    }

    private func start() {
        let resumes = stoppedAt.map { ContinuousClock.now - $0 < Self.resumeWindow } ?? false
        if !resumes { last = (pasteboard.changeCount, 0) }
        watcher.start(seen: last.change)
        // 换到另一个 App 时多看一眼：不等下一拍。
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [watcher] _ in
                MainActor.assumeIsolated { watcher.look() }
            }
        watchOwnPaste()
    }

    private func stop() {
        watcher.stop()
        stoppedAt = .now
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
        pasteMonitor = nil
        report(nil)
    }

    private func changed(_ change: RemoteClipboardWatcher.Change) {
        guard !peers.isEmpty else { return }
        // 互传放进来的、接力送来的：不是本机的人刚拷的。
        guard !change.types.contains(SharePasteboard.marker.rawValue),
              !change.types.contains(RemoteSystemClipboard.remoteClipboardType) else {
            last.change = change.count
            return
        }
        last = (change.count, change.copiedAt)
        report(note)
        // 密码之类标成机密的：不推，对面的剪贴板也不动。
        guard RemoteShareClipboard.isShareable(types: change.types) else { return }
        Task {
            do {
                let copy = try await load(change)
                guard last.change == change.count else { return }
                if copy == nil { AppLogger.info("跨屏剪贴板：这次拷贝里没有能同步的内容", category: RemoteLog.category) }
                peers.values.forEach { $0.sync(copy, change: change.count, copiedAt: change.copiedAt) }
            } catch {
                guard last.change == change.count else { return }
                AppLogger.notice("跨屏剪贴板：这次拷贝没有同步：\(RemoteShareFailure.message(error))", category: RemoteLog.category)
                peers.values.forEach { $0.sync(nil, change: change.count, copiedAt: change.copiedAt) }
            }
        }
    }

    /// 这次拷贝的内容。nil = 里面没有能送的（只有那个 App 自己的私有格式），或已经又换了。
    private func load(_ change: RemoteClipboardWatcher.Change) async throws -> RemoteClipboardCopy? {
        if change.types.contains(NSPasteboard.PasteboardType.fileURL.rawValue) { return try await files() }
        let folder = self.folder
        // 有文字又有图片的（表格、网页里拷的）归文字。
        if !change.types.contains(RemoteClipboardContents.string), let type = RemoteShareClipboard.imageTypes.first(where: change.types.contains) {
            guard let data = await reader.read(change.count, [type])?.first?[type], !data.isEmpty else { return nil }
            let item = RemoteShareItem(name: RemoteShareClipboard.imageFileName(type: type), kind: .image, size: Int64(data.count), type: type)
            return try await .kept(item, data: data, in: folder)
        }
        guard let items = await reader.read(change.count, RemoteClipboardContents.types) else { return nil }
        let contents = RemoteClipboardContents(items: items), size = contents.bytes
        if size <= RemoteClipboardContents.inlineLimit { return .contents(contents) }
        guard size <= RemoteClipboardContents.limit, let packed = SharePasteboard.pack(items) else { throw RemoteShareFileError.overQuota }
        let item = RemoteShareItem(name: "clipboard.plist", kind: .contents, size: Int64(size), layout: contents.layout)
        return try await .kept(item, data: packed, in: folder)
    }

    /// 选中这么多样以内就在主线程上读：读完系统才给本进程开这些文件的权限，不能请别的进程代读，一样约 0.1 毫秒。
    private static let mainThreadFiles = 100

    private func files() async throws -> RemoteClipboardCopy? {
        let content: RemoteShareContent?
        if pasteboard.pasteboardItems?.count ?? 0 <= Self.mainThreadFiles {
            content = RemoteShareClipboard.content(of: pasteboard)
        } else {
            let name = pasteboard.name
            content = await Task.detached(priority: .userInitiated) { RemoteShareClipboard.content(of: NSPasteboard(name: name)) }.value
        }
        guard case .files(let urls) = content else { return nil }
        guard urls.count <= RemoteShareOffer.maxItems else { throw RemoteShareFileError.tooManySelected }
        let source = try await Task.detached(priority: .userInitiated) { try RemoteShareSource.complete(urls: urls) }.value
        let kept = source.readable
        // 对面按报过去的顺序认第几个：少了一个就对不上了，所以一个都不能少。
        return .offer(items: source.items, skipped: source.unreadable.count) { try RemoteShareSource.complete(urls: kept, exact: true) }
    }

    // MARK: - 粘贴到 uTerm 自己的窗口

    /// 对面拷贝的文件、大图只放了承诺；uTerm 自己的终端在主线程上直接读剪贴板，取多久就卡多久。先请辅助程序读一遍，
    /// 等内容取好了再把按键放回去。
    private func watchOwnPaste() {
        guard pasteMonitor == nil, pasteboard.name == .general else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard RemoteShareController.isOwnPaste(event), let self, let change = self.unfetched else { return event }
            self.warmed = change
            let types = (self.pasteboard.types ?? []).filter { $0 != SharePasteboard.marker && $0 != SharePasteboard.transient }
            Task {
                if let type = types.first { _ = await self.reader.read(change, [type.rawValue]) }
                NSApp.postEvent(event, atStart: false)
            }
            return nil
        }
    }

    /// 剪贴板里是对面那份、内容还没取过：回它的版本号。
    private var unfetched: Int? {
        let change = pasteboard.changeCount
        guard change != warmed, let types = pasteboard.types, types.contains(SharePasteboard.marker), types.contains(SharePasteboard.transient),
              !RemoteShareController.owns(pasteboard.string(forType: SharePasteboard.marker)) else { return nil }
        return change
    }
}

/// 一次拷贝要送过去的东西。
nonisolated enum RemoteClipboardCopy: Sendable {
    /// 整份随消息发。
    case contents(RemoteClipboardContents)
    /// 只报有什么，对面要时再给。
    case offer(items: [RemoteShareItem], skipped: Int, make: @Sendable () throws -> RemoteShareSource)

    /// 图片、大段文字：先落成临时文件，之后剪贴板换了什么都给得出来。
    static func kept(_ item: RemoteShareItem, data: Data, in folder: URL) async throws -> RemoteClipboardCopy {
        let source = try await Task.detached(priority: .userInitiated) { try RemoteShareSource.image(named: item.name, data: data, in: folder) }.value
        return .offer(items: [item], skipped: 0) { source }
    }
}

/// 看着剪贴板的版本号。系统没有「剪贴板变了」的通知，只能隔一会儿看一眼（一眼约 20 微秒，内容不碰）。在主线程上看：
/// 剪贴板对象不能和 AppKit 在两个线程上一起用（见 `SharePasteboardRead`）。
///
/// 隔多久看人：正按着 ⌘ 时最勤（多半就是 ⌘C），在用键鼠时一秒十次，停手了就稀，离开了更稀。不需要任何授权。
@MainActor
final class RemoteClipboardWatcher {
    nonisolated struct Change: Sendable {
        var count: Int
        var types: [String]
        /// 头一次看见的时刻（Unix 毫秒）。
        var copiedAt: Int64
    }

    nonisolated struct Activity: Sendable {
        /// 键盘鼠标多久没动了（秒）。
        var idle: @Sendable () -> Double
        var isCommandDown: @Sendable () -> Bool

        static let live = Activity(
            idle: { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) },
            isCommandDown: { CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand) })
    }

    static let settleGap: TimeInterval = 0.01
    static let commandGap: TimeInterval = 0.015
    static let activeGap: TimeInterval = 0.1
    static let idleGap: TimeInterval = 0.5
    static let awayGap: TimeInterval = 2
    /// 松开 ⌘ 之后再勤看这么久：App 收到按键到写好剪贴板要一会儿。
    static let commandTail: TimeInterval = 0.5
    /// 清空了却还没写进去：等它写，过了这么久才当作真的清空了。
    static let emptyLimit: TimeInterval = 2
    /// 报过之后再留意这么久：有的 App 隔一会儿才放完其余几种，那时版本号不变。多出来了就当同一次拷贝再报一遍。
    static let growLimit: TimeInterval = 1

    var onChange: (@MainActor (Change) -> Void)?
    private let activity: Activity
    private let board: NSPasteboard
    private var timer: DispatchSourceTimer?
    private var seen = 0
    /// 正在写的那一次：类型还在变。写剪贴板的 App 先清空再一种一种地放，中途去读就少几种。
    private var settling: Change?
    private var reported: Change?
    private var fastUntil = 0.0
    /// 看了几眼、一共花了多少 CPU（探针读）。
    private(set) var looks = 0
    private(set) var cpuNanos: UInt64 = 0

    init(_ board: NSPasteboard, activity: Activity = .live) {
        self.board = board
        self.activity = activity
    }

    func start(seen: Int) {
        guard timer == nil else { return }
        self.seen = seen
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        timer.schedule(deadline: .now())
        timer.activate()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
        settling = nil
        reported = nil
    }

    /// 现在就看一眼。
    func look() { if timer != nil { tick() } }

    private func tick() {
        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        defer { cpuNanos &+= clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- started }
        check()
        let gap = nextGap()
        timer?.schedule(deadline: .now() + gap, leeway: gap < Self.activeGap ? .milliseconds(1) : .milliseconds(Int(gap * 100)))
    }

    private func check() {
        looks &+= 1
        let count = board.changeCount
        if count == seen {
            settling = settling?.count == count ? settling : nil
            guard let last = reported else { return }
            guard RemoteCopyTime.now() - last.copiedAt < Int64(Self.growLimit * 1000) else { return reported = nil }
        }
        let types = board.types?.map(\.rawValue) ?? []
        let known = [settling, reported].compactMap(\.self).first { $0.count == count }
        if count == seen, known?.types == types, settling == nil { return }
        guard let held = settling, held.count == count, held.types == types else {
            settling = Change(count: count, types: types, copiedAt: known?.copiedAt ?? RemoteCopyTime.now())
            return
        }
        if types.isEmpty, RemoteCopyTime.now() - held.copiedAt < Int64(Self.emptyLimit * 1000) { return }
        settling = nil
        seen = count
        reported = types.isEmpty ? nil : held
        if !types.isEmpty { onChange?(held) }
    }

    private func nextGap() -> TimeInterval {
        if settling != nil { return Self.settleGap }
        let now = ProcessInfo.processInfo.systemUptime
        if activity.isCommandDown() { fastUntil = now + Self.commandTail }
        if now < fastUntil { return Self.commandGap }
        let idle = activity.idle()
        return idle < 2 ? Self.activeGap : idle < 60 ? Self.idleGap : Self.awayGap
    }
}
