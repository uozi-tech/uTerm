import CoreGraphics
import Foundation

/// 把一个 Provider 目标接到远程桌面的界面上：查看器窗口、画布、键盘条都是远程桌面的那一套，只读
/// `RemoteDesktopSession`；这里替它开 Provider 的会话，把画面与状态推过去，把它交来的输入翻成 `input-v1`。
@MainActor
final class ProviderDesktopSource: RemoteDesktopExternalSource {
    let target: ProviderTarget
    private let makeViewer: @MainActor (ProviderStreamOptions) -> ProviderViewerModel?
    private var viewer: ProviderViewerModel?
    private weak var session: RemoteDesktopSession?
    private var translator: ProviderDesktopInputTranslator
    private var shownSize: CGSize?
    /// 这一次打开有没有出过画面：出过之后停下是「已结束」，没出过是「打不开」。
    private var streamed = false
    /// 正在替用户划的系统手势。划的时候手指的输入先不收：两根手指的坐标混在一起谁也划不成。
    private var gesture: Task<Void, Never>?
    /// 本机最近一次转成了横的还是竖的，目标还没跟上；还不能控制时先记着。
    private var wantedLandscape: Bool?
    private var following: Task<Void, Never>?
    /// 跟着本机转时，等画面换过来最多这么久，没换就再转一次（见 `startFollowing`）。测试里缩短。
    var followPatience: Duration = .seconds(4)

    /// - Parameter makeViewer: 每次打开（第一次、失败后重试）按给的画面参数新建一个查看器；账户没了、还没授权时返回 nil。
    init(target: ProviderTarget, makeViewer: @escaping @MainActor (ProviderStreamOptions) -> ProviderViewerModel?) {
        self.target = target
        self.makeViewer = makeViewer
        translator = ProviderDesktopInputTranslator(profile: Self.expectedProfile(target), target: target)
    }

    /// 建一个由这个目标供画面的远程桌面会话。`maxWidth` / `maxHeight` 是本机屏幕的像素，Provider 按它缩放、不放大。
    static func session(target: ProviderTarget, maxWidth: Int, maxHeight: Int, maxFrameRate: Int?,
                        makeViewer: @escaping @MainActor (ProviderStreamOptions) -> ProviderViewerModel?) -> RemoteDesktopSession {
        RemoteDesktopSession(client: .standIn(name: target.name), maxWidth: maxWidth, maxHeight: maxHeight,
                             maxFrameRate: maxFrameRate,
                             source: ProviderDesktopSource(target: target, makeViewer: makeViewer))
    }

    private static func expectedProfile(_ target: ProviderTarget) -> ProviderInputProfile {
        target.knownKind == .iosVM ? .touch : .pointer
    }

    private var profile: ProviderInputProfile { viewer?.profile ?? Self.expectedProfile(target) }

    // MARK: - RemoteDesktopExternalSource

    func open(_ session: RemoteDesktopSession) {
        viewer?.close()
        viewer = nil
        self.session = session
        streamed = false
        shownSize = nil
        // 横竖都按长边要：目标转向、本机转屏都不用再改一次。
        let pixels = session.requestedPixels
        let side = min(8192, max(pixels.width, pixels.height))
        var options = ProviderStreamOptions()
        options.box = ProviderPixelSize(width: side, height: side)
        if let rate = session.requestedFrameRate { options.maxFps = max(1, min(120, rate)) }
        guard let viewer = makeViewer(options) else {
            session.externalStateChanged(.failed(ProviderCopy.stopped(.needsAuthorization)))
            return
        }
        self.viewer = viewer
        translator = ProviderDesktopInputTranslator(profile: profile, target: target)
        let receiver = session.receiver
        viewer.setOutput { image, bytes, nanos in
            receiver.showExternalImage(image, bytes: bytes, decodeNanos: nanos)
        }
        viewer.onChange = { [weak self, weak viewer] in
            guard let self, let viewer, viewer === self.viewer else { return }
            self.sync(viewer)
        }
        viewer.start()
        sync(viewer)
    }

    func close() {
        gesture?.cancel()
        gesture = nil
        following?.cancel()
        following = nil
        wantedLandscape = nil
        viewer?.close()
        viewer = nil
        session = nil
    }

    func send(_ input: RemoteDesktopInput) {
        guard let viewer, gesture == nil else { return }
        for output in translator.translate(input, display: viewer.displaySize) {
            switch output {
            case .message(let message): viewer.send(message)
            case .paste(let text): viewer.paste(text)
            }
        }
    }

    func setPaused(_ paused: Bool) {
        if paused { translator.reset() }
        viewer?.setPaused(paused)
    }

    var acceptsPaste: Bool {
        profile == .touch ? target.has(.text) : target.has(.clipboard)
    }

    func paste(_ content: RemoteDesktopPaste) throws {
        guard case .text(let text) = content else { throw ProviderDesktopPasteError.textOnly }
        let limit = profile == .touch ? ProviderInputMessage.maxTextBytes : ProviderInputMessage.maxClipboardBytes
        guard text.utf8.count <= limit else { throw ProviderDesktopPasteError.tooLong }
        viewer?.paste(text)
    }

