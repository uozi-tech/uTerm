#if os(macOS)
import AppKit
import CoreGraphics
import Darwin
import Foundation
import Observation

// MARK: - 双机跨屏拖拽窗口协议与四向几何模型

/// 对端 Mac 屏幕相对本机接缝物理屏幕的四向方位。
nonisolated enum RemoteScreenEdge: String, Codable, CaseIterable, Hashable, Sendable {
    case left
    case right
    case top
    case bottom

    var opposite: RemoteScreenEdge {
        switch self {
        case .left: .right
        case .right: .left
        case .top: .bottom
        case .bottom: .top
        }
    }

    var isHorizontal: Bool { self == .left || self == .right }

    var shortLabel: String {
        switch self {
        case .left: String(localized: "左侧", comment: "跨屏拖拽窗口：对方屏幕在本机左侧")
        case .right: String(localized: "右侧", comment: "跨屏拖拽窗口：对方屏幕在本机右侧")
        case .top: String(localized: "上方", comment: "跨屏拖拽窗口：对方屏幕在本机上方")
        case .bottom: String(localized: "下方", comment: "跨屏拖拽窗口：对方屏幕在本机下方")
        }
    }
}

/// 单块物理屏幕的规范几何（CG 全局坐标：主屏左上角为原点，单位：点）。
nonisolated struct RemoteScreenBounds: Codable, Equatable, Sendable {
    var frame: CGRect
    /// 可用区（扣除菜单栏与程序坞），CG 全局坐标。
    var visibleFrame: CGRect

    /// 归一化到 `(0, 0)` 原点的可用区（用于跨机同步，不依赖对端本机多屏绝对坐标）。
    var normalizedVisibleRect: CGRect {
        CGRect(x: visibleFrame.minX - frame.minX,
               y: visibleFrame.minY - frame.minY,
               width: visibleFrame.width,
               height: visibleFrame.height)
    }

    static func normalized(width: Double, height: Double, visibleRect: CGRect) -> RemoteScreenBounds {
        let w = max(320, width)
        let h = max(240, height)
        let frame = CGRect(x: 0, y: 0, width: w, height: h)
        let vis = visibleRect.isEmpty
            ? CGRect(x: 0, y: 25, width: w, height: max(200, h - 25))
            : visibleRect.intersection(frame)
        return RemoteScreenBounds(frame: frame, visibleFrame: vis.isEmpty ? frame : vis)
    }
}

/// 对端报来的数值的上限。坐标、位移、尺寸来自另一台 Mac 的 JSON，一律先验有限、夹住再用：
/// 直接转整数的话，一个 1e300 就能让进程当场中断。
nonisolated enum RemoteScreenBridgeLimits {
    static let coordinate = 100_000.0
    static let delta = 10_000.0
    static let size = 20_000.0
    static let clickCount = 1...16
    /// CoreGraphics 最多认 32 个鼠标键。
    static let maxButton: UInt8 = 31
    static let maxKeyCode: UInt16 = 0xFF
    static let modifiers: UInt64 = 0x00FF_FFFF
    static let textLength = 512

    /// 不是有限数返回 nil，否则夹在 ±`limit` 里。
    static func clamped(_ value: Double, _ limit: Double) -> Double? {
        value.isFinite ? min(max(value, -limit), limit) : nil
    }

    static func clamped(_ point: CGPoint) -> CGPoint? {
        guard let x = clamped(point.x, coordinate), let y = clamped(point.y, coordinate) else { return nil }
        return CGPoint(x: x, y: y)
    }

    static func clamped(_ rect: CGRect) -> CGRect? {
        guard let origin = clamped(rect.origin), rect.size.width.isFinite, rect.size.height.isFinite else { return nil }
        return CGRect(origin: origin, size: CGSize(width: min(max(rect.size.width, 0), size),
                                                   height: min(max(rect.size.height, 0), size)))
    }
}

/// 本机针对某台已配对 Mac 保存的跨屏拖拽配置。
nonisolated struct RemoteScreenBridgeConfig: Codable, Equatable, Sendable {
    /// 本机的开关，默认开。只在本机界面上改，对端同步过来的消息不动它。
    var enabled: Bool = true
    /// 对端那边把跨屏关了（94 号消息报来的）：双向都停，等对端重新打开。
    var isOffOnPeer: Bool = false
    /// 本机视角下「对方屏幕在我哪一侧」。
    var peerEdge: RemoteScreenEdge = .right
    /// 本机视角下对方屏幕相对本机接缝屏左上角的对齐偏移（左右并排为 Δy，上下并排为 Δx，点）。
    var alignmentOffset: Double = 0
    /// 配置最后修改时间（Unix 毫秒），用于双端镜像同步时消解并发修改。0 = 两边都没人摆过。
    var updatedAtMillis: Int64 = 0
    /// 最近一次从对方同步到的对方接缝屏尺寸（点），用于详情页按真实比例画预览与坐标换算。
    var peerScreenWidth: Double? = nil
    var peerScreenHeight: Double? = nil
    var peerVisibleRect: CGRect? = nil

    /// 两边都开着才跨屏。
    var isActive: Bool { enabled && !isOffOnPeer }

    init(enabled: Bool = true,
         isOffOnPeer: Bool = false,
         peerEdge: RemoteScreenEdge = .right,
         alignmentOffset: Double = 0,
         updatedAtMillis: Int64 = 0,
         peerScreenWidth: Double? = nil,
         peerScreenHeight: Double? = nil,
         peerVisibleRect: CGRect? = nil) {
        self.enabled = enabled
        self.isOffOnPeer = isOffOnPeer
        self.peerEdge = peerEdge
        self.alignmentOffset = alignmentOffset
        self.updatedAtMillis = updatedAtMillis
        self.peerScreenWidth = peerScreenWidth
        self.peerScreenHeight = peerScreenHeight
        self.peerVisibleRect = peerVisibleRect
    }

    /// 开关存成 `isOn`，不读旧存档里的 `enabled`：那一版开关默认关、随后又去掉了开关一律写 true，
    /// 存着的 false 分不清是不是用户自己关的，按默认（开）算。
    private enum CodingKeys: String, CodingKey {
        case enabled = "isOn"
        case isOffOnPeer, peerEdge, alignmentOffset, updatedAtMillis, peerScreenWidth, peerScreenHeight, peerVisibleRect
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.isOffOnPeer = try c.decodeIfPresent(Bool.self, forKey: .isOffOnPeer) ?? false
        self.peerEdge = try c.decodeIfPresent(RemoteScreenEdge.self, forKey: .peerEdge) ?? .right
        self.alignmentOffset = try c.decodeIfPresent(Double.self, forKey: .alignmentOffset) ?? 0
        self.updatedAtMillis = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMillis) ?? 0
        self.peerScreenWidth = try c.decodeIfPresent(Double.self, forKey: .peerScreenWidth)
        self.peerScreenHeight = try c.decodeIfPresent(Double.self, forKey: .peerScreenHeight)
        self.peerVisibleRect = try c.decodeIfPresent(CGRect.self, forKey: .peerVisibleRect)
    }

    var effectivePeerBounds: RemoteScreenBounds {
        let w = peerScreenWidth ?? 1512
        let h = peerScreenHeight ?? 982
        let vis = peerVisibleRect ?? CGRect(x: 0, y: 32, width: w, height: max(200, h - 32))
        return RemoteScreenBounds.normalized(width: w, height: h, visibleRect: vis)
    }

    /// 方位以谁为准：两边时间相同（包括都没摆过）时听设备 ID 小的那台，两边算出来才一致。
    static func peerWinsTie(local: UUID, peer: UUID) -> Bool { peer.uuidString < local.uuidString }
}

