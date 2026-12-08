import Foundation

// 给程序用的屏幕操作（computer use）：主控端的 AI 经 `utermctl` 截被控 Mac 的屏、点击、打字。消息 70–74，
// 能力 `computer-use`（见 `RemoteFeature.computerUse`）。方案见 `docs/computer-use-bridge-plan.md`。
//
// 线上的坐标一律是目标（显示器或窗口）的归一化坐标 0…1，左上角原点，同 `RemoteDesktopInput`。像素坐标只在主控端
// （截图的像素，`RemoteComputerUseGeometry`）。授权是主控端的事：协议里没有授权消息，被控端只认配对信任与
// 「允许远程桌面」。两端共用，也编进远控进程。

/// 主控端 → Mac：开一个屏幕会话（70，通道 0）。
nonisolated struct RemoteComputerUseOpenRequest: Codable, Equatable, Sendable {
    var requestID: UUID
    /// 给被控端指示条看的调用方名字（主控端从进程表核过的进程名，不是调用方自称的）。
    var agentName: String
    /// nil = 主显示器。
    var displayID: UInt32?
    /// 只操作一个窗口：坐标按窗口算（同远程桌面的窗口模式）。
    var windowID: UInt32?

    init(requestID: UUID = UUID(), agentName: String, displayID: UInt32? = nil, windowID: UInt32? = nil) {
        self.requestID = requestID
        self.agentName = agentName
        self.displayID = displayID
        self.windowID = windowID
    }
}

/// 会话操作的目标：一块显示器，或一个窗口。
nonisolated struct RemoteComputerUseTarget: Codable, Equatable, Sendable {
    /// 点尺寸（归一化坐标的基准）。
    var width: Double = 0
    var height: Double = 0
    /// 原生像素尺寸（截图按它等比缩）。
    var pixelWidth: Int = 0
    var pixelHeight: Int = 0
    var displayID: UInt32 = 0
    var windowID: UInt32?
    var windowTitle: String?

    init(width: Double = 0, height: Double = 0, pixelWidth: Int = 0, pixelHeight: Int = 0, displayID: UInt32 = 0,
         windowID: UInt32? = nil, windowTitle: String? = nil) {
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.displayID = displayID
        self.windowID = windowID
        self.windowTitle = windowTitle
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        width = try c.decodeIfPresent(Double.self, forKey: .width) ?? 0
        height = try c.decodeIfPresent(Double.self, forKey: .height) ?? 0
        pixelWidth = try c.decodeIfPresent(Int.self, forKey: .pixelWidth) ?? 0
        pixelHeight = try c.decodeIfPresent(Int.self, forKey: .pixelHeight) ?? 0
        displayID = try c.decodeIfPresent(UInt32.self, forKey: .displayID) ?? 0
        windowID = try c.decodeIfPresent(UInt32.self, forKey: .windowID)
        windowTitle = try c.decodeIfPresent(String.self, forKey: .windowTitle)
    }
}

