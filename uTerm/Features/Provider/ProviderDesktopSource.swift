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
        viewer?.close()
        viewer = nil
        session = nil
    }

    func send(_ input: RemoteDesktopInput) {
        guard let viewer else { return }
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
                                            symbol: "rotate.left", title: String(localized: "向左旋转")),
                RemoteDesktopExternalAction(id: Self.rotatePrefix + ProviderInputMessage.Turn.right.rawValue,
                                            symbol: "rotate.right", title: String(localized: "向右旋转")),
            ]
        }
        if target.has(.hardware) {
            actions += [
                RemoteDesktopExternalAction(id: ProviderInputMessage.Hardware.volumeUp.rawValue, symbol: "speaker.wave.3",
                                            title: String(localized: "调高音量")),
                RemoteDesktopExternalAction(id: ProviderInputMessage.Hardware.volumeDown.rawValue, symbol: "speaker.wave.1",
                                            title: String(localized: "调低音量")),
            ]
        }
        return actions
    }

    private static let rotatePrefix = "rotate."

    func perform(_ action: RemoteDesktopExternalAction) {
        guard let viewer else { return }
        if action.id.hasPrefix(Self.rotatePrefix),
           let direction = ProviderInputMessage.Turn(rawValue: String(action.id.dropFirst(Self.rotatePrefix.count))) {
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
            session.externalConfigured(displaySize: viewer.displaySize ?? size, streamWidth: Int(size.width),
                                       streamHeight: Int(size.height), canControl: viewer.canControl,
                                       controlNote: viewer.input == .busy ? Self.busyNote : nil)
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
        session.externalMeasured(latency: viewer.measure?.latency, roundTripMillis: viewer.measure?.roundTripMillis)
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