/// 通道 0（94 `screenBridgeSync`）：双向同步跨屏开关、四向方位、对齐偏移与接缝屏尺寸。
nonisolated struct RemoteScreenBridgeSync: Codable, Equatable, Sendable {
    /// 发送方自己的开关。
    var enabled: Bool
    var peerEdge: RemoteScreenEdge
    var alignmentOffset: Double
    var seamScreenWidth: Double
    var seamScreenHeight: Double
    var seamVisibleRect: CGRect
    var updatedAtMillis: Int64
    /// `true` 表示这是应答或只刷新几何，收到的一方不用再回（防乒乓回环）。
    var isGeometryReply: Bool = false
    /// 发送方允不允许接收方的键鼠操作它。只是个告知，好让接收方别去推一扇推不开的门；真正的授权在发送方那头每次现查，
    /// 接收方自己的授权不受它影响。nil = 不知道（远控进程发的、旧版本发的），按没允许算。
    var acceptsPointer: Bool? = nil

    /// 验过、夹住的一份；方位偏移不是数就整条丢掉。`now` 之后的时间戳截到 `now`：对端时钟走快了，不能让它永远说了算。
    func sanitized(nowMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> RemoteScreenBridgeSync? {
        let limits = RemoteScreenBridgeLimits.self
        guard let offset = limits.clamped(alignmentOffset, limits.size), seamScreenWidth.isFinite, seamScreenHeight.isFinite,
              let visible = limits.clamped(seamVisibleRect) else { return nil }
        var next = self
        next.alignmentOffset = offset
        next.seamScreenWidth = min(max(seamScreenWidth, 0), limits.size)
        next.seamScreenHeight = min(max(seamScreenHeight, 0), limits.size)
        next.seamVisibleRect = visible
        next.updatedAtMillis = min(max(updatedAtMillis, 0), nowMillis)
        return next
    }

    /// 将对端发来的视角镜像成本机视角（边取 `.opposite`，偏移取 `-alignmentOffset`）。
    /// 本机的开关不动；方位只在对端的更新、或同时但由它说了算（`peerWinsTie`）时采用。
    func mirroredConfig(previous: RemoteScreenBridgeConfig?, peerWinsTie: Bool) -> RemoteScreenBridgeConfig {
        var next = previous ?? RemoteScreenBridgeConfig()
        next.isOffOnPeer = !enabled
        if updatedAtMillis > next.updatedAtMillis || (updatedAtMillis == next.updatedAtMillis && peerWinsTie) {
            next.peerEdge = peerEdge.opposite
            next.alignmentOffset = -alignmentOffset
            next.updatedAtMillis = updatedAtMillis
        }
        if seamScreenWidth >= 320, seamScreenHeight >= 240 {
            next.peerScreenWidth = seamScreenWidth
            next.peerScreenHeight = seamScreenHeight
            next.peerVisibleRect = seamVisibleRect
        }
        return next
    }
}

/// 通道 0（95 `screenBridgeDrag`）：双向实时跨缝拖拽事件。
nonisolated struct RemoteScreenBridgeDragEvent: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        /// 源 Mac → 目标 Mac：原生窗口进入接缝 48pt 预热区，目标 Mac 静默预起代理窗并跑通 RDMA 首帧。
        case approach
        /// 源 Mac → 目标 Mac：窗口越过接缝实时拼接露头（目标代理窗解除边缘约束按 `projectedFrame` 定位）。
        case peek
        /// 源 Mac → 目标 Mac：松手过界确认交接，源 Mac 将原窗迁入隐藏虚拟屏 Stage，目标代理窗滑入落位。
        case handoffCommit
        /// 源 Mac → 目标 Mac：拖回原屏或未达阈值松手，目标 Mac 静默撤回预热/露头中的代理窗。
        case cancelOutbound

        /// 目标 Mac → 源 Mac：借出的代理窗拖回接缝向源 Mac 露头，源 Mac 实时把原窗从 Stage 挪到物理屏边缘露头。
        case returnPeek
        /// 目标 Mac → 源 Mac：拖回中途又拉回目标屏，源 Mac 将原窗放回 Stage。
        case returnCancel
        /// 目标 Mac → 源 Mac：确认归还，源 Mac 将原窗落位在 `projectedFrame` 并释放 Stage，目标 Mac 关闭代理窗。
        case returnCommit
        /// 双向：一键收回 / 关闭跨屏，把借出的全部窗口归还原位。`windowID` 不为 0 时只收回那一扇。
        case recallAll
        /// 源端 → 目标端：想用源端的键鼠操作目标端（附带目标屏初始落点 `cursorOnPeer` 与 `relaySession`）。
        /// 目标端回 `.pointerRelayAccept` 之前源端照常使用自己的键鼠。
        case pointerRelayStart
        /// 目标端 → 源端：已授权、也注入得进去，从现在起事件走 `RemoteScreenBridgeRelayWire`。
        case pointerRelayAccept
        /// 目标端 → 源端：带「请回一声」的那条事件（`sequence`）已经注入。
        case pointerRelayAlive
        /// 双向：停止中继。目标端回跨时附带 `cursorOnPeer`（源屏重入点），不接受时附带 `relayRefusal`。
        case pointerRelayStop

        // 下面四个只发给声明了 `screen-bridge-files-v1` 的：用对端的键鼠拖着本机的文件，推回它自己的屏幕。
        /// 被操作的一端 → 键鼠所在的一端：拖着文件要过去了（`cursorOnPeer` 是落点）。
        case fileReturnStart
        /// 回话：准备好接了。
        case fileReturnReady
        /// 被操作的一端：东西接下来了，把键鼠收回去，左键照旧按着。
        case fileReturnGo
        /// 双向：不过去了。
        case fileReturnStop
    }

    var windowID: UInt32
    var phase: Phase
    /// 换算到接收方接缝物理屏本地 CG 全局坐标（左上角原点，点）下的窗口矩形。
    var projectedFrame: CGRect
    /// 首次 `approach` / `peek` 附带窗口摘要，目标 Mac 0 RTT 直接创建代理窗。
    var windowSummary: RemoteDesktopWindowSummary? = nil
    /// 单调序号，丢弃乱序旧包。
    var sequence: UInt64
    /// 虚拟指针越过接缝进入目标屏时，指针在目标接缝屏 `(0, 0)` 原点相对 CG 坐标下的实时位置；仍在源屏时为 nil。
    var cursorOnPeer: CGPoint? = nil
    /// 哪一次键鼠中继（`pointerRelay…` 都带）。上一次的回话迟到时靠它认出来。
    var relaySession: UInt32? = nil
    /// `.pointerRelayStop`：不接受的原因（`RemoteScreenBridgeRelayRefusal` 的原始值）。存成字符串：
    /// 将来多出来的原因旧版本也解得开。
    var relayRefusal: String? = nil
    /// `.pointerRelayStart`：左键按着、拖着文件过来的。内容随后由 `RemoteShareOffer.bridge` 报来。
    var carriesFiles: Bool? = nil

    /// 验过、夹住的一份；坐标不是数就整条丢掉。两端收到 95 号都先过这里。
    func sanitized() -> RemoteScreenBridgeDragEvent? {
        let limits = RemoteScreenBridgeLimits.self
        guard let frame = limits.clamped(projectedFrame) else { return nil }
        var next = self
        next.projectedFrame = frame
        if let cursorOnPeer {
            guard let point = limits.clamped(cursorOnPeer) else { return nil }
            next.cursorOnPeer = point
        }
        if var summary = windowSummary {
            guard summary.width.isFinite, summary.height.isFinite else { return nil }
            summary.id = windowID
            summary.width = min(max(summary.width, 0), limits.size)
            summary.height = min(max(summary.height, 0), limits.size)
            summary.app = String(summary.app.prefix(limits.textLength))
            summary.title = String(summary.title.prefix(limits.textLength))
            summary.bundleID = summary.bundleID.map { String($0.prefix(limits.textLength)) }
            next.windowSummary = summary
        }
        return next
    }
}

