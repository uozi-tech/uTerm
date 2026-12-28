#if os(macOS)
import AppKit
import CoreGraphics
import Foundation
import os

/// 跨屏桥接在被控端和系统打交道的那些事：挪窗口、动指针、吞键鼠、存盘。
/// 生产用 `live`；测试换成记录器，不真的动窗口和指针。
struct RemoteScreenBridgeHostSystem {
    var screens: @MainActor () -> [RemoteScreenBounds]
    /// 指针此刻的全局 CG 坐标。
    var pointer: @MainActor () -> CGPoint?
    /// 按着的鼠标键（位图，第 0 位是左键）。
    var pressedButtons: @MainActor () -> Int
    /// 锁着屏，或者会话不在前台（快速切换到了别的用户）：键鼠都在系统的登录界面手里。
    var isSessionAway: @MainActor () -> Bool
    /// 锁屏、睡眠、切走用户时调 `onAway`。放掉返回的对象就不再听。
    var watchSession: @MainActor (_ onAway: @escaping @MainActor () -> Void) -> AnyObject
    /// 屏幕上最前面的在前。
    var onScreenWindows: @MainActor () -> [RemoteDesktopWindows.Entry]
    var window: @MainActor (UInt32) -> RemoteDesktopWindows.Entry?
    /// 停泊到屏幕外角。
    var park: @MainActor (_ id: UInt32, _ avoiding: RemoteScreenEdge) async -> Bool
    /// 停泊着的窗口在外角原地改尺寸，返回改完它在哪儿。
    var resizeParked: @MainActor (_ id: UInt32, _ size: CGSize, _ avoiding: RemoteScreenEdge) async -> CGRect?
    /// 挪回屏幕上。`settles`：最终落位（要等它停稳、没到位就再设一次）；露头时为 false，只写一次。
    var place: @MainActor (_ id: UInt32, _ frame: CGRect, _ settles: Bool) async -> Bool
    /// 进程要退了：当场把窗口都放回去，最多等 `limit` 秒。返回确认放回去了的。
    var placeNow: @MainActor (_ windows: [UInt32: CGRect], _ limit: TimeInterval) -> Set<UInt32>
    var raise: @Sendable (UInt32) -> Bool
    /// 仅抬高窗口 Z 序但不激活所属 App（归还露头时用，避免未松手就抢占源 Mac 焦点或弹出气泡）。
    var raiseWithoutActivating: @Sendable (UInt32) -> Bool = { _ in true }
    /// 拖拽靠近接缝时后台预热窗口的 AX 移动缓存，缩短松手停泊耗时。
    var prewarmWindow: @Sendable (UInt32) -> Void = { _ in }
    var isTopmost: @Sendable (UInt32) -> Bool
    var yieldFocus: @MainActor (_ id: UInt32, _ pid: pid_t, _ excluding: Set<UInt32>) -> Void
    /// 窗口正在归还：几秒内别因为远端失焦去撤它的激活态。这是进程级的登记，测试里不能真写，否则会漏到同进程的别的用例。
    var keepActive: @MainActor (UInt32) -> Void
    var warpPointer: @MainActor (CGPoint) -> Void
    /// false：鼠标照常报位移，但不带动指针。
    var setPointerFollowsMouse: @MainActor (Bool) -> Void
    var cursorHider: RemoteScreenBridgeGlobalCursorHider
    /// 截住按着左键的移动（对端注入的除外），位移交给 `onMove`；同时把松手与漂移的隐藏光标钉在 `heldAt`。没截上返回 nil。
    var holdDrag: @MainActor (_ heldAt: CGPoint, _ onMove: @escaping @Sendable (CGPoint) -> Void) -> (any RemoteScreenBridgeRelayTapping)?
    /// 跨屏拖窗过缝后，向本机 WindowServer / WindowManager 补发内缩回撤拖拽帧，立即退出边缘贴边分屏与换桌面热区。
    var retreatWindowDrag: @MainActor (_ from: CGPoint, _ to: CGPoint, _ mouseEventNumber: Int64?) -> Void = { _, _, _ in }
    var makeTap: @MainActor (_ onEvent: @escaping @Sendable (RemoteScreenBridgePointerEvent) -> Void,
                             _ onEscape: @escaping @Sendable () -> Void) -> any RemoteScreenBridgeRelayTapping
    /// 在屏幕上给用户看一句话（几秒后自己消失）。
    var notify: @MainActor (_ message: String, _ screen: CGRect) -> Void
    var ledger: RemoteScreenBridgeLedger
    /// 装不装全局鼠标监视、接缝光带。
    var watchesInput = true
    /// 交接后这么久对端还没开始看这个窗口，就当它开窗失败，把窗口收回来。
    var handoffDeadline: Duration = .seconds(8)
    /// 问对端「能不能接管」最多等多久。
    var relayReplyDeadline: Duration = .seconds(1)
    var relayAckDeadline: Duration = RemoteScreenBridgeRelayOutbox.ackDeadline
    /// 拖放剪贴板的版本号：系统的拖放一开始就换一个，拖窗口、框选都不动它。
    var dragChange: @MainActor () -> Int = { 0 }
    var dragTypes: @MainActor () -> [String] = { [] }
    /// 手指还按着左键（看硬件，不看系统以为的：我们替用户松开过）。
    var isLeftButtonHeld: @MainActor () -> Bool = { false }
    var makeDropCatcher: @MainActor (_ point: CGPoint, _ onEvent: @escaping @MainActor (RemoteScreenBridgeDropEvent) -> Void)
        -> (any RemoteScreenBridgeDropCatching)? = { _, _ in nil }
    /// 面板放好之后，系统多久还没把它认作目标就算了；补了松手之后多久还没收到也算了。
    var dropDeadline: Duration = .seconds(1)
    /// 空闲心跳间隔（nil = 不发主动心跳；生产默认 2 秒，对端静默时无需用户移动也能自动归还键鼠）。
    var relayKeepaliveInterval: Duration? = nil

