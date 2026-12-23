import AppKit
import UniformTypeIdentifiers

// 拖着文件推过屏幕边缘：把本机这次拖放接下来（被控端）。
//
// 系统的拖放会话出不了这台 Mac。对端答应之后，在指针底下放一小块透明面板当作放下的目标；确认系统已经把它认作目标了，才替
// 用户补一下「松开左键」：这次拖放于是正常结束在面板上，内容交到这里（连同沙盒的读权限），来源 App 也当作放好了。用户手里的
// 左键一直按着，由键鼠中继带去对端，那边另起一次拖放接着走（`RemoteBridgeFileDrop`）。

/// 从本机的拖放里接下来的东西。
enum RemoteBridgedDrag {
    case files([URL], failed: Int)
    /// 不是文件、直接拖着的图。
    case image(type: String, data: Data)

    static let imageTypes = RemoteShareClipboard.imageTypes.map { NSPasteboard.PasteboardType($0) }
    static let types = RemoteShareDragIn.types + imageTypes

    /// 里面有没有文件（「放下时才给」的也算）。
    static func hasFiles(_ types: [String]) -> Bool { RemoteShareDragIn.types.contains { types.contains($0.rawValue) } }

    /// 能不能带过去。从对面拖来的、从远程画面里拖出来的不带：内容本来就在另一台上。
    static func accepts(_ types: [String]) -> Bool {
        !types.contains(SharePasteboard.marker.rawValue) && Self.types.contains { types.contains($0.rawValue) }
    }
}

enum RemoteScreenBridgeDropEvent {
    /// 系统把面板认作这次拖放的目标了。
    case entered
    /// 放下了，内容正在取。
    case taken
    /// 内容。nil = 没取到。
    case content(RemoteBridgedDrag?)
}

/// 指针底下那块接东西的面板。测试换成假的。
@MainActor
protocol RemoteScreenBridgeDropCatching: AnyObject {
    /// 接下来的一次放下是我们补的那一下，收下。在这之前用户自己松手的不收，东西弹回原处。
    func arm()
    func cancel()
}

@MainActor
final class RemoteScreenBridgeDropCatcher: RemoteScreenBridgeDropCatching {
    static let side: CGFloat = 48
    private let panel: NSPanel
    private let view: DropView

    /// `point`：全局 CG 坐标。
    init(at point: CGPoint, onEvent: @escaping @MainActor (RemoteScreenBridgeDropEvent) -> Void) {
        view = DropView(onEvent: onEvent)
        panel = RemoteBridgePanel.make(at: point, side: Self.side)
        panel.contentView = view
        panel.orderFrontRegardless()
    }

    func arm() { view.isArmed = true }

    func cancel() {
        view.onEvent = nil
        panel.orderOut(nil)
    }

    final class DropView: NSView {
        var isArmed = false
        var onEvent: (@MainActor (RemoteScreenBridgeDropEvent) -> Void)?
        private var hasEntered = false

        init(onEvent: @escaping @MainActor (RemoteScreenBridgeDropEvent) -> Void) {
            self.onEvent = onEvent
            super.init(frame: .zero)
            registerForDraggedTypes(RemoteBridgedDrag.types)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) 不用") }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            // 只会挪走、不许拷贝的不接：东西离开了这台 Mac 就没有「挪」的说法。
            guard sender.draggingSourceOperationMask.contains(.copy),
                  RemoteBridgedDrag.accepts(sender.draggingPasteboard.types?.map(\.rawValue) ?? []) else { return [] }
            if !hasEntered {
                hasEntered = true
                onEvent?(.entered)
            }
            return .copy
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard isArmed, let onEvent else { return false }
            isArmed = false
            defer { window?.orderOut(nil) }
            onEvent(.taken)
            let board = sender.draggingPasteboard
            // 拿着 `onEvent`：「放下时才给」的可能过几秒才齐，那时面板早撤了。
            if RemoteShareDragIn.read(sender, folder: RemoteShareHost.defaultFolder,
                                      deliver: { onEvent(.content($0.isEmpty ? nil : .files($0, failed: $1))) }) { return true }
            guard let type = board.availableType(from: RemoteBridgedDrag.imageTypes), let data = board.data(forType: type), !data.isEmpty else {
                onEvent(.content(nil))
                return false
            }
            onEvent(.content(.image(type: type.rawValue, data: data)))
            return true
        }
    }
}

/// 看不见、不抢焦点、又接得到鼠标的小面板。两端都用。
@MainActor
enum RemoteBridgePanel {
    static func make(at point: CGPoint, side: CGFloat) -> NSPanel {
        let panel = NSPanel(contentRect: frame(at: point, side: side), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.isOpaque = false
        // 全透明的地方鼠标会穿过去。
        panel.backgroundColor = NSColor(white: 0.5, alpha: 0.02)
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }

    /// 全局 CG 坐标的一点换成以它为中心的 AppKit 框。
    static func frame(at point: CGPoint, side: CGFloat, primaryHeight: CGFloat = NSScreen.screens.first?.frame.height ?? 0) -> NSRect {
        NSRect(x: point.x - side / 2, y: primaryHeight - point.y - side / 2, width: side, height: side)
    }
}