/// 跨机中继的一次键鼠事件（线格式见 `RemoteScreenBridgeRelayWire`）。
nonisolated struct RemoteScreenBridgePointerEvent: Equatable, Sendable {
    enum Kind: Sendable {
        case move
        case button
        case scroll
        case key
        case flags
        /// 触控板、Magic Mouse 的手势。只发给声明了 `screen-bridge-gestures-v1` 的。
        case gesture
    }

    var kind: Kind
    var deltaX: Double = 0
    var deltaY: Double = 0
    var button: UInt8 = 0
    var down: Bool = false
    var clickCount: Int = 1
    var modifiersRaw: UInt64 = 0
    var scrollDX: Double = 0
    var scrollDY: Double = 0
    var scrollPhaseRaw: UInt32 = 0
    var scrollMomentumRaw: UInt32 = 0
    var scrollPrecise: Bool = true
    var keyCode: UInt16 = 0
    var isRepeat: Bool = false
    /// 整条手势事件（`CGEvent.data`），见 `RemoteScreenBridgeGesture`。
    var gesture = Data()

    /// 注入前的最后一道：位移不是数就丢掉，其余夹在系统认得的范围里。没有这种键的按钮、键码也丢掉。
    func sanitized() -> RemoteScreenBridgePointerEvent? {
        let limits = RemoteScreenBridgeLimits.self
        guard let dx = limits.clamped(deltaX, limits.delta), let dy = limits.clamped(deltaY, limits.delta),
              let sx = limits.clamped(scrollDX, limits.delta), let sy = limits.clamped(scrollDY, limits.delta),
              button <= limits.maxButton, keyCode <= limits.maxKeyCode,
              kind != .gesture || RemoteScreenBridgeGesture.isWellFormed(gesture) else { return nil }
        var next = self
        (next.deltaX, next.deltaY, next.scrollDX, next.scrollDY) = (dx, dy, sx, sy)
        next.clickCount = min(max(clickCount, limits.clickCount.lowerBound), limits.clickCount.upperBound)
        next.modifiersRaw = modifiersRaw & limits.modifiers
        return next
    }

    nonisolated init(
        kind: Kind,
        deltaX: Double = 0,
        deltaY: Double = 0,
        button: UInt8 = 0,
        down: Bool = false,
        clickCount: Int = 1,
        modifiersRaw: UInt64 = 0,
        scrollDX: Double = 0,
        scrollDY: Double = 0,
        scrollPhaseRaw: UInt32 = 0,
        scrollMomentumRaw: UInt32 = 0,
        scrollPrecise: Bool = true,
        keyCode: UInt16 = 0,
        isRepeat: Bool = false,
        gesture: Data = Data()
    ) {
        self.kind = kind
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.button = button
        self.down = down
        self.clickCount = clickCount
        self.modifiersRaw = modifiersRaw
        self.scrollDX = scrollDX
        self.scrollDY = scrollDY
        self.scrollPhaseRaw = scrollPhaseRaw
        self.scrollMomentumRaw = scrollMomentumRaw
        self.scrollPrecise = scrollPrecise
        self.keyCode = keyCode
        self.isRepeat = isRepeat
        self.gesture = gesture
    }
}

/// 本机 `uTerm` → 本机 `uTermRemoteHost`：统一由远控进程单点协调全局光标隐藏/显示与远程驱动状态。
nonisolated struct RemoteScreenBridgeCursorStateUpdate: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable {
        case endRemoteDriven
        case inboundPeekCursor
        case localHandoffLanded
    }

    var action: Action
    var peerID: UUID? = nil
    var point: CGPoint? = nil

    nonisolated init(action: Action, peerID: UUID? = nil, point: CGPoint? = nil) {
        self.action = action
        self.peerID = peerID
        self.point = point
    }
}

/// 本机 `uTerm` → 本机 `uTermRemoteHost`：对端的键鼠要操作本机了，问一句「注入得进去吗」并把指针放到落点。
nonisolated struct RemoteScreenBridgeRemoteDrive: Codable, Equatable, Sendable {
    var peerID: UUID
    var point: CGPoint
}

/// 本机 `uTerm` → 本机 `uTermRemoteHost`：对端拖着文件推回来了，收回键鼠，在 `point`（全局坐标）接着按住左键。
nonisolated struct RemoteScreenBridgeFileReturn: Codable, Equatable, Sendable {
    var peerID: UUID
    var point: CGPoint
    /// false = 只问行不行，先不动。
    var takesBack: Bool
}

/// 本机 `uTerm` → 本机 `uTermRemoteHost`：Flow 2 归还提交时请求启动源侧指针中继。
nonisolated struct RemoteScreenBridgeReturnRelayStart: Codable, Equatable, Sendable {
    var peerID: UUID
    var edge: RemoteScreenEdge
    var seamFrame: CGRect
    var anchorNear: CGPoint
    var initialCursorOnPeer: CGPoint
}

// MARK: - 纯几何换算（100% 离线可单测）

