import CoreGraphics
import CoreVideo
import Foundation

/// 被看的那块显示器；只看一个窗口时是那个窗口（`windowID` 不为 nil）。
nonisolated struct RemoteDesktopDisplay: Equatable, Sendable {
    /// 显示器号；只看一个窗口时是窗口所在的那块显示器。
    var id: UInt32
    /// 全局坐标（左上角原点，点），`CGEvent` 用的那套。只看一个窗口时是窗口开流那一刻的位置，之后窗口挪动、
    /// 改大小由画面来源报上来（`RemoteDesktopFrameSource.observeGeometry`）。
    var bounds: CGRect
    var pixelWidth: Int
    var pixelHeight: Int
    var windowID: UInt32? = nil
}

/// 画面来源：生产是 ScreenCaptureKit，测试是合成画面。
nonisolated protocol RemoteDesktopFrameSource: AnyObject, Sendable {
    /// 开始采集。`onFrame` 在来源自己的队列上调用，带 Mac 单调时钟的采集时刻（纳秒）。
    /// 屏幕没变化时来源不出帧（ScreenCaptureKit 的 idle 帧不交出来）。
    func start(onFrame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
               onStop: @escaping @Sendable (Error?) -> Void) async throws
    func stop()
    /// 静止精修用的那张：`frame`（之前交出去的某一帧）的高画质版本，没有就是 nil（照用 `frame`）。
    /// 采集要再缩一截时，运动帧用快的缩法，这里换成 Lanczos 从原始采集重缩。
    func refinedImage(of frame: CVPixelBuffer) -> CVPixelBuffer?
    /// 异步取静止精修画面（如 1:1 零拷贝 `x420` 主流在静止触发精修时后台单拍一张 `BGRA → xf44`，不阻塞 `link.queue`）。
    func fetchRefinedImage(of frame: CVPixelBuffer, completion: @escaping @Sendable (CVPixelBuffer?) -> Void)
    /// 只看一个窗口时：画面对应的范围变了（窗口挪动、改大小、菜单伸出窗口）就调 `handler`，在来源自己的队列上。
    /// `start` 之前调用。整块显示器的来源范围不变，不用管（默认实现什么都不做）。
    func observeGeometry(_ handler: @escaping @Sendable (RemoteDesktopFrameGeometry) -> Void)
    /// 只看一个窗口时：伸出窗口外的菜单、面板单独交给 `handler`（在来源自己的线程上），画面不再为它们缩小。`start` 之前调用。
    func observePopups(_ handler: @escaping @Sendable (RemotePopupOverlay) -> Void)
    /// 主控端放大了，此刻只看得见这一块（nil = 没放大）。来源可以改成只取这一块、按原生像素出，出的帧上带着取的
    /// 是哪一块（`RemoteFrameRegionTag`）。取不取、取多大由来源定；默认实现不理会，照旧出整块。任何线程。
    func setRegion(_ visible: RemoteDesktopRegion?)
    /// 只看一个窗口时：窗口改了大小，采集目标和要出的画面尺寸跟着换，**不重开**。换好之前到的帧还是旧尺寸，
    /// 推流器会先缩到新的编码尺寸顶着。默认实现不理会（之后的帧尺寸不变，推流器一直缩着）。
    func retarget(display: RemoteDesktopDisplay, width: Int, height: Int)
    /// 用户刚发来触控/键鼠输入：若采集源在微动省电低帧档，立即预唤醒回满帧率。
    func noteUserInput()
    /// 雷电 RDMA 数据面在开流后异步连通：不断流将采集源原地热切为原生 4 BPP 零编码格式（`l10r`/`32BGRA`）。
    func enableRawRDMA()
    /// 雷电 RDMA 数据面拆了：切回编码用的格式、帧率与降频调速，不断流。
    func disableRawRDMA()
}

nonisolated extension RemoteDesktopFrameSource {
    func retarget(display: RemoteDesktopDisplay, width: Int, height: Int) {}
    func refinedImage(of frame: CVPixelBuffer) -> CVPixelBuffer? { nil }
    func fetchRefinedImage(of frame: CVPixelBuffer, completion: @escaping @Sendable (CVPixelBuffer?) -> Void) {
        completion(refinedImage(of: frame))
    }
    func observeGeometry(_ handler: @escaping @Sendable (RemoteDesktopFrameGeometry) -> Void) {}
    func observePopups(_ handler: @escaping @Sendable (RemotePopupOverlay) -> Void) {}
    func setRegion(_ visible: RemoteDesktopRegion?) {}
    func noteUserInput() {}
    func enableRawRDMA() {}
    func disableRawRDMA() {}
}