/// Mac → 主控端：会话开好了（71，会话通道）。`failure != nil` 表示没开成，这时没有可用的通道。
nonisolated struct RemoteComputerUseInfo: Codable, Equatable, Sendable {
    enum Failure: String, Codable, Sendable {
        /// Mac 上没打开「允许远程桌面」。
        case disabled
        /// 没有屏幕录制授权。
        case screenPermission
        /// 找不到显示器之类。
        case captureFailed
        /// 要操作的窗口不在了。
        case windowGone
    }

    var requestID: UUID
    var failure: Failure?
    var message: String?
    /// 能注入鼠标键盘（远控进程有「辅助功能」授权）。false 时只能截图。
    var canControl: Bool = false
    var controlNote: String?
    var target: RemoteComputerUseTarget = .init()
    var displays: [RemoteDesktopDisplaySummary]?

    init(requestID: UUID, failure: Failure? = nil, message: String? = nil, canControl: Bool = false,
         controlNote: String? = nil, target: RemoteComputerUseTarget = .init(),
         displays: [RemoteDesktopDisplaySummary]? = nil) {
        self.requestID = requestID
        self.failure = failure
        self.message = message
        self.canControl = canControl
        self.controlNote = controlNote
        self.target = target
        self.displays = displays
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestID = try c.decode(UUID.self, forKey: .requestID)
        // 以后的 Mac 多一种失败原因时，老主控端照「采不到」处理，而不是整条解不开、等到超时。
        if let raw = try c.decodeIfPresent(String.self, forKey: .failure) {
            failure = Failure(rawValue: raw) ?? .captureFailed
        }
        message = try c.decodeIfPresent(String.self, forKey: .message)
        canControl = try c.decodeIfPresent(Bool.self, forKey: .canControl) ?? false
        controlNote = try c.decodeIfPresent(String.self, forKey: .controlNote)
        target = try c.decodeIfPresent(RemoteComputerUseTarget.self, forKey: .target) ?? .init()
        displays = try c.decodeIfPresent([RemoteDesktopDisplaySummary].self, forKey: .displays)
    }
}

nonisolated enum RemoteComputerUseButton: String, Codable, Sendable, CaseIterable {
    case left, right, middle

    var mouseButton: RemoteMouseButton {
        switch self {
        case .left: .left
        case .right: .right
        case .middle: .other
        }
    }
}

nonisolated enum RemoteComputerUseScrollUnit: String, Codable, Sendable {
    /// 鼠标滚轮的格数。
    case lines
    /// 点（Mac 的像素滚动）。
    case pixels
}

/// 归一化的一个点（0…1，左上角原点）。
nonisolated struct RemoteComputerUsePoint: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
}

/// 归一化的一块区域（0…1，左上角原点）。
nonisolated struct RemoteComputerUseRect: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    /// 夹进 0…1，宽高至少留一点。
    var clamped: RemoteComputerUseRect {
        let x0 = min(max(x, 0), 1), y0 = min(max(y, 0), 1)
        let x1 = min(max(x + width, 0), 1), y1 = min(max(y + height, 0), 1)
        return RemoteComputerUseRect(x: x0, y: y0, width: max(x1 - x0, 0.001), height: max(y1 - y0, 0.001))
    }
}

/// 一次截图要多大、什么格式。缺省值对齐 Anthropic computer use 工具建议的尺寸（长边 1456、约 115 万像素）。
nonisolated struct RemoteComputerUseShot: Codable, Equatable, Sendable {
    enum Format: String, Codable, Sendable {
        case png, jpeg
    }

    static let defaultMaxLongEdge = 1456
    static let defaultMaxPixels = 1_150_000

    var maxLongEdge: Int = defaultMaxLongEdge
    var maxPixels: Int = defaultMaxPixels
    /// 只截这一块（zoom）：按原生像素裁，再按上面两项缩。nil = 整个目标。
    var region: RemoteComputerUseRect?
    var format: Format = .png
    var includesCursor: Bool = true

    init(maxLongEdge: Int = defaultMaxLongEdge, maxPixels: Int = defaultMaxPixels, region: RemoteComputerUseRect? = nil,
         format: Format = .png, includesCursor: Bool = true) {
        self.maxLongEdge = maxLongEdge
        self.maxPixels = maxPixels
        self.region = region
        self.format = format
        self.includesCursor = includesCursor
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        maxLongEdge = try c.decodeIfPresent(Int.self, forKey: .maxLongEdge) ?? Self.defaultMaxLongEdge
        maxPixels = try c.decodeIfPresent(Int.self, forKey: .maxPixels) ?? Self.defaultMaxPixels
        region = try c.decodeIfPresent(RemoteComputerUseRect.self, forKey: .region)
        format = try c.decodeIfPresent(Format.self, forKey: .format) ?? .png
        includesCursor = try c.decodeIfPresent(Bool.self, forKey: .includesCursor) ?? true
    }
}