    static let live = RemoteScreenBridgeHostSystem(
        screens: { RemoteScreenBridgeGeometry.physicalScreens() },
        pointer: {
            guard let primaryHeight = NSScreen.screens.first?.frame.height, primaryHeight > 0 else { return nil }
            let location = NSEvent.mouseLocation
            return CGPoint(x: location.x, y: primaryHeight - location.y)
        },
        pressedButtons: { NSEvent.pressedMouseButtons },
        isSessionAway: { RemoteScreenLock.isLocked() || !RemoteScreenLock.isOnConsole() },
        watchSession: { RemoteScreenBridgeSessionWatch(onAway: $0) },
        onScreenWindows: { RemoteDesktopWindows.onScreenEntries() },
        window: { RemoteDesktopWindows.entry(id: $0) },
        park: { await RemoteWindowStage.stageForBridge(id: $0, avoiding: $1) != nil },
        resizeParked: { id, size, edge in
            guard let parked = RemoteScreenBridgeGeometry.parkedFrame(
                windowSize: size, screens: RemoteScreenBridgeGeometry.physicalScreens().map(\.frame), avoiding: edge) else { return nil }
            return await Task.detached(priority: .high) {
                _ = RemoteDesktopWindows.quickMove(id: id, frame: parked)
                return RemoteDesktopWindows.entry(id: id)?.bounds ?? parked
            }.value
        },
        place: { await RemoteWindowStage.unstageFromBridge(id: $0, to: $1, releaseStage: $2) },
        placeNow: Self.placeNow,
        raise: { RemoteDesktopWindows.raise(id: $0, activates: true) },
        raiseWithoutActivating: { RemoteDesktopWindows.raise(id: $0, activates: false) },
        prewarmWindow: { id in
            DispatchQueue.global(qos: .userInteractive).async {
                RemoteDesktopWindows.prewarmMoveCache(id: id)
            }
        },
        isTopmost: { RemoteDesktopWindows.isTopmostStandardWindow(id: $0) },
        yieldFocus: { RemoteDesktopWindows.yieldFocusFromParkedWindow(id: $0, pid: $1, excluding: $2) },
        keepActive: { RemoteWindowInputTarget.suppressDeactivation(forWindowID: $0) },
        warpPointer: { RemoteScreenBridgeCursor.warp(toGlobalCG: $0) },
        setPointerFollowsMouse: { CGAssociateMouseAndMouseCursorPosition($0 ? 1 : 0) },
        cursorHider: .shared,
        holdDrag: { heldAt, onMove in
            let tap = RemoteScreenBridgeEventTap(
                scope: .leftDrag(heldAt: heldAt),
                onEvent: { onMove(CGPoint(x: $0.deltaX, y: $0.deltaY)) },
                onEscape: {}
            )
            return tap.start() ? tap : nil
        },
        retreatWindowDrag: { from, to, mouseEventNumber in
            RemoteScreenBridgeEventTap.postDragRetreat(from: from, to: to, mouseEventNumber: mouseEventNumber)
        },
        makeTap: { RemoteScreenBridgeEventTap(onEvent: $0, onEscape: $1) },
        notify: { RemoteScreenBridgeNoticePanel.shared.show($0, on: $1) },
        ledger: RemoteScreenBridgeLedger(),
        dragChange: { NSPasteboard(name: .drag).changeCount },
        dragTypes: { NSPasteboard(name: .drag).types?.map(\.rawValue) ?? [] },
        isLeftButtonHeld: { CGEventSource.buttonState(.hidSystemState, button: .left) },
        makeDropCatcher: { RemoteScreenBridgeDropCatcher(at: $0, onEvent: $1) },
        relayKeepaliveInterval: RemoteScreenBridgeRelayOutbox.defaultKeepaliveInterval)