/// 输入落点：生产是 `CGEvent` 注入，测试是记录器。在连接队列上调用。
nonisolated protocol RemoteDesktopInputSink: AnyObject, Sendable {
    func inject(_ input: RemoteDesktopInput)
    /// 把手机发来的图片 / 文字放进 Mac 的剪贴板，再替用户按一下 ⌘V。
    func paste(_ content: RemoteDesktopPaste)
    /// 把手机传来、已经落在本机的文件（视频）放进剪贴板，再替用户按一下 ⌘V。
    func pasteFile(at url: URL)
    /// 松开还按着的鼠标键。停流时调用：手机断开后发不来抬起事件。
    func releaseButtons()
    /// 只看一个窗口时：归一化坐标对应的范围变了（窗口挪动、改大小、菜单伸出窗口）。
    func updateBounds(_ bounds: CGRect)
    /// 只看一个窗口时：伸出窗口外、主控端也画出来了的菜单（全局坐标），指针可以点到那儿。nil = 没有。
    func updateReach(_ reach: CGRect?)
    /// 同步远端独立代理窗口在本机的焦点状态（获焦允许悬停预热，失焦立刻撤掉假激活态）。
    func setRemoteWindowFocused(_ focused: Bool)
    /// 源 Mac 出现本机物理键鼠操作时立即撤掉假激活态，防止停泊的远程桌面窗劫持源 Mac 快捷键。
    func deactivateFakeWindowFocus()
    /// 源 Mac 交接停泊让出前台后，若远端代理窗仍获焦则补预热一次假激活，防止远端窗口变灰失焦。
    func reprimeFakeWindowFocus()
    /// 窗口被跨屏停泊/归还移动后立即失效窗口表缓存。
    func invalidateWindowTargetCache()
    /// 输入不动 Mac 上的真实指针时（按进程投递，见 `RemoteWindowInputTarget`），主控端的指针该画在哪儿（全局坐标）。
    /// nil = 跟着 Mac 的真实指针走。在连接队列上读。
    var virtualPointer: CGPoint? { get }
    /// 按进程投递时最近一次鼠标指针相对目标窗口的归一化坐标（0…1；存在伸出菜单 `reach != nil` 时为 nil）。
    var virtualPointerNormalized: CGPoint? { get }
    /// 剪贴板已经放好了，只按一下 ⌘V（互传文件、截图时用）。
    func pressPaste()
    /// 画面上的归一化坐标对应的全局位置。
    func globalPoint(x: Float, y: Float) -> CGPoint?
}

nonisolated extension RemoteDesktopInputSink {
    func pressPaste() {}
    func globalPoint(x: Float, y: Float) -> CGPoint? { nil }
    func updateBounds(_ bounds: CGRect) {}
    func updateReach(_ reach: CGRect?) {}
    func setRemoteWindowFocused(_ focused: Bool) {}
    func deactivateFakeWindowFocus() {}
    func reprimeFakeWindowFocus() {}
    func invalidateWindowTargetCache() {}
    var virtualPointer: CGPoint? { nil }
    var virtualPointerNormalized: CGPoint? { nil }
}

/// Mac 的系统剪贴板（只读）：生产是 `NSPasteboard.general`，测试是内存里的假剪贴板。在连接队列上调用。
nonisolated protocol RemoteDesktopClipboardSource: AnyObject, Sendable {
    /// 每次有人写剪贴板就变（`NSPasteboard.changeCount`）。
    var changeCount: Int { get }
    /// 剪贴板里的纯文字；没有文字（图片、文件）时 nil。
    func text() -> String?
    /// 剪贴板里的文件或图片（给认得互传的 Mac 主控端）；没有、或不该往外送时 nil。
    func share() -> RemoteShareContent?
    /// 给 Mac 主控端时，这会儿剪贴板里的东西能不能往外送：机密的、对面刚送来的都不行。
    var isShareable: Bool { get }
    /// 里面什么都没有（刚清空、还没写进去时也是）。
    var isEmpty: Bool { get }
    /// 拖放剪贴板的版本号，和里面的文件。
    var dragChangeCount: Int { get }
    var dragIsEmpty: Bool { get }
    func dragged() -> RemoteShareContent?
}

nonisolated extension RemoteDesktopClipboardSource {
    func share() -> RemoteShareContent? { nil }
    var isShareable: Bool { true }
    var isEmpty: Bool { false }
    var dragChangeCount: Int { 0 }
    var dragIsEmpty: Bool { false }
    func dragged() -> RemoteShareContent? { nil }
}

