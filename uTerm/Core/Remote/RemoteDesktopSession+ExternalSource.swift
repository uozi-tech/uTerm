import CoreGraphics
import CoreVideo
import Foundation

// MARK: - 界面画廊

extension RemoteDesktopSession {
    /// 界面画廊（宣传截图）用：不连 Mac，把 `image` 当成 Mac 送来的画面，经画布的显示管线上屏。
    /// `windowID` 给了是「只看一个窗口」，nil 是整块屏幕。先让 `RemoteDesktopScreen` 带着这个会话（`started:`）
    /// 挂上画布，再调它。App 里不调。
    func showGalleryWindow(_ image: CVPixelBuffer, windowID: UInt32?, title: String?, pointSize: CGSize) {
        var shown = RemoteDesktopInfo(requestID: UUID())
        shown.displayWidth = pointSize.width
        shown.displayHeight = pointSize.height
        shown.streamWidth = CVPixelBufferGetWidth(image)
        shown.streamHeight = CVPixelBufferGetHeight(image)
        shown.canControl = true
        shown.windowID = windowID
        shown.windowTitle = title
        info = shown
        self.windowID = windowID
        contentFraction = CGSize(width: 1, height: 1)
        exactContentFraction = contentFraction
        contentOrigin = .zero
        awaitingFirstFrame = false
        state = .streaming
        receiver.showGalleryImage(image)
    }
}

/// 挂在 `RemoteDesktopSession` 上的外部会话生命周期对象（例如 `uterm-native-v1` 的租约续期与断连清理）。
@MainActor
protocol RemoteDesktopLifecycleOwner: AnyObject {
    func close()
}

// MARK: - 外部画面源

/// 画面与输入不走这个 App 自己的远程连接（Provider）。界面照旧只读 `RemoteDesktopSession`：起停、输入、暂停、
/// 粘贴由会话转给它，它把状态与解好的画面推回会话（`externalStateChanged`、`externalConfigured`、
/// `RemoteDesktopReceiver.showExternalImage`）。和上面的界面画廊一样不经 `RemoteMacClient`，
/// 所以这种会话的 `client` 只是个名字（`RemoteMacClient.standIn`）。
@MainActor
protocol RemoteDesktopExternalSource: AnyObject {
    /// 开始（或失败、结束后重新开始）供画面。
    func open(_ session: RemoteDesktopSession)
    func close()
    func send(_ input: RemoteDesktopInput)
    /// 画面没人看了（退到后台、窗口最小化）/ 又有人看了。
    func setPaused(_ paused: Bool)
    var acceptsPaste: Bool { get }
    /// 贴不过去的（它只收文字，来的是图片）抛一个带说明的错。
    func paste(_ content: RemoteDesktopPaste) throws
    /// 目标是触摸屏：点哪里就是哪里，手机的画布不用触控板式的指针。
    var prefersDirectTouch: Bool { get }
    /// 目标自己的指针已经画在画面里。界面这时不再显示本机的指针：两个指针大小、快慢都不一样，叠不到一起。
    var pictureCarriesPointer: Bool { get }
    /// 目标自己的实体键。Mac 的工具栏各画成一个按钮，iOS 排在悬浮的快捷操作面板里。
    var actions: [RemoteDesktopExternalAction] { get }
    /// 目标上要从屏幕边缘起手的系统手势（App 切换器、控制中心……）。只给 iOS：手指在那里起手会撞上本机自己的系统手势，
    /// Mac 上用鼠标拖没有这个问题。
    var gestures: [RemoteDesktopExternalAction] { get }
    func perform(_ action: RemoteDesktopExternalAction)
    /// 看画面的这台设备转成了横的 / 竖的，目标能转就跟着转。
    func follow(landscape: Bool)
}

nonisolated struct RemoteDesktopExternalAction: Identifiable, Equatable, Sendable {
    let id: String
    /// SF Symbol。
    let symbol: String
    let title: String
    /// 常要连着点几下的（音量、旋转）：点了之后面板不收起。
    var repeats = false
}

extension RemoteDesktopSession {
    var isExternal: Bool { external != nil }
    var prefersDirectTouch: Bool { external?.prefersDirectTouch ?? false }
    var pictureCarriesPointer: Bool { external?.pictureCarriesPointer ?? false }
    /// 此刻工具栏上该有的额外按钮；不能控制时一个也没有。
    var externalActions: [RemoteDesktopExternalAction] { canControl ? external?.actions ?? [] : [] }
    var externalGestures: [RemoteDesktopExternalAction] { canControl ? external?.gestures ?? [] : [] }
    /// 开流时要的最大像素与帧率，外部画面源照着向它那头要。
    var requestedPixels: (width: Int, height: Int) { (maxWidth, maxHeight) }
    var requestedFrameRate: Int? { maxFrameRate }

    func perform(_ action: RemoteDesktopExternalAction) {
        guard canControl else { return }
        external?.perform(action)
    }

    func followDevice(landscape: Bool) {
        external?.follow(landscape: landscape)
    }

    /// 外部画面源的状态变了。关掉之后迟到的不理。
    func externalStateChanged(_ new: State) {
        guard !isStopped, state != new else { return }
        awaitingFirstFrame = false
        state = new
    }

    /// 外部画面源报来画面的尺寸、编码规格与能不能控制。`controlNote`：只能看时底部的那句说明。
    func externalConfigured(displaySize: CGSize, streamWidth: Int, streamHeight: Int, canControl: Bool,
                            controlNote: String?, codec: RemoteVideoCodec? = nil, frameRate: Int? = nil) {
        guard !isStopped else { return }
        var shown = info ?? RemoteDesktopInfo(requestID: UUID())
        shown.displayWidth = displaySize.width
        shown.displayHeight = displaySize.height
        shown.streamWidth = streamWidth
        shown.streamHeight = streamHeight
        shown.canControl = canControl
        shown.controlNote = controlNote
        if let codec { shown.codec = codec }
        if let frameRate, frameRate > 0 { shown.frameRate = frameRate }
        guard info != shown else { return }
        info = shown
        syncUpscalerNominalSize()
    }

    /// 外部画面源报来的系统指标。没变就不写。
    func externalSystemStatsUpdated(_ stats: RemoteSystemStats?) {
        guard !isStopped, externalSystemStats != stats else { return }
        externalSystemStats = stats
    }

    /// 外部画面源量到的延迟与网络往返。没变就不写，免得读着它的界面白白重算。
    func externalMeasured(latency measured: RemoteDesktopLatency?, roundTripMillis: Int?) {
        guard !isStopped else { return }
        if latency != measured { latency = measured }
        if externalRoundTripMillis != roundTripMillis { externalRoundTripMillis = roundTripMillis }
    }

    /// 外部画面源走的路变了。
    func externalRouted(_ label: String?) {
        guard !isStopped, externalPathLabel != label else { return }
        externalPathLabel = label
    }

    func externalNote(_ text: String) {
        guard !isStopped else { return }
        onNote?(text)
    }
}