    /// 辅助功能调用要等对方 App 回话（一个最多 1 秒）：各窗口并行，到点就走，没放回去的靠 `ledger` 下次启动找回。
    private static func placeNow(_ windows: [UInt32: CGRect], limit: TimeInterval) -> Set<UInt32> {
        let done = OSAllocatedUnfairLock<Set<UInt32>>(initialState: [])
        let group = DispatchGroup()
        for (id, frame) in windows {
            // 本进程自己的窗口：`quickMove` 会同步跳主线程，而主线程正等在这里，所以直接在这儿改。
            if let own = NSApp.window(withWindowNumber: Int(id)) {
                let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
                own.setFrame(NSRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height), display: true)
                done.withLock { _ = $0.insert(id) }
                continue
            }
            DispatchQueue.global(qos: .userInteractive).async(group: group) {
                if RemoteDesktopWindows.quickMove(id: id, frame: frame) { done.withLock { _ = $0.insert(id) } }
            }
        }
        _ = group.wait(timeout: .now() + limit)
        return done.withLock { $0 }
    }
}

/// 盯着「人暂时用不了这个会话」：锁屏、睡眠、快速切换到别的用户。
@MainActor
final class RemoteScreenBridgeSessionWatch {
    private let observers: [(center: NotificationCenter, token: NSObjectProtocol)]

    init(workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
         distributed: NotificationCenter = DistributedNotificationCenter.default(),
         onAway: @escaping @MainActor () -> Void) {
        let watched: [(NotificationCenter, Notification.Name)] = [
            (distributed, Notification.Name("com.apple.screenIsLocked")),
            (workspace, NSWorkspace.willSleepNotification),
            (workspace, NSWorkspace.sessionDidResignActiveNotification),
        ]
        observers = watched.map { center, name in
            (center, center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { onAway() } })
        }
    }

    isolated deinit { for observer in observers { observer.center.removeObserver(observer.token) } }
}

/// 停泊在屏幕外的窗口与它们的原位，落盘。进程崩了、被结束、退出前没来得及放回去时，下次启动按它找回来。
@MainActor
struct RemoteScreenBridgeLedger {
    struct Record: Codable, Equatable, Sendable {
        var windowID: UInt32
        /// 窗口号在注销 / 重启后会重用：进程号和 App 名都对得上才认。
        var pid: Int32
        var app: String
        var home: CGRect
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = RemoteLocalState.defaults) { self.defaults = defaults }

    var records: [Record] {
        defaults.data(forKey: DefaultsKey.remoteScreenBridgeParkedWindows)
            .flatMap { try? JSONDecoder().decode([Record].self, from: $0) } ?? []
    }

    func note(_ record: Record) {
        save(records.filter { $0.windowID != record.windowID } + [record])
    }

    func forget(_ windowIDs: Set<UInt32>) {
        let kept = records.filter { !windowIDs.contains($0.windowID) }
        if kept.count != records.count { save(kept) }
    }

    private func save(_ records: [Record]) {
        guard !records.isEmpty else { return defaults.removeObject(forKey: DefaultsKey.remoteScreenBridgeParkedWindows) }
        defaults.set(try? JSONEncoder().encode(records), forKey: DefaultsKey.remoteScreenBridgeParkedWindows)
    }
}

/// 「对方不接受键鼠」这类提示：不抢焦点、穿透点击，几秒后自己收起。
@MainActor
final class RemoteScreenBridgeNoticePanel: NSPanel {
    static let shared = RemoteScreenBridgeNoticePanel()
    private static let duration: Duration = .seconds(5)
    private static let maxTextWidth: CGFloat = 360

    private let label = NSTextField(wrappingLabelWithString: "")
    private var hiding: Task<Void, Never>?