    var prefersDirectTouch: Bool { profile == .touch }

    /// `pointer` 档的目标把自己的指针画进了画面。
    var pictureCarriesPointer: Bool { profile == .pointer }

    var actions: [RemoteDesktopExternalAction] {
        guard profile == .touch else { return [] }
        var actions: [RemoteDesktopExternalAction] = []
        if target.has(.hardware) {
            actions += [
                RemoteDesktopExternalAction(id: ProviderInputMessage.Hardware.home.rawValue, symbol: "house",
                                            title: String(localized: "主屏幕", comment: "iOS 设备的主屏幕键")),
                RemoteDesktopExternalAction(id: ProviderInputMessage.Hardware.power.rawValue, symbol: "lock",
                                            title: String(localized: "锁定", comment: "iOS 设备的电源键")),
            ]
        }
        if target.has(.rotate) {
            actions += [
                RemoteDesktopExternalAction(id: Self.rotatePrefix + ProviderInputMessage.Turn.left.rawValue,
                                            symbol: "rotate.left", title: String(localized: "向左旋转"), repeats: true),
                RemoteDesktopExternalAction(id: Self.rotatePrefix + ProviderInputMessage.Turn.right.rawValue,
                                            symbol: "rotate.right", title: String(localized: "向右旋转"), repeats: true),
            ]
        }
        if target.has(.hardware) {
            actions += [
                RemoteDesktopExternalAction(id: ProviderInputMessage.Hardware.volumeUp.rawValue, symbol: "speaker.wave.3",
                                            title: String(localized: "调高音量"), repeats: true),
                RemoteDesktopExternalAction(id: ProviderInputMessage.Hardware.volumeDown.rawValue, symbol: "speaker.wave.1",
                                            title: String(localized: "调低音量"), repeats: true),
            ]
        }
        return actions
    }

    private static let rotatePrefix = "rotate."

    var gestures: [RemoteDesktopExternalAction] {
        guard profile == .touch else { return [] }
        return ProviderSystemGesture.allCases.map {
            RemoteDesktopExternalAction(id: $0.rawValue, symbol: $0.symbol, title: $0.title)
        }
    }

    private func run(_ path: ProviderSystemGesture, on viewer: ProviderViewerModel) {
        gesture?.cancel()
        // 手指还按着的先放开：接着来的是另一根手指的一次完整触摸。
        translator.reset()
        viewer.send(.release)
        gesture = Task { [weak self, weak viewer] in
            for step in path.steps {
                guard !Task.isCancelled, let viewer else { break }
                viewer.send(.touch(step.phase, x: step.x, y: step.y))
                try? await Task.sleep(for: step.pause)
            }
            guard let self, !Task.isCancelled else { return }
            self.gesture = nil
        }
    }

    // MARK: - 跟着本机转

    func follow(landscape: Bool) {
        guard profile == .touch, target.has(.rotate) else { return }
        wantedLandscape = landscape
        startFollowing()
    }

