import AppKit
import Foundation

/// 另一台 Mac 上拖着的文件推过屏幕边缘来了：在本机接着拖（主控端）。
///
/// 拖放会话要由有窗口的进程起，内容又要从那台 Mac 取，两样都在 uTerm 主程序里，所以由它来起。落点先放一小块透明面板接住
/// 左键（注入的，或收回键鼠之后用户自己还按着的），内容报到了就从面板上起一次系统拖放，之后跟着鼠标走，松手时由指针底下的
/// App 收。
///
/// 先花一点时间把内容取回来：赶得上就给真的文件，哪个 App 都认；赶不上（大文件）就给「放下时才取」的，访达、邮件这些认，
/// 有的 App 不认。
@MainActor
final class RemoteBridgeFileDrop {
    /// 最多等内容这么久再起拖放。局域网上够几十 MB，雷电上够几百 MB。
    static let headStart: Duration = .milliseconds(300)

    let session: UInt32
    private let share: RemoteShareController
    private let stage: any RemoteBridgeDragStaging
    private let headStart: Duration
    private let onOver: @MainActor () -> Void
    private var offer: RemoteShareOffer?
    /// 左键已经按在面板上。
    private(set) var isUnderway = false
    private var isOver = false
    /// 不要了：之后松在哪儿都不算放下。
    private var isCancelled = false

    init(session: UInt32, share: RemoteShareController, stage: any RemoteBridgeDragStaging,
         headStart: Duration = RemoteBridgeFileDrop.headStart, onOver: @escaping @MainActor () -> Void) {
        self.session = session
        self.share = share
        self.stage = stage
        self.headStart = headStart
        self.onOver = onOver
        share.onBridgedDrag = { [weak self] in self?.receive($0) }
    }

    /// `point`：全局 CG 坐标，左键将要按下的地方。
    func present(at point: CGPoint) {
        stage.present(at: point) { [weak self] event in
            guard let self, !self.isOver else { return }
            switch event {
            case .pressed:
                self.isUnderway = true
            case .released:
                // 内容还没报到（来源 App 现做的、要从 iCloud 下的）手就松了。
                self.share.note(String(localized: "内容还没准备好就松手了，没有放下，请再拖一次"))
                self.finish(dropped: false)
            }
        }
    }

    /// 推回去了、断了、锁屏了、那台 Mac 不送了。放下之后再调不影响正在取的。
    func cancel() {
        guard !isOver else { return }
        isCancelled = true
        finish(dropped: false)
    }

    private func receive(_ offer: RemoteShareOffer) {
        guard offer.bridge == session, self.offer == nil, !isOver else { return }
        self.offer = offer
        Task { [self] in
            let ready = await share.fetchedEarly(offer, within: headStart)
            guard !isOver else { return }
            guard isUnderway else { return finish(dropped: false) }
            let writers = ready.map { $0.map(Self.item(for:)) } ?? share.promisedItems(offer).map { ($0, $0.icon) }
            let began = stage.begin(writers, allows: { [weak self] in self?.isCancelled == false }) { [self] dropped in
                if !isOver { finish(dropped: dropped) }
            }
            if !began { finish(dropped: false) }
        }
    }

    private func finish(dropped: Bool) {
        isOver = true
        share.onBridgedDrag = nil
        stage.dismiss()
        if let offer { share.bridgedDragEnded(offer, dropped: dropped) }
        onOver()
    }

    private static func item(for file: URL) -> (writer: any NSPasteboardWriting, icon: NSImage) {
        let item = NSPasteboardItem()
        item.setString(file.absoluteString, forType: .fileURL)
        item.setString("drag", forType: SharePasteboard.marker)
        return (item, NSWorkspace.shared.icon(forFile: file.path))
    }
}

enum RemoteBridgeStageEvent { case pressed, released }

/// 接左键、起拖放的那块面板。测试换成假的，不真的起系统拖放。
@MainActor
protocol RemoteBridgeDragStaging: AnyObject {
    func present(at point: CGPoint, onEvent: @escaping @MainActor (RemoteBridgeStageEvent) -> Void)
    /// 从按着的左键起一次拖放。`ended`：放下了没有。
    func begin(_ items: [(writer: any NSPasteboardWriting, icon: NSImage)], allows: @escaping @MainActor () -> Bool,
               ended: @escaping @MainActor (Bool) -> Void) -> Bool
    func dismiss()
}

@MainActor
final class RemoteBridgeDragStage: RemoteBridgeDragStaging {
    static let side: CGFloat = 64
    private var panel: NSPanel?
    private let view = PressView()

    func present(at point: CGPoint, onEvent: @escaping @MainActor (RemoteBridgeStageEvent) -> Void) {
        view.onEvent = onEvent
        let panel = RemoteBridgePanel.make(at: point, side: Self.side)
        panel.contentView = view
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func begin(_ items: [(writer: any NSPasteboardWriting, icon: NSImage)], allows: @escaping @MainActor () -> Bool,
               ended: @escaping @MainActor (Bool) -> Void) -> Bool {
        guard let event = view.lastEvent, let panel else { return false }
        let session = RemoteShareDragSource.begin(items, from: view, event: event, allows: allows) { ended(!$0.isEmpty) }
        // 没放成不演「飞回去」：起点不是它真正的来处。
        session.animatesToStartingPositionsOnCancelOrFail = false
        // 让开，别挡着底下的 App 当目标。面板要留着：它是这次拖放的来源。
        panel.ignoresMouseEvents = true
        panel.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        return true
    }

    func dismiss() {
        view.onEvent = nil
        panel?.orderOut(nil)
        panel = nil
    }

    final class PressView: NSView {
        var onEvent: (@MainActor (RemoteBridgeStageEvent) -> Void)?
        /// 起拖放要一个真的左键事件。
        private(set) var lastEvent: NSEvent?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            lastEvent = event
            onEvent?(.pressed)
        }
        override func mouseDragged(with event: NSEvent) { lastEvent = event }
        override func mouseUp(with event: NSEvent) { onEvent?(.released) }
    }
}