nonisolated enum RemoteScreenBridgeGeometry {
    /// 离接缝这么近开始后台预热对端代理窗与 RDMA 首帧。
    static let approachMargin: CGFloat = 48
    /// 露头超过这么多点即进入实时跨缝拼接。
    static let peekThreshold: CGFloat = 2
    /// 松手提交跨屏的最小露头比例与上限（点）。
    static let commitFraction: CGFloat = 0.35
    static let commitMaxPoints: CGFloat = 180
    /// 光标顶住接缝边缘继续向对端推动这么多点也视为确认跨屏。
    static let commitEdgePushPoints: CGFloat = 48
    /// 松手提交后在目标屏接缝内侧留出的舒适边距（点）。
    static let landingInset: CGFloat = 12
    /// 接缝两端避让死区（点）：避开 macOS 四角触发角（Hot Corners）、程序坞与 WindowManager 贴边分屏角区。
    static let seamCornerGuard: CGFloat = 20
    /// macOS WindowManager 窗口拖拽贴边分屏的边缘软热区宽度（点）。
    static let windowTilingSoftHotzoneSize: CGFloat = 20
    /// macOS WindowManager 快速甩窗分屏（fling-to-tile）的内缩安全距离（点）。
    static let windowTilingFlingInset: CGFloat = 60
    /// 跨屏拖拽中继按住左键时源屏内缩停泊距离（点），严格避开 WindowManager 60 pt 甩窗分屏与程序坞热区。
    static let dragHoldClearance: CGFloat = 64
    /// 键鼠中继停泊在接缝内侧的安全距离（点），避开通用控制 1 pt 热区与 20 pt 边缘软热区。
    static let relayParkClearance: CGFloat = 24

    /// 本机在线物理显示器列表（过滤掉 uTerm 自己建的无头屏 / 窗口舞台 / 扩展虚拟屏）。
    @MainActor
    static func physicalScreens() -> [RemoteScreenBounds] {
        let screens = NSScreen.screens
        guard let primaryHeight = screens.first?.frame.height, primaryHeight > 0 else { return [] }
        var result: [RemoteScreenBounds] = []
        for screen in screens {
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else {
                continue
            }
            if CGDisplayVendorNumber(id) == RemoteHeadlessDisplay.virtualVendor { continue }
            let f = screen.frame
            let v = screen.visibleFrame
            let cgFrame = CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
            let cgVis = CGRect(x: v.minX, y: primaryHeight - v.maxY, width: v.width, height: v.height)
            result.append(RemoteScreenBounds(frame: cgFrame, visibleFrame: cgVis))
        }
        return result
    }

    /// 在多块本机物理屏中挑出负责 `edge` 方向接缝的那一块（例如 `.right` 选最靠右的物理屏）。
    static func seamScreen(for edge: RemoteScreenEdge, in screens: [RemoteScreenBounds]) -> RemoteScreenBounds? {
        guard !screens.isEmpty else { return nil }
        switch edge {
        case .left: return screens.min { $0.frame.minX < $1.frame.minX }
        case .right: return screens.max { $0.frame.maxX < $1.frame.maxX }
        case .top: return screens.min { $0.frame.minY < $1.frame.minY }
        case .bottom: return screens.max { $0.frame.maxY < $1.frame.maxY }
        }
    }

    /// 对方接缝屏在本机坐标系下的虚拟矩形位置。
    static func peerVirtualRect(localScreen: CGRect, peerSize: CGSize,
                                edge: RemoteScreenEdge, alignmentOffset: Double) -> CGRect {
        let off = CGFloat(alignmentOffset)
        switch edge {
        case .right:
            return CGRect(x: localScreen.maxX, y: localScreen.minY + off, width: peerSize.width, height: peerSize.height)
        case .left:
            return CGRect(x: localScreen.minX - peerSize.width, y: localScreen.minY + off, width: peerSize.width, height: peerSize.height)
        case .bottom:
            return CGRect(x: localScreen.minX + off, y: localScreen.maxY, width: peerSize.width, height: peerSize.height)
        case .top:
            return CGRect(x: localScreen.minX + off, y: localScreen.minY - peerSize.height, width: peerSize.width, height: peerSize.height)
        }
    }

    /// 本机坐标下的窗口矩形 → 换算到对方接缝屏自身坐标系（原点为对方接缝屏 `peerOrigin`）下的投影矩形。
    static func projectToPeer(windowFrame: CGRect,
                              localScreen: CGRect,
                              peerScreen: CGRect,
                              edge: RemoteScreenEdge,
                              alignmentOffset: Double) -> CGRect {
        let peerInLocal = peerVirtualRect(localScreen: localScreen, peerSize: peerScreen.size,
                                          edge: edge, alignmentOffset: alignmentOffset)
        return CGRect(
            x: peerScreen.minX + (windowFrame.minX - peerInLocal.minX),
            y: peerScreen.minY + (windowFrame.minY - peerInLocal.minY),
            width: windowFrame.width,
            height: windowFrame.height
        )
    }

    /// 窗口沿 `edge` 方向伸出 `localScreen` 边界的点数（<= 0 表示未越界；正值表示露头量）。
    static func overhang(of windowFrame: CGRect, beyond localScreen: CGRect, edge: RemoteScreenEdge) -> CGFloat {
        switch edge {
        case .right: windowFrame.maxX - localScreen.maxX
        case .left: localScreen.minX - windowFrame.minX
        case .bottom: windowFrame.maxY - localScreen.maxY
        case .top: localScreen.minY - windowFrame.minY
        }
    }

    /// 窗口距 `edge` 接缝边缘的距离（<= 0 表示已触边或越界）。
    static func distanceToEdge(of windowFrame: CGRect, in localScreen: CGRect, edge: RemoteScreenEdge) -> CGFloat {
        -overhang(of: windowFrame, beyond: localScreen, edge: edge)
    }

    /// 指针在垂直于接缝的方向上是否落入两块屏幕的重叠接缝有效段（默认扣除两端 `seamCornerGuard` 触发角死区）。
    static func isWithinSeamSpan(point: CGPoint,
                                 localScreen: CGRect,
                                 peerSize: CGSize,
                                 edge: RemoteScreenEdge,
                                 alignmentOffset: Double,
                                 cornerGuard: CGFloat = seamCornerGuard,
                                 tolerance: CGFloat = 2) -> Bool {
        let peer = peerVirtualRect(localScreen: localScreen, peerSize: peerSize,
                                   edge: edge, alignmentOffset: alignmentOffset)
        let (coord, lo, hi): (CGFloat, CGFloat, CGFloat) = edge.isHorizontal
            ? (point.y, max(localScreen.minY, peer.minY), min(localScreen.maxY, peer.maxY))
            : (point.x, max(localScreen.minX, peer.minX), min(localScreen.maxX, peer.maxX))
        guard hi > lo else { return false }
        let inset = cornerGuard > 0 ? min(cornerGuard, max(0, (hi - lo - 40) * 0.5)) : -tolerance
        return coord >= lo + inset && coord <= hi - inset
    }

    /// 窗口在垂直于接缝的方向上是否与对端屏幕有效接缝段重叠（避免从高度完全错开的盲区误触发）。
    static func overlapsSeamSpan(windowFrame: CGRect, localScreen: CGRect, peerSize: CGSize,
                                 edge: RemoteScreenEdge, alignmentOffset: Double) -> Bool {
        let peerInLocal = peerVirtualRect(localScreen: localScreen, peerSize: peerSize,
                                          edge: edge, alignmentOffset: alignmentOffset)
        if edge.isHorizontal {
            let lo = max(localScreen.minY, peerInLocal.minY)
            let hi = min(localScreen.maxY, peerInLocal.maxY)
            guard hi > lo else { return false }
            let inset = min(seamCornerGuard, max(0, (hi - lo) * 0.25))
            return windowFrame.maxY > lo + inset && windowFrame.minY < hi - inset
        } else {
            let lo = max(localScreen.minX, peerInLocal.minX)
            let hi = min(localScreen.maxX, peerInLocal.maxX)
            guard hi > lo else { return false }
            let inset = min(seamCornerGuard, max(0, (hi - lo) * 0.25))
            return windowFrame.maxX > lo + inset && windowFrame.minX < hi - inset
        }
    }

    /// 接缝边缘光带在本机屏幕上的 CG 坐标矩形（厚度 3 pt）。
    static func seamGlowRect(localScreen: CGRect, peerSize: CGSize,
                             edge: RemoteScreenEdge, alignmentOffset: Double,
                             thickness: CGFloat = 3) -> CGRect? {
        let peerInLocal = peerVirtualRect(localScreen: localScreen, peerSize: peerSize,
                                          edge: edge, alignmentOffset: alignmentOffset)
        switch edge {
        case .right:
            let lo = max(localScreen.minY, peerInLocal.minY)
            let hi = min(localScreen.maxY, peerInLocal.maxY)
            guard hi - lo >= 24 else { return nil }
            return CGRect(x: localScreen.maxX - thickness, y: lo, width: thickness, height: hi - lo)
        case .left:
            let lo = max(localScreen.minY, peerInLocal.minY)
            let hi = min(localScreen.maxY, peerInLocal.maxY)
            guard hi - lo >= 24 else { return nil }
            return CGRect(x: localScreen.minX, y: lo, width: thickness, height: hi - lo)
        case .bottom:
            let lo = max(localScreen.minX, peerInLocal.minX)
            let hi = min(localScreen.maxX, peerInLocal.maxX)
            guard hi - lo >= 24 else { return nil }
            return CGRect(x: lo, y: localScreen.maxY - thickness, width: hi - lo, height: thickness)
        case .top:
            let lo = max(localScreen.minX, peerInLocal.minX)
            let hi = min(localScreen.maxX, peerInLocal.maxX)
            guard hi - lo >= 24 else { return nil }
            return CGRect(x: lo, y: localScreen.minY, width: hi - lo, height: thickness)
        }
    }

    /// 松手时是否应提交跨屏交接。
    static func shouldCommitHandoff(windowSize: CGSize, edge: RemoteScreenEdge,
                                    overhang: CGFloat, edgePush: CGFloat) -> Bool {
        if edgePush >= commitEdgePushPoints { return true }
        let span = edge.isHorizontal ? windowSize.width : windowSize.height
        let needed = min(span * commitFraction, commitMaxPoints)
        return overhang >= max(40, needed)
    }

    /// 松手提交跨屏后，把半露在接缝外的 `projectedFrame` 平滑收进目标屏可用区 `targetVisible` 内部（距接缝内侧 `landingInset`）。
    static func settledLandingFrame(projected: CGRect, enteringFrom edge: RemoteScreenEdge,
                                    targetVisible: CGRect) -> CGRect {
        let w = min(projected.width, targetVisible.width)
        let h = min(projected.height, targetVisible.height)
        var x = projected.minX
        var y = projected.minY
        switch edge {
        case .left:
            x = max(targetVisible.minX + landingInset, x)
        case .right:
            x = min(targetVisible.maxX - w - landingInset, x)
        case .top:
            y = max(targetVisible.minY + landingInset, y)
        case .bottom:
            y = min(targetVisible.maxY - h - landingInset, y)
        }
        x = min(max(targetVisible.minX, x), max(targetVisible.minX, targetVisible.maxX - w))
        y = min(max(targetVisible.minY, y), max(targetVisible.minY, targetVisible.maxY - h))
        return CGRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
    }

    /// 跨屏借出窗口在源 Mac 物理屏外侧角落的停泊矩形（零虚拟屏，不干扰系统通用控制与显示器拓扑）：
    /// 保留水平方向恰好 1 pt、垂直方向避开 macOS 26/27 16 pt 圆角（最多 20 pt 直边）轻触物理屏远端角落，
    /// 既对源 Mac 人眼几乎不可见，又保证存在非透明像素落在屏内以维持 `kCGWindowIsOnscreen == true`
    ///（避免 `CGWindowList(.optionOnScreenOnly)` 漏报导致拓扑误判关窗或暂停 120Hz 采集）。
    ///
    /// 靠的是**全部**屏幕最外侧那块的外沿：只看窗口所在的那块，窗口会整条落在旁边的屏幕上。停泊、停泊中改尺寸都用它。
    static func parkedFrame(windowSize: CGSize, screens: [CGRect], avoiding edge: RemoteScreenEdge) -> CGRect? {
        let w = max(160, windowSize.width.rounded())
        let h = max(120, windowSize.height.rounded())
        // 接缝在右侧停到最左那块屏的左下角外侧，其余停到最右那块屏的右侧；接缝在下方时停右上角，避开底部接缝与菜单栏。
        guard let screen = edge == .right ? screens.min(by: { $0.minX < $1.minX }) : screens.max(by: { $0.maxX < $1.maxX })
        else { return nil }
        let x = edge == .right ? screen.minX - w + 1 : screen.maxX - 1
        let y = edge == .bottom ? screen.minY + 36 : max(screen.minY + 36, screen.maxY - min(h, 20))
        return CGRect(x: x.rounded(), y: y.rounded(), width: w, height: h)
    }

    /// 窗口在这些屏幕上露出来的部分够不够用户看见、抓住。停泊着的窗口只露 1 点宽。
    static func isReachable(_ window: CGRect, on screens: [CGRect]) -> Bool {
        screens.contains {
            let shown = $0.intersection(window)
            return !shown.isNull && shown.width >= min(64, window.width) && shown.height >= min(64, window.height)
        }
    }

    /// 要放回去的位置此刻不在任何屏幕上（显示器拔了、换了分辨率）时，挪进第一块屏的可用区。
    static func reachableFrame(_ frame: CGRect, on screens: [RemoteScreenBounds]) -> CGRect {
        guard !isReachable(frame, on: screens.map(\.frame)), let screen = screens.first else { return frame }
        return settledLandingFrame(projected: frame, enteringFrom: .left, targetVisible: screen.visibleFrame)
    }

    /// 把 `alignmentOffset` 夹在两块屏仍有至少 `80 pt` 重叠接缝的合理范围内。
    static func clampedAlignmentOffset(_ offset: Double, localSize: CGSize, peerSize: CGSize,
                                       edge: RemoteScreenEdge) -> Double {
        let localSpan = Double(edge.isHorizontal ? localSize.height : localSize.width)
        let peerSpan = Double(edge.isHorizontal ? peerSize.height : peerSize.width)
        let minOverlap = min(80.0, min(localSpan, peerSpan) * 0.5)
        let lo = -(peerSpan - minOverlap)
        let hi = localSpan - minOverlap
        return min(max(offset, lo), hi).rounded()
    }

    // MARK: - 跨缝虚拟指针运动学（解决拖拽按住左键时系统/通用控制把指针卡死在一侧边框）

    struct VirtualSeamCursorState: Equatable, Sendable {
        var isOnPeer: Bool = false
        /// `isOnPeer == true` 时虚拟指针在源本机全局 CG 坐标系下的无约束位置（已越过 `localScreen` 接缝边进入 `peerVirtualRect`）。
        var localVirtualCG: CGPoint = .zero
    }

    /// 某点沿 `edge` 方向越出 `localScreen` 接缝边的正向点数（`<= 0` 表示仍在源屏内）。
    static func outwardPush(of point: CGPoint, beyond localScreen: CGRect, edge: RemoteScreenEdge) -> CGFloat {
        switch edge {
        case .right: point.x - localScreen.maxX
        case .left: localScreen.minX - point.x
        case .bottom: point.y - localScreen.maxY
        case .top: localScreen.minY - point.y
        }
    }

    /// 光标当前是否紧贴 `localScreen` 的 `edge` 接缝边（含 1 pt 通用控制热区）。
    static func isPinnedAtEdge(mouseCG: CGPoint, localScreen: CGRect, edge: RemoteScreenEdge,
                               tolerance: CGFloat = 2.5) -> Bool {
        switch edge {
        case .right: mouseCG.x >= localScreen.maxX - tolerance
        case .left: mouseCG.x <= localScreen.minX + tolerance
        case .bottom: mouseCG.y >= localScreen.maxY - tolerance
        case .top: mouseCG.y <= localScreen.minY + tolerance
        }
    }

    /// 将 CG 坐标下的硬件相对增量（`+X` 向右、`+Y` 向下）投影为沿 `edge` 朝对端屏幕方向的正向增量。
    static func outwardDelta(deltaCG: CGPoint, edge: RemoteScreenEdge) -> CGFloat {
        switch edge {
        case .right: deltaCG.x
        case .left: -deltaCG.x
        case .bottom: deltaCG.y
        case .top: -deltaCG.y
        }
    }

    /// 纯增量推进跨缝虚拟指针：
    /// - 未跨缝时，一旦指针贴边并继续朝对端推送（`outwardDelta > 0`），立刻进入 `isOnPeer = true` 并在对端整块屏幕范围内自由 2D 移动；
    /// - 跨缝期间即使中途稍微往回拉也不受本机边框夹紧影响、无 2× 跳变；只有真正拉回接缝线以内（`outwardPush <= 0`）才退出对端并给出安全回退落点。
    static func stepVirtualCursor(state: inout VirtualSeamCursorState,
                                  mouseCG: CGPoint,
                                  deltaCG: CGPoint,
                                  localScreen: CGRect,
                                  peerSize: CGSize,
                                  edge: RemoteScreenEdge,
                                  alignmentOffset: Double) -> (edgePush: CGFloat, reenteredLocalAt: CGPoint?) {
        let peerRect = peerVirtualRect(localScreen: localScreen, peerSize: peerSize,
                                       edge: edge, alignmentOffset: alignmentOffset)
        func clampOnPeer(_ raw: CGPoint) -> CGPoint {
            var p = raw
            switch edge {
            case .right:
                p.x = min(p.x, peerRect.maxX - 4)
                p.y = min(max(p.y, peerRect.minY + 2), peerRect.maxY - 2)
            case .left:
                p.x = max(p.x, peerRect.minX + 4)
                p.y = min(max(p.y, peerRect.minY + 2), peerRect.maxY - 2)
            case .bottom:
                p.y = min(p.y, peerRect.maxY - 4)
                p.x = min(max(p.x, peerRect.minX + 2), peerRect.maxX - 2)
            case .top:
                p.y = max(p.y, peerRect.minY + 4)
                p.x = min(max(p.x, peerRect.minX + 2), peerRect.maxX - 2)
            }
            return p
        }

        if !state.isOnPeer {
            guard isPinnedAtEdge(mouseCG: mouseCG, localScreen: localScreen, edge: edge),
                  outwardDelta(deltaCG: deltaCG, edge: edge) > 0 else {
                return (0, nil)
            }
            let entry: CGPoint
            switch edge {
            case .right: entry = CGPoint(x: localScreen.maxX + deltaCG.x, y: mouseCG.y)
            case .left: entry = CGPoint(x: localScreen.minX + deltaCG.x, y: mouseCG.y)
            case .bottom: entry = CGPoint(x: mouseCG.x, y: localScreen.maxY + deltaCG.y)
            case .top: entry = CGPoint(x: mouseCG.x, y: localScreen.minY + deltaCG.y)
            }
            let clamped = clampOnPeer(entry)
            state.isOnPeer = true
            state.localVirtualCG = clamped
            return (max(0, outwardPush(of: clamped, beyond: localScreen, edge: edge)), nil)
        }

        let nextRaw = CGPoint(x: state.localVirtualCG.x + deltaCG.x, y: state.localVirtualCG.y + deltaCG.y)
        let rawPush = outwardPush(of: nextRaw, beyond: localScreen, edge: edge)
        if rawPush <= 0 {
            let reentry: CGPoint
            switch edge {
            case .right:
                reentry = CGPoint(x: localScreen.maxX - 6,
                                  y: min(max(nextRaw.y, localScreen.minY + 6), localScreen.maxY - 6))
            case .left:
                reentry = CGPoint(x: localScreen.minX + 6,
                                  y: min(max(nextRaw.y, localScreen.minY + 6), localScreen.maxY - 6))
            case .bottom:
                reentry = CGPoint(x: min(max(nextRaw.x, localScreen.minX + 6), localScreen.maxX - 6),
                                  y: localScreen.maxY - 6)
            case .top:
                reentry = CGPoint(x: min(max(nextRaw.x, localScreen.minX + 6), localScreen.maxX - 6),
                                  y: localScreen.minY + 6)
            }
            state = VirtualSeamCursorState()
            return (0, reentry)
        }

        let clamped = clampOnPeer(nextRaw)
        state.localVirtualCG = clamped
        return (max(0, outwardPush(of: clamped, beyond: localScreen, edge: edge)), nil)
    }

    /// 松手时若光标仍停留在通用控制 1 pt 边缘热区附近（`tolerance = 3 pt`），返回一个退回屏内 `clearance` pt 的安全点，
    /// 使通用控制立即触发 `Hot Zone: Leaving` 复位拖拽失败态，杜绝松手后指针卡在边框或来回反弹。
    static func hotZoneEscapePoint(mouseCG: CGPoint, localScreen: CGRect, edge: RemoteScreenEdge,
                                   clearance: CGFloat = 8) -> CGPoint? {
        guard isPinnedAtEdge(mouseCG: mouseCG, localScreen: localScreen, edge: edge, tolerance: 3) else {
            return nil
        }
        let safe = localScreen.insetBy(dx: 4, dy: 4)
        switch edge {
        case .right:
            return CGPoint(x: localScreen.maxX - clearance, y: min(max(mouseCG.y, safe.minY), safe.maxY))
        case .left:
            return CGPoint(x: localScreen.minX + clearance, y: min(max(mouseCG.y, safe.minY), safe.maxY))
        case .bottom:
            return CGPoint(x: min(max(mouseCG.x, safe.minX), safe.maxX), y: localScreen.maxY - clearance)
        case .top:
            return CGPoint(x: min(max(mouseCG.x, safe.minX), safe.maxX), y: localScreen.minY + clearance)
        }
    }

    /// 交接提交后把源端隐藏指针停泊在通用控制 1 pt 热区外侧（默认 `clearance = 2.5 pt`），
    /// 既触发 `Hot Zone: Leaving` 清除 `buttons: 0x1` 拖拽失败态（`guarded = false`），
    /// 又确保用户首次向外轻推硬件鼠标时直接跨入 1 pt 热区完成系统通用控制原生交接。
    static func ucReadyParkPoint(near point: CGPoint, localScreen: CGRect, edge: RemoteScreenEdge,
                                 clearance: CGFloat = 2.5) -> CGPoint {
        let safe = localScreen.insetBy(dx: 8, dy: 8)
        let clampedX = safe.isNull ? localScreen.midX : min(max(point.x, safe.minX), safe.maxX)
        let clampedY = safe.isNull ? localScreen.midY : min(max(point.y, safe.minY), safe.maxY)
        switch edge {
        case .right:
            return CGPoint(x: localScreen.maxX - clearance, y: clampedY)
        case .left:
            return CGPoint(x: localScreen.minX + clearance, y: clampedY)
        case .bottom:
            return CGPoint(x: clampedX, y: localScreen.maxY - clearance)
        case .top:
            return CGPoint(x: clampedX, y: localScreen.minY + clearance)
        }
    }

    /// `screen` 去掉靠 `edge` 那边 `clearance` 点。
    static func awayFromEdge(_ screen: CGRect, edge: RemoteScreenEdge, clearance: CGFloat) -> CGRect {
        switch edge {
        case .right: CGRect(x: screen.minX, y: screen.minY, width: screen.width - clearance, height: screen.height)
        case .left: CGRect(x: screen.minX + clearance, y: screen.minY, width: screen.width - clearance, height: screen.height)
        case .bottom: CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: screen.height - clearance)
        case .top: CGRect(x: screen.minX, y: screen.minY + clearance, width: screen.width, height: screen.height - clearance)
        }
    }

    /// 将目标屏上的指针坐标夹在屏内且远离 `seamEdge` 接缝热区至少 `minSeamInset` 点，
    /// 避免系统通用控制刚接管后被误判触边反弹（`Hot Zone: Bouncing out`）。
    static func clampedAwayFromSeamHotZone(_ point: CGPoint, in localScreen: CGRect,
                                           seamEdge: RemoteScreenEdge, minSeamInset: CGFloat = 6) -> CGPoint {
        let inner = localScreen.insetBy(dx: 2, dy: 2)
        guard !inner.isNull else { return point }
        var x = min(max(point.x, inner.minX), inner.maxX)
        var y = min(max(point.y, inner.minY), inner.maxY)
        switch seamEdge {
        case .left:
            x = max(x, min(inner.maxX, localScreen.minX + minSeamInset))
        case .right:
            x = min(x, max(inner.minX, localScreen.maxX - minSeamInset))
        case .top:
            y = max(y, min(inner.maxY, localScreen.minY + minSeamInset))
        case .bottom:
            y = min(y, max(inner.minY, localScreen.maxY - minSeamInset))
        }
        return CGPoint(x: x, y: y)
    }

    // MARK: - 接缝防误触闸门（Magic Edge 状态机）

    /// 对齐 macOS 通用控制 Magic Edge 的边缘防误触状态机：
    /// 区分轻蹭边缘、驻留后轻推、短距反弹再撞与贴边超时抖动，避开四角死区。
    nonisolated struct MagicEdgeGate: Equatable, Sendable {
        static let debounceDuration: Duration = .milliseconds(100)
        static let rejectDuration: Duration = .milliseconds(1000)
        static let decisivePushThreshold: CGFloat = 4.0
        static let readyNudgeThreshold: CGFloat = 1.0
        static let bounceMaxDistance: CGFloat = 24.0
        static let resetDistance: CGFloat = 24.0

        nonisolated enum Phase: Equatable, Sendable {
            case idle
            case entering(edge: RemoteScreenEdge, since: ContinuousClock.Instant, pushed: CGFloat)
            case bouncingOut(edge: RemoteScreenEdge, enteredAt: ContinuousClock.Instant)
            case timedOut(edge: RemoteScreenEdge)
        }

        private(set) var phase: Phase = .idle

        mutating func reset() {
            phase = .idle
        }

        mutating func step(mouseCG: CGPoint,
                           deltaCG: CGPoint,
                           localScreen: CGRect,
                           peerSize: CGSize,
                           edge: RemoteScreenEdge,
                           alignmentOffset: Double,
                           now: ContinuousClock.Instant = .now) -> Bool {
            let inSpan = RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: mouseCG, localScreen: localScreen, peerSize: peerSize,
                edge: edge, alignmentOffset: alignmentOffset,
                cornerGuard: RemoteScreenBridgeGeometry.seamCornerGuard
            )
            let pinned = RemoteScreenBridgeGeometry.isPinnedAtEdge(
                mouseCG: mouseCG, localScreen: localScreen, edge: edge, tolerance: 1.5
            )
            let outward = RemoteScreenBridgeGeometry.outwardDelta(deltaCG: deltaCG, edge: edge)
            let distFromEdge = -RemoteScreenBridgeGeometry.outwardPush(of: mouseCG, beyond: localScreen, edge: edge)

            switch phase {
            case .entering(let e, _, _), .bouncingOut(let e, _), .timedOut(let e):
                if e != edge { phase = .idle }
            case .idle:
                break
            }

            if !inSpan {
                if distFromEdge > Self.resetDistance { phase = .idle }
                return false
            }

            if !pinned {
                switch phase {
                case .entering(let e, let since, _):
                    if now - since <= Self.rejectDuration && distFromEdge <= Self.bounceMaxDistance {
                        phase = .bouncingOut(edge: e, enteredAt: since)
                    } else {
                        phase = .idle
                    }
                case .bouncingOut(_, let enteredAt):
                    if now - enteredAt > Self.rejectDuration || distFromEdge > Self.bounceMaxDistance {
                        phase = .idle
                    }
                case .timedOut:
                    if distFromEdge > 8 { phase = .idle }
                case .idle:
                    break
                }
                return false
            }

            if outward <= 0 {
                if case .entering(let e, let since, _) = phase, now - since > Self.rejectDuration {
                    phase = .timedOut(edge: e)
                }
                return false
            }

            switch phase {
            case .idle:
                if outward >= Self.decisivePushThreshold {
                    phase = .idle
                    return true
                } else {
                    phase = .entering(edge: edge, since: now, pushed: outward)
                    return false
                }
            case .entering(_, let since, let pushed):
                let elapsed = now - since
                if elapsed > Self.rejectDuration {
                    if outward >= Self.decisivePushThreshold {
                        phase = .idle
                        return true
                    } else {
                        phase = .timedOut(edge: edge)
                        return false
                    }
                }
                let total = pushed + outward
                if total >= Self.decisivePushThreshold
                    || (elapsed >= Self.debounceDuration && outward >= Self.readyNudgeThreshold) {
                    phase = .idle
                    return true
                } else {
                    phase = .entering(edge: edge, since: since, pushed: total)
                    return false
                }
            case .bouncingOut(_, let enteredAt):
                if (now - enteredAt <= Self.rejectDuration && outward >= Self.readyNudgeThreshold)
                    || outward >= Self.decisivePushThreshold {
                    phase = .idle
                    return true
                } else {
                    phase = .entering(edge: edge, since: now, pushed: outward)
                    return false
                }
            case .timedOut:
                if outward >= Self.decisivePushThreshold {
                    phase = .idle
                    return true
                }
                return false
            }
        }
    }
}

