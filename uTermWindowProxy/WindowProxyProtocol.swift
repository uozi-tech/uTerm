import CoreGraphics
import Darwin
import Foundation

/// `uTerm` 主进程与融合模式 P2 独立 Dock / ⌘Tab 代理进程（`uTermWindowProxy.app`，按远端 App 维度 1 进程托管多窗）
/// 之间的本地匿名 `socketpair`（fd 3）多路复用帧协议：
/// 帧格式（12 字节定长头）：`[kind: UInt8][reserved: 3B][windowID: UInt32 LE][length: UInt32 LE][payload: length B]`。
/// - RDMA 零拷贝像素仅传 20 字节定长头（`IOSurfaceID` + 像素规格），按帧头 `windowID` 路由到对应 `NSWindow` 的 Metal 渲染器；
/// - 键鼠 / 菜单栏 / 几何 / 焦点 / 可见性节流走紧凑 JSON，延迟 < 20 µs；
/// - 进程级消息（App 元数据、菜单栏、`close`）`windowID == 0`，窗口级消息均携带远端 `CGWindowID`。
nonisolated enum WindowProxyWire {
    enum Kind: UInt8, Sendable {
        // uTerm -> Proxy
        /// App 级元数据（图标、App 名、Mac 名、RDMA 速率；`windowID == 0` 或携带窗口标题更新）。
        case metadata = 0x01
        /// 零拷贝 IOSurface 帧（按 `windowID` 多路复用）。
        case frameSurface = 0x02
        /// BGRA 像素兜底帧（HEVC / 非全局表面，按 `windowID` 多路复用）。
        case frameBGRA = 0x03
        /// App 级原生顶部菜单栏快照（`NSApp.mainMenu`）。
        case menuSnapshot = 0x04
        /// 远端光标形状（按 `windowID` 路由）。
        case cursorImage = 0x05
        /// 窗口几何尺寸变更（按 `windowID` 路由）。
        case geometry = 0x06
        /// 终止整个代理进程。
        case close = 0x07
        /// 在当前 App 代理进程内打开 / 复用指定 `windowID` 的独立 `NSWindow`。
        case openWindow = 0x08
        /// 关闭当前 App 代理进程内指定 `windowID` 的单个 `NSWindow`（若已无剩余窗口则代理自动退出）。
        case closeWindow = 0x09
        /// 激活代理 App 并将指定 `windowID` 的 `NSWindow` 提到最前。
        case focusWindow = 0x0A
        /// 远端窗口拓扑状态变更（标题、最小化态、尺寸同步，按 `windowID` 路由）。
        case windowState = 0x0B
        /// 代理进程自己画的界面文字（菜单、悬浮条、Dock 菜单），由主程序按 uTerm 的界面语言翻好发来（`UIStrings`）。
        /// 代理进程不带文案目录：它的语言要跟 uTerm 的「设置 › 外观 › 语言」走，而不是系统语言。
        case uiStrings = 0x0C
        /// 伸出窗口外的菜单、面板（按 `windowID` 路由）。载荷见 `RemotePopupOverlay`，主程序原样转来。
        case popupOverlay = 0x0D
        /// 跨屏实时拼接定位（按 `windowID` 路由，含越界许可与松手平滑落位）。
        case seamPlacement = 0x0E
        /// 跨屏接缝几何配置（按 `windowID == 0` 广播给整个代理进程，用于 Flow 2 回拖归还）。
        case seamConfig = 0x0F
        /// 文件拖出远程窗口用的（`ShareToProxy`，按 `windowID` 路由）：那台 Mac 上正拖着什么、内容取好了没有。
        case shareToProxy = 0x50

        // Proxy -> uTerm
        /// 键鼠输入（按 `windowID` 路由到对应窗口流）。
        case input = 0x11
        /// 拖拽改尺寸请求（按 `windowID` 路由）。
        case refit = 0x12
        /// 懒加载系统菜单（`windowID` 为当前焦点窗，供路由到远端 App 通道）。
        case menuRequest = 0x13
        /// 触发远端菜单项（`windowID` 为当前焦点窗）。
        case menuInvoke = 0x14
        /// 用户关闭了单个 `NSWindow`（携带该 `windowID`）。
        case windowClosed = 0x15
        /// 用户点击「回 uTerm」（携带该 `windowID`）。
        case bringBackToUTerm = 0x16
        /// 触发粘贴（携带焦点 `windowID`）。
        case pasteTrigger = 0x17
        /// 窗口成为 / 失去焦点（携带 `windowID`）。
        case focusChanged = 0x18
        /// 窗口最小化或被完全遮挡时的可见性变更（携带 `windowID`，驱动 `desktopPause` 节流与唤醒）。
        case windowVisibility = 0x19
        /// 一帧 `frameSurface` 已用完（GPU 读完源表面，或被更新的帧顶替、不会再读）：载荷是该帧头里的
        /// `generation`（4 字节小端）。主程序据此复用自己的表面、放行下一帧（见 `WindowProxyFrameFlow`）。
        case frameDone = 0x1A
        /// 这一帧的表面代理手里没有（载荷同 `frameDone`）：主程序重新投一次表面、重发这一帧。
        case surfaceMissing = 0x1B
        /// 用户点了悬浮条上的声音按钮：开关这个 App 的声音。
        case toggleSound = 0x1C
        /// 用户在锁屏或系统验证提示里填了那台 Mac 的登录密码（载荷是密码的 UTF-8，主程序只用来发一次解锁/验证请求，不保存）。
        case unlock = 0x1D
        /// 用户点击独立窗口绿灯（未按住 Option）：请求切换远端对应窗口的原生全屏。
        case toggleFullScreen = 0x1E
        /// 用户在系统验证提示里点了「取消请求」。
        case cancelAuthPrompt = 0x1F
        /// 用户将跨屏借来的代理窗拖回接缝归还源 Mac（按 `windowID` 路由）。
        case seamReturnDrag = 0x20
        /// 文件拖进、拖出远程窗口（`ShareFromProxy`，按 `windowID` 路由）。
        case shareFromProxy = 0x51
    }

    /// 代理进程 → 主程序：文件拖进、拖出。代理进程只管拖放本身，内容由主程序去传。
    enum ShareFromProxy: Codable, Equatable, Sendable {
        /// 文件落在画面上的 `(x, y)`（归一化）。文件放在这块具名剪贴板里：主程序带沙盒，从剪贴板读才有权限打开它们，
        /// 只给路径是打不开的。`failed`：一起拖来、但来源 App 没给成的个数。
        case drop(board: String, x: Float, y: Float, failed: Int)
        /// 那台 Mac 上正拖着的东西，已经在本机接成了一次拖放。
        case tookDrag(token: UUID)
        /// 放下了，要第几样东西的内容。
        case fetch(requestID: UUID, token: UUID, index: Int)
    }

    /// 主程序 → 代理进程。
    enum ShareToProxy: Codable, Equatable, Sendable {
        /// 那台 Mac 上有文件正被拖着。名字已经清洗过。
        case drag(token: UUID, names: [String], folders: [Bool])
        /// `fetch` 的回复：取好的内容在哪儿；nil = 没取到（原因主程序自己提示了）。
        case fetched(requestID: UUID, path: String?)
    }

    static let headerBytes = 12
    static let maxPayloadBytes = 64 * 1024 * 1024

    struct Metadata: Codable, Equatable, Sendable {
        var appName: String
        var macName: String
        var windowTitle: String
        var displayWidth: Double
        var displayHeight: Double
        var iconPNG: Data?
        var isRDMA: Bool
        var rdmaLinkGbps: Int?
        var canControl: Bool
        /// 被控端是否支持远程切换原生全屏（`desktop-window-action` 且有控制权限）。
        var canToggleFullScreen: Bool? = nil
        /// 这个 App 的声音开着没有；nil = 那台 Mac 给不了声音，不显示按钮。
        var soundOn: Bool? = nil
        /// 那台 Mac 锁着屏或正弹着系统验证框时有。
        var lock: LockNotice? = nil
    }

    /// 那台 Mac 锁着屏或正弹着系统验证框：盖在画面上的提示。文字都由主程序翻好。
    struct LockNotice: Codable, Equatable, Sendable {
        struct Form: Codable, Equatable, Sendable {
            var placeholder: String
            var button: String
            var cancelButton: String? = nil
        }

        var title: String
        var message: String
        /// 有 = 可以在这里输密码解锁 / 填入验证框，接管键鼠不再直通远端；没有 = 只在底部提示一句。
        var form: Form?
        /// 请求发出去了，在等结果。
        var working = false
        /// 是否压暗整幅画面并居中显示（锁屏为 `nil`/`true`；系统验证框为 `false`，停在底部卡片以便看清远端提示内容）。
        var dimsScreen: Bool? = nil

        var shouldDimScreen: Bool { dimsScreen ?? true }
    }

    /// 代理进程界面上的文字（主程序翻好再发，见 `Kind.uiStrings`）。
    struct UIStrings: Codable, Equatable, Sendable {
        /// App 菜单里「把当前窗口切回 uTerm」。
        var bringBackMenu: String
        /// App 菜单里的退出项（只结束这个 App 的投影，不影响远端 App）。
        var quitMenu: String
        /// 懒加载子菜单的占位项。
        var loading: String
        /// 顶部悬浮条上的「回 uTerm」按钮。
        var bringBackButton: String
        /// 没走雷电 RDMA 时悬浮条上的通道标记。
        var remoteBadge: String
        /// Dock 右键菜单最后一项（已带上 Mac 名）。
        var dockBringBack: String
        /// 悬浮条上声音按钮的提示。
        var turnSoundOff: String = ""
        var turnSoundOn: String = ""
    }

    /// `frameDone` 的载荷：帧号（小端 4 字节）。
    static func encodeGeneration(_ generation: UInt32) -> Data {
        var value = generation.littleEndian
        return withUnsafeBytes(of: &value) { Data($0) }
    }

    static func decodeGeneration(_ data: Data) -> UInt32? {
        guard data.count >= 4 else { return nil }
        var value: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &value) { data.copyBytes(to: $0, from: data.startIndex..<(data.startIndex + 4)) }
        return UInt32(littleEndian: value)
    }

    struct WindowOpenDTO: Codable, Equatable, Sendable {
        var windowTitle: String
        var displayWidth: Double
        var displayHeight: Double
        var minimized: Bool = false
        var isRDMA: Bool = false
        var rdmaLinkGbps: Int? = nil
        var canControl: Bool = true
        var canToggleFullScreen: Bool = false
        var activate: Bool = true
        /// 跨屏拖拽预热 / 露头时的初始全局 CG 坐标（左上角原点）。
        var initialCGFrame: CGRect? = nil
        /// 允许窗口突出屏幕边缘（跨缝拼接期间绕过 AppKit `constrainFrameRect`）。
        var unconstrainedSeam: Bool? = nil
        /// 预热阶段先保持透明、不抢焦点，等首次 `.seamPlacement(hidden: false)` 再露头。
        var hiddenUntilPeek: Bool? = nil
        /// 这扇窗是从那台 Mac 借来的：可以拖过接缝还回去。nil / false = 自己打开的，拖动交给系统、不往源端报归还。
        var borrowed: Bool? = nil
    }

    /// 跨屏拖拽期间目标代理窗的实时落位指令（CG 全局坐标，左上角原点）。
    struct SeamPlacementDTO: Codable, Equatable, Sendable {
        var cgFrame: CGRect
        var unconstrained: Bool
        var hidden: Bool
        var animateSettle: Bool
        /// 已经开着的普通窗口在这一刻变成借来的（跨屏交接落位）；nil = 不变。
        var borrowed: Bool? = nil
    }

    /// 目标代理进程侧用于 Flow 2（反向拖回原 Mac）的接缝几何信息。
    struct SeamConfigDTO: Codable, Equatable, Sendable {
        /// 本机通往源 Mac 的接缝方向（`"left"|"right"|"top"|"bottom"`；nil 表示未开启跨屏）。
        var bridgedEdge: String?
        /// 本机接缝物理屏完整 CG 坐标。
        var seamScreenCGFrame: CGRect?
        /// 本机接缝物理屏可见区 CG 坐标（避开菜单栏与程序坞）。
        var seamVisibleCGFrame: CGRect?
        /// 源 Mac 接缝屏尺寸（点）。
        var peerScreenSize: CGSize?
        /// 相对对齐偏移（正值表示源 Mac 相对本机向 +Y / +X 偏移）。
        var alignmentOffset: Double?
    }

    /// 代理进程拖回接缝时上报给主进程的归还事件。
    struct SeamReturnDragDTO: Codable, Equatable, Sendable {
        /// `"peek"` / `"cancel"` / `"commit"`
        var phase: String
        /// 投影到源 Mac 接缝屏（原点 `(0, 0)`）上的 CG 坐标。
        var projectedFrameOnHome: CGRect
        var sequence: UInt64
        /// 虚拟指针越过接缝进入源 Mac 屏幕时，光标在源 Mac 接缝屏 `(0, 0)` 原点相对 CG 坐标中的位置。
        var cursorOnHome: CGPoint? = nil
    }

    struct WindowStateDTO: Codable, Equatable, Sendable {
        var title: String? = nil
        var minimized: Bool? = nil
        var displayWidth: Double? = nil
        var displayHeight: Double? = nil
    }

    struct WindowVisibilityDTO: Codable, Equatable, Sendable {
        var visible: Bool
        var minimized: Bool
        var occluded: Bool
    }

    struct Geometry: Codable, Equatable, Sendable {
        var displayWidth: Double
        var displayHeight: Double
        var contentOriginX: Double? = nil
        var contentOriginY: Double? = nil
        var contentFractionW: Double? = nil
        var contentFractionH: Double? = nil
        var live: Bool? = nil
        /// 远端窗口全屏了：本机的窗口跟着铺满屏幕。
        var fullScreen: Bool? = nil
        /// 远端窗口自己的红绿灯（点，相对窗口左上角；每个 x、y、宽、高）。本机的红绿灯叠在上面。
        var buttons: [Double]? = nil
    }

    // 与 `RemoteDesktopProtocol` 共用 `uTermFiles/RemoteDesktopSharedDTOs.swift` 中的光标与菜单 DTO，零字段拷贝。
    typealias Cursor = RemoteDesktopCursorImage
    typealias MenuItemDTO = RemoteDesktopMenuItem
    typealias MenuSnapshotDTO = RemoteDesktopMenuSnapshot
    typealias MenuRequestDTO = RemoteDesktopMenuRequest
    typealias MenuInvokeDTO = RemoteDesktopMenuInvoke

    struct FocusDTO: Codable, Equatable, Sendable {
        var isKey: Bool
    }

    /// 跨进程零拷贝 `IOSurface` 通知（定长 20 字节小端二进制，零 JSON 开销）。
    struct SurfaceFrameHeader: Equatable, Sendable {
        var surfaceID: UInt32
        var width: UInt32
        var height: UInt32
        var pixelFormat: UInt32
        var generation: UInt32

        static let byteCount = 20

        func encode() -> Data {
            var data = Data(capacity: Self.byteCount)
            var s = surfaceID.littleEndian
            var w = width.littleEndian
            var h = height.littleEndian
            var f = pixelFormat.littleEndian
            var g = generation.littleEndian
            withUnsafeBytes(of: &s) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &w) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &h) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &f) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &g) { data.append(contentsOf: $0) }
            return data
        }

        static func decode(_ data: Data) -> SurfaceFrameHeader? {
            guard data.count >= Self.byteCount else { return nil }
            func u32(_ off: Int) -> UInt32 {
                data.withUnsafeBytes { raw in
                    var v: UInt32 = 0
                    memcpy(&v, raw.baseAddress!.advanced(by: off), 4)
                    return UInt32(littleEndian: v)
                }
            }
            return SurfaceFrameHeader(surfaceID: u32(0), width: u32(4), height: u32(8),
                                      pixelFormat: u32(12), generation: u32(16))
        }
    }

    /// 非全局 IOSurface（如 HEVC 软回退）时的 BGRA 原始像素兜底头（12 字节 + 紧跟 BGRA 像素）。
    struct BGRAFrameHeader: Equatable, Sendable {
        var width: UInt32
        var height: UInt32
        var bytesPerRow: UInt32
        static let byteCount = 12

        func encode(pixels: UnsafeRawBufferPointer) -> Data {
            var data = Data(capacity: Self.byteCount + pixels.count)
            var w = width.littleEndian
            var h = height.littleEndian
            var b = bytesPerRow.littleEndian
            withUnsafeBytes(of: &w) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &h) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &b) { data.append(contentsOf: $0) }
            if let base = pixels.baseAddress, pixels.count > 0 {
                data.append(base.assumingMemoryBound(to: UInt8.self), count: pixels.count)
            }
            return data
        }

        static func decode(_ data: Data) -> (BGRAFrameHeader, Data)? {
            guard data.count >= Self.byteCount else { return nil }
            func u32(_ off: Int) -> UInt32 {
                data.withUnsafeBytes { raw in
                    var v: UInt32 = 0
                    memcpy(&v, raw.baseAddress!.advanced(by: off), 4)
                    return UInt32(littleEndian: v)
                }
            }
            let hdr = BGRAFrameHeader(width: u32(0), height: u32(4), bytesPerRow: u32(8))
            return (hdr, data.subdata(in: Self.byteCount..<data.count))
        }
    }

    /// 跨进程键鼠输入轻量化事件（由代理进程发回主进程经 QP0 / TCP 投递给远端 Mac）。
    enum InputEvent: Codable, Equatable, Sendable {
        case move(x: Float, y: Float)
        case button(buttonRaw: UInt8, down: Bool, clickCount: UInt8, x: Float, y: Float, modifiersRaw: UInt16)
        case scroll(dx: Float, dy: Float, precise: Bool, phaseRaw: UInt8, momentumRaw: UInt8, timestampNanos: UInt64? = nil)
        case key(code: UInt16, down: Bool, modifiersRaw: UInt16)
        case text(String)

        /// 松开键盘键、鼠标键。
        var isRelease: Bool {
            switch self {
            case .button(_, let down, _, _, _, _), .key(_, let down, _): return !down
            case .move, .scroll, .text: return false
            }
        }
    }

    /// 阻塞写满一帧（用于独立发送队列；写入失败返回 false）。
    @discardableResult
    static func writeFrame(fd: Int32, kind: Kind, windowID: UInt32 = 0, payload: Data = Data()) -> Bool {
        guard payload.count <= maxPayloadBytes else { return false }
        var hdr = [UInt8](repeating: 0, count: headerBytes)
        hdr[0] = kind.rawValue
        var wid = windowID.littleEndian
        withUnsafeBytes(of: &wid) { raw in
            for i in 0..<4 { hdr[4 + i] = raw[i] }
        }
        var len = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &len) { raw in
            for i in 0..<4 { hdr[8 + i] = raw[i] }
        }
        guard writeAll(fd: fd, bytes: hdr) else { return false }
        if !payload.isEmpty {
            return payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return true }
                return writeAll(fd: fd, base: base, count: raw.count)
            }
        }
        return true
    }

    /// 阻塞读满一帧；EOF 或断开返回 nil。
    static func readFrame(fd: Int32) -> (kind: Kind, windowID: UInt32, payload: Data)? {
        var hdr = [UInt8](repeating: 0, count: headerBytes)
        guard readAll(fd: fd, buffer: &hdr) else { return nil }
        guard let kind = Kind(rawValue: hdr[0]) else { return nil }
        let (wid, len) = hdr.withUnsafeBytes { raw -> (UInt32, Int) in
            guard let base = raw.baseAddress else { return (0, -1) }
            var rawWID: UInt32 = 0
            var rawLen: UInt32 = 0
            memcpy(&rawWID, base.advanced(by: 4), 4)
            memcpy(&rawLen, base.advanced(by: 8), 4)
            return (UInt32(littleEndian: rawWID), Int(UInt32(littleEndian: rawLen)))
        }
        guard len >= 0, len <= maxPayloadBytes else { return nil }
        if len == 0 { return (kind, wid, Data()) }
        var data = Data(count: len)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return readAll(fd: fd, base: base, count: len)
        }
        return ok ? (kind, wid, data) : nil
    }

    private static func writeAll(fd: Int32, bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            return writeAll(fd: fd, base: base, count: raw.count)
        }
    }

    private static func writeAll(fd: Int32, base: UnsafeRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.write(fd, base.advanced(by: offset), count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            offset += n
        }
        return true
    }

    private static func readAll(fd: Int32, buffer: inout [UInt8]) -> Bool {
        buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            return readAll(fd: fd, base: base, count: raw.count)
        }
    }

    private static func readAll(fd: Int32, base: UnsafeMutableRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            offset += n
        }
        return true
    }
}