/// 采集到的一帧，在来源队列、连接队列、编码器之间传递。
nonisolated struct RemoteCapturedFrame: @unchecked Sendable {
    let image: CVPixelBuffer
    let captureNanos: UInt64
    /// 跟上一张采集帧比，抽样点里变了几成（0…1）；nil = 没量（第一张、格式不认）。只用于诊断日志。
    var change: Double? = nil
    /// 这一帧画的是哪一块（nil = 整块），写进视频帧头。
    var region: RemoteDesktopRegion? = nil
    /// 本帧变化矩形（像素坐标），供雷电 RDMA 零编码直传计算脏条带掩码；nil 表示全帧。
    var dirtyRects: [CGRect]? = nil
}

/// 量相邻两张采集帧变了多少：在亮度平面（单平面格式就是整张图）上按 100×100 的格子抽字节，数有几成不一样。
/// 复用双预分配缓冲原地交换（120Hz 下零堆内存分配），并在同一块未改动 `IOSurface`（`seed` 相同）上直接短路返回 0。
nonisolated final class RemoteFrameChangeProbe: @unchecked Sendable {
    static let grid = 100
    private static let sampleCount = grid * grid
    private var previous: [UInt8] = []
    private var scratch = [UInt8](repeating: 0, count: RemoteFrameChangeProbe.sampleCount)
    private var previousSize = (0, 0)
    private var previousSeed: (surfaceID: UInt32, seed: UInt32)?

    func measure(_ image: CVPixelBuffer) -> Double? {
        let planar = CVPixelBufferIsPlanar(image)
        let width = planar ? CVPixelBufferGetWidthOfPlane(image, 0) : CVPixelBufferGetWidth(image)
        let height = planar ? CVPixelBufferGetHeightOfPlane(image, 0) : CVPixelBufferGetHeight(image)
        guard width > 0, height > 0 else { return nil }

        let surfaceInfo: (surfaceID: UInt32, seed: UInt32)? = CVPixelBufferGetIOSurface(image).map { ref in
            let s = ref.takeUnretainedValue()
            return (IOSurfaceGetID(s), IOSurfaceGetSeed(s))
        }
        if previousSize == (width, height), previous.count == Self.sampleCount,
           let surfaceInfo, let prev = previousSeed, surfaceInfo == prev {
            return 0
        }

        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(image, 0) : CVPixelBufferGetBytesPerRow(image)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(image, 0) : CVPixelBufferGetBaseAddress(image)
        else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let bytesPerPixel = max(1, stride / width)
        if scratch.count != Self.sampleCount {
            scratch = [UInt8](repeating: 0, count: Self.sampleCount)
        }
        for row in 0..<Self.grid {
            let rowBase = (row * height / Self.grid) * stride
            let outBase = row * Self.grid
            for column in 0..<Self.grid {
                scratch[outBase + column] = bytes[rowBase + (column * width / Self.grid) * bytesPerPixel]
            }
        }
        let hadPrevious = previousSize == (width, height) && previous.count == Self.sampleCount
        var changed = 0
        if hadPrevious {
            for index in 0..<Self.sampleCount where scratch[index] != previous[index] { changed += 1 }
        } else {
            previous = [UInt8](repeating: 0, count: Self.sampleCount)
        }
        swap(&previous, &scratch)
        previousSize = (width, height)
        previousSeed = surfaceInfo
        guard hadPrevious else { return nil }
        return Double(changed) / Double(Self.sampleCount)
    }
}

/// 一条连接上「此刻的」雷电 RDMA 发送通道。连接拆除、重建通道时只换这里的那一个，已经在推的流下一帧就跟上，
/// 不会拿着开流那一刻的旧通道（拆了之后永远发不出去）不放。连接在主线程上换，推流在连接队列上读，所以加锁。
nonisolated final class RemoteRDMASenderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var sender: RemoteRDMASenderChannel?

    var current: RemoteRDMASenderChannel? {
        get { lock.withLock { sender } }
        set { lock.withLock { sender = newValue } }
    }
}

/// 开流各步走到的时刻（日志用）：每步记的是「距开始多少毫秒」，不是这一步自己花的——采集和编码器有一段是并着走的。
/// 自己不加锁，由持有它的一方保证只在一条线程 / 队列上碰。
nonisolated struct RemoteDesktopOpenTiming: Sendable {
    private let startNanos: UInt64
    private(set) var steps: [(name: String, millis: Int)] = []

    init(startNanos: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        self.startNanos = startNanos
    }

    /// 同名的只认第一次。
    mutating func mark(_ name: String, at nanos: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        guard !steps.contains(where: { $0.name == name }) else { return }
        steps.append((name, nanos > startNanos ? Int((nanos - startNanos) / 1_000_000) : 0))
    }

    var summary: String {
        steps.map { "\($0.name) \($0.millis) ms" }.joined(separator: " · ")
    }
}