// MARK: - 跨屏指针安全跳转、后台全局隐藏与目标屏实时虚拟光标浮层

private typealias BridgeCGSConnectionID = UInt32
@_silgen_name("CGSMainConnectionID")
private nonisolated func BridgeCGSMainConnectionID() -> BridgeCGSConnectionID
@_silgen_name("CGSSetConnectionProperty")
private nonisolated func BridgeCGSSetConnectionProperty(
    _ cid: BridgeCGSConnectionID,
    _ targetCID: BridgeCGSConnectionID,
    _ key: CFString,
    _ value: CFTypeRef
) -> CGError
@_silgen_name("CGCursorIsVisible")
private nonisolated func BridgeCGCursorIsVisible() -> Bool

private nonisolated enum BridgeSkyLight {
    typealias SetDockCursorOverrideFn = @convention(c) (BridgeCGSConnectionID, Int32) -> CGError
    typealias SetLocalEventsSuppressionIntervalFn = @convention(c) (BridgeCGSConnectionID, Double) -> CGError
    typealias ForceShowCursorFn = @convention(c) (BridgeCGSConnectionID) -> CGError

    private static func resolve<T>(_ primary: String, fallback: String, as _: T.Type) -> T? {
        let handle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(handle, primary) ?? dlsym(handle, fallback) else { return nil }
        return unsafeBitCast(sym, to: T.self)
    }

    static let setDockCursorOverride: SetDockCursorOverrideFn? = resolve(
        "SLSSetDockCursorOverride", fallback: "CGSSetDockCursorOverride", as: SetDockCursorOverrideFn.self
    )
    static let setLocalEventsSuppressionInterval: SetLocalEventsSuppressionIntervalFn? = resolve(
        "SLSSetLocalEventsSuppressionInterval", fallback: "CGSSetLocalEventsSuppressionInterval",
        as: SetLocalEventsSuppressionIntervalFn.self
    )
    static let forceShowCursor: ForceShowCursorFn? = resolve(
        "SLSForceShowCursor", fallback: "CGSForceShowCursor", as: ForceShowCursorFn.self
    )
}