/// 一个动作。由被控端展开成事件序列（`RemoteComputerUsePlanner`）：按下与抬起、拖动的插值不分在几条消息里发，
/// 中继往返几百毫秒时也不会变成长按、拖断。修饰键与组合键用名字（`cmd` / `shift` / `option` / `control` / `fn`，
/// `cmd+shift+t`），在被控端解析。
nonisolated enum RemoteComputerUseAction: Codable, Equatable, Sendable {
    case screenshot(RemoteComputerUseShot)
    case move(x: Double, y: Double)
    case click(x: Double, y: Double, button: RemoteComputerUseButton, count: Int, modifiers: [String])
    case mouseDown(x: Double, y: Double, button: RemoteComputerUseButton)
    case mouseUp(x: Double, y: Double, button: RemoteComputerUseButton)
    case drag(path: [RemoteComputerUsePoint], button: RemoteComputerUseButton, modifiers: [String], durationMillis: Int)
    case scroll(x: Double, y: Double, dx: Double, dy: Double, unit: RemoteComputerUseScrollUnit, modifiers: [String])
    case key(combo: String, repeatCount: Int)
    case holdKey(combo: String, durationMillis: Int)
    case type(text: String)
    case cursor
    case windows
    case focusWindow(id: UInt32)
    case wait(millis: Int)

    /// 会注入鼠标或键盘的动作（要「辅助功能」、锁屏 / 验证框时拒绝）。
    var injectsInput: Bool {
        switch self {
        case .move, .click, .mouseDown, .mouseUp, .drag, .scroll, .key, .holdKey, .type: true
        case .screenshot, .cursor, .windows, .focusWindow, .wait: false
        }
    }

    /// 会打字的动作：安全输入（密码框）开着时拒绝。
    var typesKeys: Bool {
        switch self {
        case .key, .holdKey, .type: true
        default: false
        }
    }

    /// 日志里的动作名（不带内容）。
    var label: String {
        switch self {
        case .screenshot: "screenshot"
        case .move: "move"
        case .click: "click"
        case .mouseDown: "mouse-down"
        case .mouseUp: "mouse-up"
        case .drag: "drag"
        case .scroll: "scroll"
        case .key: "key"
        case .holdKey: "hold-key"
        case .type: "type"
        case .cursor: "cursor"
        case .windows: "windows"
        case .focusWindow: "focus"
        case .wait: "wait"
        }
    }
}

/// 主控端 → Mac：一次请求（72，会话通道）。
nonisolated struct RemoteComputerUseRequest: Codable, Equatable, Sendable {
    static let defaultSettleMillis = 250
    static let maxSettleMillis = 3000

    var requestID: UUID
    var action: RemoteComputerUseAction
    /// 做完等多久再回（让界面跟上）。nil = 250 ms，上限 3 s。
    var settleMillis: Int?
    /// 做完顺带截一张。
    var screenshotAfter: RemoteComputerUseShot?
    /// 主控端的人已经看过屏上的系统授权框、确认了这一个动作（见 `RemoteComputerUseError.Code.consentPrompt`）。
    /// 只跳过授权框那一条拒绝，别的照旧；只对这一条请求有效。
    var consentConfirmed: Bool?

    init(requestID: UUID = UUID(), action: RemoteComputerUseAction, settleMillis: Int? = nil,
         screenshotAfter: RemoteComputerUseShot? = nil, consentConfirmed: Bool? = nil) {
        self.requestID = requestID
        self.action = action
        self.settleMillis = settleMillis
        self.screenshotAfter = screenshotAfter
        self.consentConfirmed = consentConfirmed
    }

    var settle: Int {
        min(max(settleMillis ?? Self.defaultSettleMillis, 0), Self.maxSettleMillis)
    }
}