/// 独立代理窗口画布的画面与红绿灯几何排版（纯函数，供 `ProxyCanvasView` 与单测共用）。
nonisolated enum WindowProxyCanvasLayout {
    struct TrafficLightPlacement: Equatable, Sendable {
        var groupFrame: CGRect
        var spots: [CGRect]?
    }

    static let fallbackTrafficLightsFrame = CGRect(x: 6, y: 6, width: 92, height: 34)

    /// 计算视频画面在画布中的落点（左上角原点）。
    /// - 全屏（`fillsScreen == true`）或尚不知道远端窗口点宽时，按 `min(widthScale, heightScale)` 等比完整放入画布；
    /// - 普通窗口在拖拽改尺寸（尤其只改高度）的过渡帧期间，本机 `bounds` 已变而远端视频帧或 `contentFraction` 尚未追上，
    ///   按远端窗口点宽 1:1（超出本机屏幕可见区时按屏幕上限等比）锚定左上角并由画布裁剪右边/下边，既不拉伸文字，也不会在压矮高度时
    ///   把整条标题栏和左上角红绿灯跟着往左上角缩小浮动。
    static func pictureFrame(bounds: CGRect,
                             framePixelSize: CGSize,
                             contentFraction: CGSize,
                             remoteWindowSize: CGSize,
                             screenVisibleSize: CGSize?,
                             fillsScreen: Bool) -> CGRect {
        let fw = max(0.01, contentFraction.width)
        let fh = max(0.01, contentFraction.height)

        var targetPicture = bounds
        if framePixelSize.width >= 16, framePixelSize.height >= 16,
           bounds.width >= 16, bounds.height >= 16 {
            let effW = framePixelSize.width * fw
            let effH = framePixelSize.height * fh
            let frameAspect = effW / max(1, effH)
            let boundsAspect = bounds.width / max(1, bounds.height)
            if abs(frameAspect - boundsAspect) / max(frameAspect, boundsAspect) > 0.015 {
                if !fillsScreen, remoteWindowSize.width > 0 {
                    let screenFit: CGFloat
                    if let vis = screenVisibleSize, vis.width > 0, vis.height > 0, remoteWindowSize.height > 0 {
                        screenFit = min(1, min(vis.width / max(1, remoteWindowSize.width), vis.height / max(1, remoteWindowSize.height)))
                    } else {
                        screenFit = 1
                    }
                    let targetW = max(1, (remoteWindowSize.width * screenFit).rounded())
                    targetPicture = CGRect(
                        x: 0, y: 0,
                        width: targetW,
                        height: max(1, (targetW / max(0.01, frameAspect)).rounded())
                    )
                } else {
                    let fitScale = min(bounds.width / max(1, effW), bounds.height / max(1, effH))
                    targetPicture = CGRect(
                        x: 0, y: 0,
                        width: max(1, (effW * fitScale).rounded()),
                        height: max(1, (effH * fitScale).rounded())
                    )
                }
            }
        }
        // 只差几行像素（窗口和画面尺寸差 1 点、取整）：没盖住的地方是系统补的黑。裁掉、别为它缩放整幅画面，缩了会发虚。
        if fw > 0.9975 { targetPicture.size.width *= fw }
        if fh > 0.9975 { targetPicture.size.height *= fh }
        return targetPicture
    }

    static func trafficLightPlacement(pictureFrame: CGRect,
                                      remoteWindowWidth: CGFloat,
                                      remoteButtons: [CGRect]) -> TrafficLightPlacement {
        let scale = remoteWindowWidth > 0 && pictureFrame.width > 0 ? pictureFrame.width / remoteWindowWidth : 0
        let spots = remoteButtons.map {
            CGRect(x: pictureFrame.minX + $0.minX * scale, y: pictureFrame.minY + $0.minY * scale,
                   width: $0.width * scale, height: $0.height * scale)
        }
        guard scale > 0, spots.count == 3, let first = spots.first else {
            return TrafficLightPlacement(groupFrame: fallbackTrafficLightsFrame, spots: nil)
        }
        // 四周留足胶囊覆盖边距（完整盖住 macOS 26/27 ScreenCaptureKit `[📺👤]` 液态玻璃胶囊边框），
        // 同时左/上夹在 >= 4 pt 以避开 16 pt 窗口外圆角弧线，并维持三个按钮在胶囊内居中。
        let union = spots.dropFirst().reduce(first) { $0.union($1) }
        var group = union.insetBy(dx: -8.5, dy: -6.5)
        if group.minX < 4 {
            let trim = 4 - group.minX
            group.origin.x = 4
            group.size.width = max(union.width, group.width - trim)
        }
        if group.minY < 4 {
            let trim = 4 - group.minY
            group.origin.y = 4
            group.size.height = max(union.height, group.height - trim)
        }
        return TrafficLightPlacement(
            groupFrame: group,
            spots: spots.map { $0.offsetBy(dx: -group.minX, dy: -group.minY) }
        )
    }

    /// 解析远端几何消息里的红绿灯位置；调大小途中辅助功能瞬时漏读（`values == nil`）时保留已知位置，
    /// 避免退回左上角兜底色块造成红绿灯跳动。
    static func mergedRemoteButtons(incoming values: [Double]?, previous: [CGRect]) -> [CGRect] {
        if let values, values.count == 12, values.allSatisfy({ $0.isFinite && abs($0) < 100_000 }) {
            let parsed = stride(from: 0, to: 12, by: 4).map {
                CGRect(x: values[$0], y: values[$0 + 1], width: values[$0 + 2], height: values[$0 + 3])
            }
            if parsed.allSatisfy({ $0.width > 0 && $0.height > 0 }) {
                return parsed
            }
        }
        return previous
    }
}