enum RemoteScreenBridgeCursor {
    /// 挪指针时系统默认抑制本机事件 250 ms；这个来源一直留着，不用每次重建。
    private nonisolated(unsafe) static let unsuppressedSource: CGEventSource? = {
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.localEventsSuppressionInterval = 0
        _ = BridgeSkyLight.setLocalEventsSuppressionInterval?(BridgeCGSMainConnectionID(), 0.0)
        return source
    }()

    /// 零 250 ms 事件抑制地将本机指针挪到指定全局 CG 坐标（并保持硬件鼠标关联）。任何线程可调。
    nonisolated static func warp(toGlobalCG point: CGPoint) {
        _ = unsuppressedSource
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// 查询 WindowServer 当前系统指针是否可见（通用控制切往对端时本机返回 `false`，切回本机后立即变 `true`）。
    nonisolated static func isSystemCursorVisible() -> Bool {
        BridgeCGCursorIsVisible()
    }
}

/// 隐藏 / 恢复源屏指针的唯一出口：只在指针真的在对端屏幕上时才藏（正拖着窗口跨过去，或键鼠中继中），
/// 平时两台 Mac 的指针各自可见——空闲那台的指针被藏起来的话，用触控板慢慢挪是看不见的。
@MainActor
final class RemoteScreenBridgeGlobalCursorHider {
    static let shared = RemoteScreenBridgeGlobalCursorHider()