/// 失败的原因。`code` 与命令行的错误码一字不差（见 `ControlErrorCode`）；用字符串不用枚举：以后多一种码，
/// 老主控端照样解得开整条回复。
nonisolated struct RemoteComputerUseError: Codable, Equatable, Sendable, Error {
    enum Code {
        static let desktopDisabled = "desktop_disabled"
        static let screenPermission = "screen_permission"
        static let noControl = "no_control"
        static let screenLocked = "screen_locked"
        static let authPrompt = "auth_prompt"
        /// 屏上有系统授权框（「想要控制」「想要访问」，`UserNotificationCenter` 弹的）：输入动作先要主控端的人确认。
        /// 回复里附上那块框的截图（`ImageMeta.region` 是框的范围）。主控端确认后带 `consentConfirmed` 重发同一个动作。
        static let consentPrompt = "consent_prompt"
        static let secureInput = "secure_input"
        static let userActive = "user_active"
        static let windowGone = "window_gone"
        /// 没指定显示器的会话换到了另一块主显示器（或分辨率变了）：输入动作先拒绝，等程序重新截图。
        static let displayChanged = "display_changed"
        static let invalidKey = "invalid_key"
        static let captureFailed = "capture_failed"
        static let invalidRequest = "invalid_request"
    }

    var code: String
    var message: String
    /// 动作做到一半停下时，已经做完的步数（之后补发了没抬起的键）。
    var completedSteps: Int?

    init(code: String, message: String, completedSteps: Int? = nil) {
        self.code = code
        self.message = message
        self.completedSteps = completedSteps
    }
}

/// Mac → 主控端：一次请求的结果（73，会话通道）。图片字节不进 JSON（见 `RemoteComputerUseReplyFrame`）。
nonisolated struct RemoteComputerUseReply: Codable, Equatable, Sendable {
    struct ImageMeta: Codable, Equatable, Sendable {
        /// 像素尺寸。
        var width: Int
        var height: Int
        /// 截的是哪一块（归一化）；nil = 整个目标。
        var region: RemoteComputerUseRect?
        var format: RemoteComputerUseShot.Format
        var capturedAt: Date
    }

    var requestID: UUID
    var error: RemoteComputerUseError?
    /// 窗口挪了、改了大小时的新目标。
    var target: RemoteComputerUseTarget?
    var image: ImageMeta?
    /// 光标位置（归一化，可能在 0…1 之外：在目标外面）。
    var cursor: RemoteComputerUsePoint?
    var windows: [RemoteDesktopWindowSummary]?
    /// Mac 停在锁屏界面。
    var locked: Bool?
    /// 有人（本机或远程桌面）刚在操作这台 Mac。
    var humanActive: Bool?

    init(requestID: UUID, error: RemoteComputerUseError? = nil, target: RemoteComputerUseTarget? = nil,
         image: ImageMeta? = nil, cursor: RemoteComputerUsePoint? = nil, windows: [RemoteDesktopWindowSummary]? = nil,
         locked: Bool? = nil, humanActive: Bool? = nil) {
        self.requestID = requestID
        self.error = error
        self.target = target
        self.image = image
        self.cursor = cursor
        self.windows = windows
        self.locked = locked
        self.humanActive = humanActive
    }
}

/// 73 号消息的负载：`[u32 大端 JSON 长度][RemoteComputerUseReply 的 JSON][图片字节，可空]`。整条要放进一帧。
nonisolated enum RemoteComputerUseReplyFrame {
    /// 留给消息头、加密与链路分片的余量。
    static let maxBytes = RemoteConstants.maxFrameBytes - 64 * 1024

    static func encode(_ reply: RemoteComputerUseReply, image: Data?) -> Data {
        let json = RemoteJSON.encode(reply)
        var data = Data(capacity: 4 + json.count + (image?.count ?? 0))
        let length = UInt32(json.count)
        data.append(contentsOf: [UInt8(length >> 24), UInt8((length >> 16) & 0xFF),
                                 UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)])
        data.append(json)
        if let image { data.append(image) }
        return data
    }

    static func decode(_ payload: Data) throws -> (reply: RemoteComputerUseReply, image: Data?) {
        guard payload.count >= 4 else { throw RemoteProtocolError.malformedMessage }
        let base = payload.startIndex
        let length = payload[base..<(base + 4)].reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, payload.count >= 4 + length else { throw RemoteProtocolError.malformedMessage }
        let reply = try RemoteJSON.decode(RemoteComputerUseReply.self,
                                          from: Data(payload[(base + 4)..<(base + 4 + length)]))
        let rest = payload.count > 4 + length ? Data(payload[(base + 4 + length)...]) : nil
        return (reply, rest)
    }
}