    private init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        // 系统的窗口阴影沿轮廓自带一圈深色的线，边框显得很重：阴影和边框都在 `RemoteScreenBridgeNoticeSurface` 里自己画。
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        let surface = RemoteScreenBridgeNoticeSurface()
        let background = surface.background
        label.font = .systemFont(ofSize: 13)
        label.isSelectable = false
        label.preferredMaxLayoutWidth = Self.maxTextWidth
        label.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: background.topAnchor, constant: 12),
            label.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -12),
        ])
        contentView = surface
    }



    /// `screen`：要显示在哪块屏上（全局 CG 坐标）。
    func show(_ message: String, on screen: CGRect) {
        label.stringValue = message
        guard let contentView, let primaryHeight = NSScreen.screens.first?.frame.height else { return }
        let size = contentView.fittingSize
        // 看得见的那块离屏幕顶边 80：面板四周还有一圈画阴影的留白。
        let top = RemoteScreenBridgeNoticeSurface.insets.top
        setFrame(NSRect(x: screen.midX - size.width / 2, y: primaryHeight - screen.minY - 80 - size.height + top,
                        width: size.width, height: size.height), display: true)
        // 文字长短不同，窗口阴影要按新的形状重算。
        invalidateShadow()
        orderFrontRegardless()
        hiding?.cancel()
        hiding = Task { [weak self] in
            guard (try? await Task.sleep(for: Self.duration)) != nil else { return }
            self?.orderOut(nil)
        }
    }
}

/// 屏幕顶部这几种浮层（提示框、互传进度、操作指示条）共用的阴影，浓淡同 uAppKit 下拉面板的浅色档。
/// 放在这里是因为远程控制进程也编这个文件，它不链设计库。
enum RemoteOverlayShadow {
    nonisolated static let opacity = 0.12
    nonisolated static let radius: CGFloat = 12
    nonisolated static let offset: CGFloat = 4
    /// 阴影要在面板里淡完，四周不留够会在窗口边上被截成一个矩形。留 2.5 倍半径、再按偏移往下挪，
    /// 最外一圈的不透明度才降到 1/255 以下（2 倍时还看得出来）。
    nonisolated static let spread = radius * 2.5
    nonisolated static let insets = NSEdgeInsets(top: spread - offset, left: spread, bottom: spread + offset, right: spread)
}

/// 提示框的底：圆角的材质、一圈淡边框，四周留白里画阴影。
final class RemoteScreenBridgeNoticeSurface: NSView {
    static let cornerRadius: CGFloat = 12
    static let insets = RemoteOverlayShadow.insets

    let background = NSVisualEffectView()
    private let border = BorderView()
    private let shadowLayer = CALayer()
    private let shadowMask = CAShapeLayer()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        shadowLayer.shadowColor = .black
        shadowLayer.shadowOpacity = Float(RemoteOverlayShadow.opacity)
        shadowLayer.shadowRadius = RemoteOverlayShadow.radius
        shadowLayer.shadowOffset = CGSize(width: 0, height: -RemoteOverlayShadow.offset)
        // 材质是半透明的：阴影只留在外面，不垫在底下把它压暗。
        shadowMask.fillRule = .evenOdd
        shadowLayer.mask = shadowMask
        layer?.addSublayer(shadowLayer)

        background.material = .hudWindow
        background.state = .active
        // 透出窗口后面的材质由窗口服务器画，图层的圆角裁不到它，四角会露出直角的底：只能用 `maskImage` 裁。
        background.maskImage = Self.roundedMask(radius: Self.cornerRadius)
        for view in [background, border] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.insets.left),
                view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.insets.right),
                view.topAnchor.constraint(equalTo: topAnchor, constant: Self.insets.top),
                view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.insets.bottom),
            ])
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowLayer.frame = bounds
        let shape = CGPath(roundedRect: background.frame, cornerWidth: Self.cornerRadius, cornerHeight: Self.cornerRadius, transform: nil)
        shadowLayer.shadowPath = shape
        let outside = CGMutablePath()
        outside.addRect(bounds)
        outside.addPath(shape)
        shadowMask.frame = bounds
        shadowMask.path = outside
        CATransaction.commit()
    }

    /// 四角固定、中间拉伸的圆角矩形：面板多大都能用同一张。
    private static func roundedMask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    /// 叠在材质上面的边框，颜色随深浅色变。
    private final class BorderView: NSView {
        /// 同设计库的 `UD.border`。
        private static let color = NSColor(name: nil) {
            $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.09) : NSColor(white: 0, alpha: 0.065)
        }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.cornerRadius = RemoteScreenBridgeNoticeSurface.cornerRadius
            layer?.borderWidth = 1
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() { layer?.borderColor = Self.color.cgColor }
    }
}
#endif