    private let setHidden: @MainActor (Bool) -> Void
    private let isVisible: @MainActor () -> Bool
    /// 该藏着的时候隔这么久看一眼。
    private static let watchInterval: TimeInterval = 0.1
    private var watch: Timer?
    private var draggingOnPeer = false
    private var pointerRelaying = false
    private var inboundPeekCursorVisible = false
    private var appliedHidden = false

    init(setHidden: @escaping @MainActor (Bool) -> Void = RemoteScreenBridgeGlobalCursorHider.setSystemCursorHidden,
         isVisible: @escaping @MainActor () -> Bool = { RemoteScreenBridgeCursor.isSystemCursorVisible() }) {
        self.setHidden = setHidden
        self.isVisible = isVisible
    }

    /// 前台 App 一换，系统就把别的进程藏起来的指针放出来（拖窗口松手时正好会换）：还该藏着就再藏一次。
    /// 看见它露着才藏：藏的次数要和放的次数对上，多藏一次就放不出来了。
    func keepHidden() {
        if appliedHidden, isVisible() { setHidden(true) }
    }

    func setDraggingOnPeer(_ active: Bool) {
        draggingOnPeer = active
        reconcile()
    }

    func setPointerRelaying(_ active: Bool) {
        pointerRelaying = active
        reconcile()
    }

    /// 窗口正从对端拖回来、光标已经在本机屏幕上：中继还没停也要看得见它。
    func setInboundPeekCursorVisible(_ visible: Bool) {
        inboundPeekCursorVisible = visible
        reconcile()
    }

    func forceReset() {
        draggingOnPeer = false
        pointerRelaying = false
        inboundPeekCursorVisible = false
        reconcile()
    }

    private func reconcile() {
        let shouldHide = !inboundPeekCursorVisible && (draggingOnPeer || pointerRelaying)
        guard shouldHide != appliedHidden else { return }
        appliedHidden = shouldHide
        setHidden(shouldHide)
        watch?.invalidate()
        watch = shouldHide ? .scheduledTimer(withTimeInterval: Self.watchInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.keepHidden() }
        } : nil
    }

    private static var enabledBackgroundCursor = false

    private static func setSystemCursorHidden(_ hidden: Bool) {
        let cid = BridgeCGSMainConnectionID()
        if hidden {
            if !enabledBackgroundCursor {
                enabledBackgroundCursor = true
                _ = BridgeCGSSetConnectionProperty(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
            }
            _ = BridgeSkyLight.setDockCursorOverride?(cid, 1)
            CGDisplayHideCursor(CGMainDisplayID())
        } else {
            CGDisplayShowCursor(CGMainDisplayID())
            // 万一多藏过：放到看得见为止。多放几次没有坏处。
            for _ in 0..<3 where !RemoteScreenBridgeCursor.isSystemCursorVisible() { CGDisplayShowCursor(CGMainDisplayID()) }
            if !RemoteScreenBridgeCursor.isSystemCursorVisible() {
                _ = BridgeSkyLight.forceShowCursor?(cid)
            }
            _ = BridgeSkyLight.setDockCursorOverride?(cid, 0)
        }
    }
}

/// 跨屏拖拽进入目标屏期间在目标屏绘制的原生箭头指针浮层（`.screenSaver` 层级，不受通用控制 `Hide Pointer Assertion` 隐藏影响）。
@MainActor
final class RemoteScreenBridgeCursorPanel: NSPanel {
    static let shared = RemoteScreenBridgeCursorPanel()