/// 两个方向：结束会话（74，会话通道）。
nonisolated struct RemoteComputerUseClose: Codable, Equatable, Sendable {
    enum Reason: String, Codable, Sendable {
        /// 主控端放掉了（`utermctl mac release`、授权结束）。
        case released
        /// 被控 Mac 上有人点了指示条上的「停止」。
        case stoppedOnMac
        /// 太久没有请求。
        case idle
        /// 目标没了（窗口关了、连接要断了）。
        case targetGone
        case error
    }

    var reason: Reason

    init(reason: Reason) {
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reason = Reason(rawValue: try c.decode(String.self, forKey: .reason)) ?? .error
    }
}

/// 截图尺寸与坐标换算。两端同一份：被控端按它定截图多大，主控端按它把截图的像素换成归一化坐标。
nonisolated enum RemoteComputerUseGeometry {
    /// 原生像素 `native` 按 `shot` 的长边与像素上限等比缩小（不放大），取整、至少 1。带 `region` 时先裁。
    static func imageSize(native: (width: Int, height: Int), shot: RemoteComputerUseShot) -> (width: Int, height: Int) {
        var width = Double(max(native.width, 1)), height = Double(max(native.height, 1))
        if let region = shot.region?.clamped {
            width = max(1, width * region.width)
            height = max(1, height * region.height)
        }
        var scale = 1.0
        let longEdge = max(width, height)
        if shot.maxLongEdge > 0 { scale = min(scale, Double(shot.maxLongEdge) / longEdge) }
        if shot.maxPixels > 0 { scale = min(scale, (Double(shot.maxPixels) / (width * height)).squareRoot()) }
        return (max(1, Int((width * scale).rounded(.down))), max(1, Int((height * scale).rounded(.down))))
    }

    static func imageSize(target: RemoteComputerUseTarget, shot: RemoteComputerUseShot) -> (width: Int, height: Int) {
        imageSize(native: (target.pixelWidth, target.pixelHeight), shot: shot)
    }

    /// 截图上的像素（`imageSize` 那张图，`region` 是它截的那块）→ 目标的归一化坐标。
    static func normalized(pixel: (x: Double, y: Double), imageSize: (width: Int, height: Int),
                           region: RemoteComputerUseRect? = nil) -> RemoteComputerUsePoint {
        let area = region?.clamped ?? RemoteComputerUseRect(x: 0, y: 0, width: 1, height: 1)
        let fx = pixel.x / Double(max(imageSize.width, 1)), fy = pixel.y / Double(max(imageSize.height, 1))
        return RemoteComputerUsePoint(x: area.x + fx * area.width, y: area.y + fy * area.height)
    }

    /// 反过来：归一化坐标 → 截图上的像素。
    static func pixel(normalized point: RemoteComputerUsePoint, imageSize: (width: Int, height: Int),
                      region: RemoteComputerUseRect? = nil) -> (x: Double, y: Double) {
        let area = region?.clamped ?? RemoteComputerUseRect(x: 0, y: 0, width: 1, height: 1)
        return (((point.x - area.x) / area.width) * Double(imageSize.width),
                ((point.y - area.y) / area.height) * Double(imageSize.height))
    }
}