    /// 只问画面是横是竖，不问是哪一种横：画面总是摆正的，两种横看着一样。
    ///
    /// 目标此刻的确切朝向这边不知道。竖变横往右转、横变竖往左转，一去一回正好抵消；碰上目标停在另一种横上时，
    /// 往左转的第一下会被它改成半圈（倒置的竖屏手机不支持），还是横的，再往左一下就竖了。所以最多转两次。
    private func startFollowing() {
        following?.cancel()
        guard let landscape = wantedLandscape, viewer?.canControl == true else { return }
        following = Task { [weak self] in
            for _ in 0..<2 {
                guard let self, !Task.isCancelled, let viewer = self.viewer, viewer.canControl,
                      Self.isLandscape(viewer) == !landscape else { break }
                self.translator.reset()
                viewer.rotate(landscape ? .right : .left, quietly: true)
                let deadline = ContinuousClock.now + self.followPatience
                while ContinuousClock.now < deadline, !Task.isCancelled, !viewer.rotationRefused,
                      Self.isLandscape(viewer) == !landscape {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                // 前台的应用转不了那个方向（手机的主屏幕）：和真机一样留在原处，不出声。
                if viewer.rotationRefused { break }
            }
            guard let self, !Task.isCancelled else { return }
            self.wantedLandscape = nil
            self.following = nil
        }
    }

    private static func isLandscape(_ viewer: ProviderViewerModel) -> Bool? {
        guard let size = viewer.displaySize ?? viewer.contentSize, size.width != size.height else { return nil }
        return size.width > size.height
    }

    func perform(_ action: RemoteDesktopExternalAction) {
        guard let viewer else { return }
        if let path = ProviderSystemGesture(rawValue: action.id) {
            run(path, on: viewer)
        } else if action.id.hasPrefix(Self.rotatePrefix),
           let direction = ProviderInputMessage.Turn(rawValue: String(action.id.dropFirst(Self.rotatePrefix.count))) {
            // 自己动手转了：不再替他转。
            following?.cancel()
            following = nil
            wantedLandscape = nil
            // 那一头会自己放开按着的触摸与键：这里跟着忘掉。
            translator.reset()
            viewer.rotate(direction)
        } else if let key = ProviderInputMessage.Hardware(rawValue: action.id) {
            viewer.send(.hardware(key, down: true))
            viewer.send(.hardware(key, down: false))
        }
    }

    // MARK: - 状态

    private func sync(_ viewer: ProviderViewerModel) {
        guard let session else { return }
        if let size = viewer.contentSize {
            if let shownSize, shownSize != size {
                // 目标转了向或换了显示模式：查看器已经让那一头放开全部按键与触摸。
                translator.reset()
            }
            shownSize = size
            let codec = viewer.streamConfig.flatMap { RemoteVideoCodec(rawValue: $0.codec) }
            let frameRate = viewer.streamConfig?.maxFps.map { Int($0.rounded()) }
            session.externalConfigured(displaySize: viewer.displaySize ?? size, streamWidth: Int(size.width),
                                       streamHeight: Int(size.height), canControl: viewer.canControl,
                                       controlNote: viewer.input == .busy ? Self.busyNote : nil,
                                       codec: codec, frameRate: frameRate)
        }
        switch viewer.phase {
        case .connecting:
            session.externalStateChanged(.connecting)
        case .streaming:
            streamed = true
            session.externalStateChanged(.streaming)
        case .reconnecting(let detail):
            session.externalStateChanged(.reconnecting(detail ?? ""))
        case .suspended:
            session.externalStateChanged(.reconnecting(""))
        case .stopped(let reason, let detail):
            let text = [ProviderCopy.stopped(reason), detail ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
            session.externalStateChanged(streamed ? .ended(text) : .failed(text))
        }
        if wantedLandscape != nil, following == nil { startFollowing() }
        session.externalMeasured(latency: viewer.measure?.latency, roundTripMillis: viewer.measure?.roundTripMillis)
        session.externalSystemStatsUpdated(viewer.systemStats)
        session.externalRouted(viewer.route.map(ProviderCopy.route))
        if let notice = viewer.notice {
            viewer.dismissNotice()
            session.externalNote(notice)
        }
    }

    private static var busyNote: String {
        String(localized: "已有别处在控制这个目标，现在只能观看。")
    }
}

nonisolated enum ProviderDesktopPasteError: LocalizedError {
    case textOnly
    case tooLong

    var errorDescription: String? {
        switch self {
        case .textOnly: String(localized: "这个目标只能粘贴文字。")
        case .tooLong: String(localized: "文字太长，请分几次发送。")
        }
    }
}

/// 手机上从屏幕边缘起手的系统手势，替用户划一遍。坐标是摆正后的画面上的 0..1，横竖都一样；
/// 从边上起手的触摸由 Provider 认成边缘手势（协议 7.3）。
nonisolated enum ProviderSystemGesture: String, CaseIterable, Sendable {
    case appSwitcher = "gesture.appSwitcher"
    case controlCenter = "gesture.controlCenter"
    case notifications = "gesture.notifications"

    struct Step: Equatable, Sendable {
        var phase: ProviderInputMessage.TouchPhase
        var x: Double
        var y: Double
        /// 发完之后停多久再走下一步。
        var pause: Duration
    }

    var symbol: String {
        switch self {
        case .appSwitcher: "square.on.square"
        case .controlCenter: "switch.2"
        case .notifications: "bell"
        }
    }

    var title: String {
        switch self {
        case .appSwitcher: String(localized: "App 切换器", comment: "iOS 的多任务界面")
        case .controlCenter: String(localized: "控制中心", comment: "iOS 的控制中心")
        case .notifications: String(localized: "通知中心", comment: "iOS 的通知中心")
        }
    }

    var steps: [Step] {
        switch self {
        // 上滑到中间停住再松手，才是切换器；不停就成了回主屏幕。
        case .appSwitcher: Self.swipe(x: 0.5, from: 0.999, to: 0.55, hold: .milliseconds(500))
        case .controlCenter: Self.swipe(x: 0.93, from: 0.001, to: 0.5, hold: .zero)
        case .notifications: Self.swipe(x: 0.2, from: 0.001, to: 0.7, hold: .zero)
        }
    }

    private static func swipe(x: Double, from: Double, to: Double, hold: Duration) -> [Step] {
        let count = 16
        let frame = Duration.milliseconds(16)
        var steps = [Step(phase: .down, x: x, y: from, pause: frame)]
        for index in 1...count {
            let y = from + (to - from) * Double(index) / Double(count)
            steps.append(Step(phase: .move, x: x, y: y, pause: index == count ? frame + hold : frame))
        }
        steps.append(Step(phase: .up, x: x, y: to, pause: .zero))
        return steps
    }
}