    private let imageView = NSImageView()
    private var idleTimer: Timer?
    private var lastAppKitOrigin: NSPoint?
    private var lastGlobalCGPoint: CGPoint?
    private var customCursor: NSCursor?

    private init() {
        let img = NSCursor.arrow.image
        super.init(contentRect: NSRect(origin: .zero, size: img.size),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .screenSaver
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        imageView.image = img
        imageView.imageScaling = .scaleNone
        imageView.frame = NSRect(origin: .zero, size: img.size)
        contentView = imageView
    }

    private var lastAutoHideAfter: TimeInterval? = 0.25

    func setCursor(_ cursor: NSCursor?) {
        customCursor = cursor
        if isVisible, let point = lastGlobalCGPoint {
            show(atGlobalCGPoint: point, autoHideAfter: lastAutoHideAfter)
        }
    }

    func show(atGlobalCGPoint cgPoint: CGPoint, autoHideAfter: TimeInterval? = 0.25) {
        guard let primaryHeight = NSScreen.screens.first?.frame.height, primaryHeight > 0 else { return }
        lastGlobalCGPoint = cgPoint
        lastAutoHideAfter = autoHideAfter
        let cursor = customCursor ?? NSCursor.arrow
        let img = cursor.image
        let size = img.size
        guard size.width > 0, size.height > 0 else { return }
        let imageChanged = imageView.image !== img
        if imageChanged {
            imageView.image = img
            imageView.frame = NSRect(origin: .zero, size: size)
        }
        let hot = cursor.hotSpot
        let topLeftCG = CGPoint(x: cgPoint.x - hot.x, y: cgPoint.y - hot.y)
        let appKitOrigin = NSPoint(x: topLeftCG.x.rounded(), y: (primaryHeight - (topLeftCG.y + size.height)).rounded())
        if !isVisible || imageChanged || lastAppKitOrigin != appKitOrigin || frame.size != size {
            lastAppKitOrigin = appKitOrigin
            setFrame(NSRect(origin: appKitOrigin, size: size), display: imageChanged)
        }
        if !isVisible {
            orderFrontRegardless()
        }
        idleTimer?.invalidate()
        idleTimer = nil
        if let timeout = autoHideAfter, timeout > 0 {
            idleTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in self?.hide() }
            }
        }
    }

    func hide() {
        idleTimer?.invalidate()
        idleTimer = nil
        lastAppKitOrigin = nil
        lastGlobalCGPoint = nil
        customCursor = nil
        if isVisible {
            orderOut(nil)
        }
    }
}

// MARK: - 持久化存储（按配对 Mac 的 deviceID 索引，经 RemoteLocalState.defaults 隔离测试宿主）

@MainActor
@Observable
final class RemoteScreenBridgeStore {
    static let shared = RemoteScreenBridgeStore()

    private let defaults: UserDefaults
    private let localID: UUID
    private(set) var configs: [String: RemoteScreenBridgeConfig] = [:]
    /// 不许用它的键鼠操作本机的那些 Mac（设备 ID）。默认都允许，用户关掉哪台才记哪台。和 `configs` 分开存：配置会随 94 号消息、
    /// 远控进程写回的快照变，授权只能由本机界面经 `setPointerControlAllowed` 改。
    private(set) var pointerBlocked: Set<String> = []
    /// 配置变化时回调 `(peerDeviceID, config, broadcastToPeer)`。
    @ObservationIgnored var onChange: ((_ peerID: String, _ config: RemoteScreenBridgeConfig, _ broadcast: Bool) -> Void)?
    /// 远控进程写回整份配置快照时通知协调器刷新持久连接与代理接缝。
    @ObservationIgnored var onSnapshotReplaced: (() -> Void)?

    init(defaults: UserDefaults = RemoteLocalState.defaults, localID: UUID = RemoteLocalDevice.id()) {
        self.defaults = defaults
        self.localID = localID
        configs = defaults.data(forKey: DefaultsKey.remoteScreenBridgeConfigs).flatMap(Self.decode) ?? [:]
        pointerBlocked = Set(defaults.stringArray(forKey: DefaultsKey.remoteScreenBridgePointerBlocked) ?? [])
    }

    func config(for peerDeviceID: String) -> RemoteScreenBridgeConfig {
        configs[peerDeviceID] ?? RemoteScreenBridgeConfig()
    }

    /// 本机界面上改了配置。
    func setConfig(_ config: RemoteScreenBridgeConfig, for peerDeviceID: String, broadcast: Bool = true) {
        guard configs[peerDeviceID] != config else { return }
        configs[peerDeviceID] = config
        save()
        onChange?(peerDeviceID, config, broadcast)
    }

    var pointerBlockedIDs: Set<UUID> { Set(pointerBlocked.compactMap(UUID.init(uuidString:))) }

    func isPointerControlAllowed(_ peerDeviceID: String) -> Bool { !pointerBlocked.contains(peerDeviceID) }

    func setPointerControlAllowed(_ allowed: Bool, for peerDeviceID: String) {
        guard allowed != isPointerControlAllowed(peerDeviceID) else { return }
        if allowed { pointerBlocked.remove(peerDeviceID) } else { pointerBlocked.insert(peerDeviceID) }
        defaults.set(pointerBlocked.sorted(), forKey: DefaultsKey.remoteScreenBridgePointerBlocked)
    }

    /// 收到对端 `screenBridgeSync`（94）时应用镜像配置，不回广播配置变更（只由调用方按需回发 `isGeometryReply = true`）。
    @discardableResult
    func applyIncomingSync(_ sync: RemoteScreenBridgeSync, from peerDeviceID: String) -> RemoteScreenBridgeConfig {
        let current = configs[peerDeviceID]
        let wins = UUID(uuidString: peerDeviceID).map { RemoteScreenBridgeConfig.peerWinsTie(local: localID, peer: $0) } ?? false
        let merged = sync.mirroredConfig(previous: current, peerWinsTie: wins)
        if merged != current {
            configs[peerDeviceID] = merged
            save()
            onChange?(peerDeviceID, merged, false)
        }
        return merged
    }

    /// 忘记一台 Mac：配置和键鼠开关都删掉，重新配对后回到默认。
    func remove(for peerDeviceID: String) {
        setPointerControlAllowed(true, for: peerDeviceID)
        guard configs.removeValue(forKey: peerDeviceID) != nil else { return }
        save()
    }

    func encodedSnapshot() -> Data {
        (try? JSONEncoder().encode(configs)) ?? Data()
    }

    /// 远控进程写回的快照：采用里面从对端学来的布局，本机的开关以这里为准（用户可能刚在界面上改过，快照还是旧的）。
    func mergeSnapshot(from data: Data) {
        guard let decoded = Self.decode(data) else { return }
        var next = configs
        for (peer, incoming) in decoded {
            guard let current = configs[peer] else {
                next[peer] = incoming
                next[peer]?.enabled = true
                continue
            }
            guard incoming.updatedAtMillis >= current.updatedAtMillis else { continue }
            next[peer] = incoming
            next[peer]?.enabled = current.enabled
        }
        guard next != configs else { return }
        configs = next
        save()
        onSnapshotReplaced?()
    }

    private static func decode(_ data: Data) -> [String: RemoteScreenBridgeConfig]? {
        try? JSONDecoder().decode([String: RemoteScreenBridgeConfig].self, from: data)
    }

    private func save() {
        defaults.set(encodedSnapshot(), forKey: DefaultsKey.remoteScreenBridgeConfigs)
    }
}
#endif
