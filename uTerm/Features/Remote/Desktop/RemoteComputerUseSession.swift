import Carbon.HIToolbox
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// 人最后一次操作这台 Mac 的时刻：任何一条远程桌面流上的输入、程序会话察觉到的本机鼠标移动。
/// 程序（computer use）的输入要让着人：人动过之后 3 秒内不替程序注入（`RemoteComputerUseSession`）。
/// 人的输入路上只写一下时间，不等锁之外的任何东西，不拖慢人的手感。任何线程。
nonisolated final class RemoteHumanInputClock: @unchecked Sendable {
    private let lock = NSLock()
    private var lastNanos: UInt64 = 0
    private var count: UInt64 = 0

    func touch(now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.lock(); lastNanos = now; count &+= 1; lock.unlock()
    }

    /// 每次 `touch` 加一：计划执行途中比对它，就知道人有没有插进来。
    var generation: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    func isActive(within nanos: UInt64, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return count > 0 && now >= lastNanos && now - lastNanos < nanos
    }
}

/// 一张编好的截图。
nonisolated struct RemoteComputerUseCapture: Sendable {
    var data: Data
    var width: Int
    var height: Int
    var format: RemoteComputerUseShot.Format
    var capturedAt: Date
}

/// 截图：ScreenCaptureKit 取一张（不开视频流，和正在推的远程桌面流互不影响），按 `shot` 定的尺寸缩、编成 PNG / JPEG。
/// 指示条不排除：截进去正好让程序知道 Mac 上有提示。
extension RemoteComputerUseCapture {
    /// 一条回复（连 JSON）要放进一帧：图片的预算。
    nonisolated static let imageBudget = RemoteComputerUseReplyFrame.maxBytes - 64 * 1024

    @MainActor
    static func capture(_ target: RemoteDesktopDisplay, shot: RemoteComputerUseShot) async throws -> RemoteComputerUseCapture {
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let filter: SCContentFilter
        if let windowID = target.windowID {
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                throw RemoteComputerUseError(code: RemoteComputerUseError.Code.windowGone,
                                             message: String(localized: "要操作的窗口不在了，可能已经关闭或挪到了别的桌面"))
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
        } else {
            var excludedIDs = RemoteCurtain.excludedWindowIDs
            var excluded = excludedIDs.isEmpty ? [] : content.windows.filter { excludedIDs.contains($0.windowID) }
            // 幕帘刚拉起时 WindowServer 可能尚未把 NSPanel 暴露给 SCShareableContent：短轮询等待全部幕帘窗口出现，
            // 避免 AI 截到黑幕帘。
            if !excludedIDs.isEmpty, excluded.count < excludedIDs.count {
                let clock = ContinuousClock()
                let deadline = clock.now + .milliseconds(250)
                while !excludedIDs.isEmpty, excluded.count < excludedIDs.count, clock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(25))
                    if let refreshed = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
                        content = refreshed
                        excludedIDs = RemoteCurtain.excludedWindowIDs
                        excluded = excludedIDs.isEmpty ? [] : content.windows.filter { excludedIDs.contains($0.windowID) }
                    }
                }
            }
            guard let display = content.displays.first(where: { $0.displayID == target.id }) else {
                throw RemoteComputerUseError(code: RemoteComputerUseError.Code.captureFailed,
                                             message: String(localized: "找不到 Mac 的显示器"))
            }
            filter = SCContentFilter(display: display, excludingWindows: excluded)
        }
        let size = RemoteComputerUseGeometry.imageSize(native: (target.pixelWidth, target.pixelHeight), shot: shot)
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.showsCursor = shot.includesCursor
        if let region = shot.region?.clamped {
            configuration.sourceRect = CGRect(x: region.x * target.bounds.width, y: region.y * target.bounds.height,
                                              width: region.width * target.bounds.width,
                                              height: region.height * target.bounds.height)
        }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        let capturedAt = Date()
        let format = shot.format
        let encoded = try await Task.detached { () throws -> (Data, RemoteComputerUseShot.Format) in
            try encode(image, preferred: format)
        }.value
        return RemoteComputerUseCapture(data: encoded.0, width: image.width, height: image.height, format: encoded.1,
                                        capturedAt: capturedAt)
    }

    /// 编码。超了一帧放得下的大小就换 JPEG、一档档降质量；最低一档还放不下回 `capture_failed`。
    nonisolated static func encode(_ image: CGImage, preferred: RemoteComputerUseShot.Format,
                                   budget: Int = imageBudget) throws -> (Data, RemoteComputerUseShot.Format) {
        if preferred == .png, let data = encoded(image, type: .png, quality: nil), data.count <= budget {
            return (data, .png)
        }
        for quality in [0.8, 0.65, 0.5, 0.35] {
            if let data = encoded(image, type: .jpeg, quality: quality), data.count <= budget { return (data, .jpeg) }
        }
        throw RemoteComputerUseError(code: RemoteComputerUseError.Code.captureFailed,
                                     message: String(localized: "截图太大，一次回复放不下，换小一点的尺寸再试"))
    }

    nonisolated static func encoded(_ image: CGImage, type: UTType, quality: Double?) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, type.identifier as CFString, 1, nil)
        else { return nil }
        var options: [CFString: Any] = [:]
        if let quality { options[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

extension RemoteSecureInput {
    /// 安全输入开着（不管是谁开的）。程序的打字宁可误拒。
    nonisolated static func isEnabled() -> Bool { IsSecureEventInputEnabled() }
}

/// 在自己的串行队列上按步注入一个动作计划。注入一律经全服务共享的注入锁（同一时刻只有一个程序在注入；
/// 人的远程桌面输入不等这把锁）。每一步之前看人有没有插进来、安全输入有没有打开：有就停下，补发还按着的键，
/// 回做到了第几步。
nonisolated final class RemoteComputerUseExecutor: @unchecked Sendable {
    struct Outcome: Equatable, Sendable {
        var completed: Int
        var interrupted: RemoteComputerUseError?
    }

    private let queue = DispatchQueue(label: "com.uozi.uTerm.remote.computer-use", qos: .userInitiated)
    private let injector: any RemoteDesktopInputSink
    private let gate: NSLock
    private let humanInput: RemoteHumanInputClock
    private let secureInput: @Sendable () -> Bool
    private let sleep: @Sendable (Int) -> Void

    init(injector: any RemoteDesktopInputSink, gate: NSLock, humanInput: RemoteHumanInputClock,
         secureInput: @escaping @Sendable () -> Bool,
         sleep: @escaping @Sendable (Int) -> Void = { millis in if millis > 0 { usleep(useconds_t(millis) * 1000) } }) {
        self.injector = injector
        self.gate = gate
        self.humanInput = humanInput
        self.secureInput = secureInput
        self.sleep = sleep
    }

    /// 只看一个窗口时窗口挪了：归一化坐标对应的范围跟着换。排在之后的计划前面。
    func updateBounds(_ bounds: CGRect) {
        let injector = self.injector
        queue.async { injector.updateBounds(bounds) }
    }

    func run(_ steps: [RemoteComputerUseStep]) async -> Outcome {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.runOnQueue(steps)) }
        }
    }

    /// 会话结束：松开还按着的鼠标键。
    func finish() {
        let injector = self.injector
        queue.async { injector.releaseButtons() }
    }

    private func runOnQueue(_ steps: [RemoteComputerUseStep]) -> Outcome {
        gate.lock()
        defer { gate.unlock() }
        let generation = humanInput.generation
        var executed: [RemoteDesktopInput] = []
        func stop(_ error: RemoteComputerUseError) -> Outcome {
            for release in RemoteComputerUsePlanner.releases(after: executed) { injector.inject(release) }
            var error = error
            error.completedSteps = executed.count
            return Outcome(completed: executed.count, interrupted: error)
        }
        for step in steps {
            switch step {
            case .pause(let millis):
                sleep(millis)
            case .input(let input):
                if humanInput.generation != generation {
                    return stop(RemoteComputerUseSession.userActiveError)
                }
                if Self.typesText(input), secureInput() {
                    return stop(RemoteComputerUseSession.secureInputError)
                }
                injector.inject(input)
                executed.append(input)
            }
        }
        return Outcome(completed: executed.count, interrupted: nil)
    }

    /// 会把字打进去的那一步（修饰键本身不算）。
    static func typesText(_ input: RemoteDesktopInput) -> Bool {
        switch input {
        case .text: true
        case .key(let code, let down, _): down && !RemoteComputerUsePlanner.isModifierCode(code)
        default: false
        }
    }
}

/// 被控端的一个程序屏幕会话（computer use，消息 70–74）。跑在远控进程里（没有远控进程时在 App 里）。
///
/// 和人的远程桌面共存：不开视频流、不碰 `desktopViewer`、不被人的远程桌面顶掉；截图单独取，输入和人的远程桌面
/// 走同一条注入路（`RemoteEventInjector`）但另一个注入器。人优先：人一动（远程桌面上的输入、本机鼠标），3 秒内程序
/// 的输入动作回 `user_active`。写死的拒绝：锁屏、系统验证框在屏上、安全输入开着（只拒打字）。系统授权框在屏上时
/// 输入动作先回 `consent_prompt`（附上框的截图），主控端的人确认后带 `consentConfirmed` 重发才做。不开帘幕。
@MainActor
final class RemoteComputerUseSession {
    static let idleLimit: Duration = .seconds(120)
    nonisolated static let humanPriorityNanos: UInt64 = 3_000_000_000
    /// 本机鼠标被挪开多远算有人动了（点）。
    nonisolated static let cursorDriftPoints: CGFloat = 4
    nonisolated static let maxWaitMillis = 60_000

    nonisolated static var userActiveError: RemoteComputerUseError {
        RemoteComputerUseError(code: RemoteComputerUseError.Code.userActive,
                               message: String(localized: "有人正在操作这台 Mac，等几秒再试"))
    }

    nonisolated static var secureInputError: RemoteComputerUseError {
        RemoteComputerUseError(code: RemoteComputerUseError.Code.secureInput,
                               message: String(localized: "Mac 已开启安全输入，程序不能输入文字。请用户自行输入。"))
    }

    let channel: UInt32
    let agentName: String
    let canControl: Bool
    private let deviceName: String
    private let link: RemoteLink
    private let environment: RemoteDesktopEnvironment
    private let humanInput: RemoteHumanInputClock
    private(set) var target: RemoteDesktopDisplay
    private var targetTitle: String?
    /// 开会话时没指定显示器也没指定窗口：每次请求都改取此刻的主显示器。没显示器的 Mac 上，主控端开不开远程桌面
    /// 会换掉整块显示器（占位屏 ↔ 2 倍的虚拟屏，`RemoteHeadlessDisplay`），记死开会话时那块的编号就再也找不到了。
    private let followsMainDisplay: Bool
    private let executor: RemoteComputerUseExecutor?
    private var tail: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private let idleLimit: Duration
    private(set) var isClosed = false
    /// 上一个动作做完时光标该在的地方（全局坐标）与回复时读到的光标位置：下一个动作前比对，察觉本机有人挪了鼠标。
    private var lastPlaced: CGPoint?
    private var lastSeen: CGPoint?
    /// 若本会话经锁屏授权插件免密码解锁或共享了幕帘持有权，记下其持有者 ID；结束时交还给服务端协调锁屏。
    private var curtainHolderID: UUID?
    private let autoUnlock: (@MainActor (_ holderID: UUID) async -> Bool)?
    private let releaseCurtainHolder: (@MainActor (_ holderID: UUID) -> Void)?
    /// 会话结束了（任何原因）。连接据此清掉自己的记录与指示条。
    var onClose: (@MainActor (RemoteComputerUseClose.Reason) -> Void)?

    init(channel: UInt32, agentName: String, deviceName: String, canControl: Bool, target: RemoteDesktopDisplay,
         targetTitle: String?, followsMainDisplay: Bool = false, link: RemoteLink,
         environment: RemoteDesktopEnvironment, humanInput: RemoteHumanInputClock,
         gate: NSLock, idleLimit: Duration = RemoteComputerUseSession.idleLimit,
         curtainHolderID: UUID? = nil,
         autoUnlock: (@MainActor (_ holderID: UUID) async -> Bool)? = nil,
         releaseCurtainHolder: (@MainActor (_ holderID: UUID) -> Void)? = nil) {
        self.channel = channel
        self.agentName = agentName
        self.deviceName = deviceName
        self.canControl = canControl
        self.target = target
        self.targetTitle = targetTitle
        self.followsMainDisplay = followsMainDisplay && target.windowID == nil
        self.link = link
        self.environment = environment
        self.humanInput = humanInput
        self.idleLimit = idleLimit
        self.curtainHolderID = curtainHolderID
        self.autoUnlock = autoUnlock
        self.releaseCurtainHolder = releaseCurtainHolder
        if canControl {
            let injector = environment.makeAgentInjector?(target) ?? environment.makeInjector(target, false)
            executor = RemoteComputerUseExecutor(injector: injector, gate: gate, humanInput: humanInput,
                                                 secureInput: environment.secureInputActive)
        } else {
            executor = nil
        }
        scheduleIdle()
    }

    var targetInfo: RemoteComputerUseTarget {
        RemoteComputerUseTarget(width: target.bounds.width, height: target.bounds.height, pixelWidth: target.pixelWidth,
                                pixelHeight: target.pixelHeight, displayID: target.id, windowID: target.windowID,
                                windowTitle: targetTitle)
    }

    /// 收到一条请求：按到达的先后一条条做。
    func handle(_ request: RemoteComputerUseRequest) {
        guard !isClosed else { return }
        scheduleIdle()
        let previous = tail
        tail = Task { [weak self] in
            await previous?.value
            guard let self, !self.isClosed else { return }
            let (reply, image) = await self.perform(request)
            guard !self.isClosed else { return }
            self.send(reply, image: image)
        }
    }

    /// `notify`：告诉主控端（Mac 上点了停止、闲太久）。主控端自己关的不用回。
    func close(reason: RemoteComputerUseClose.Reason, notify: Bool) {
        guard !isClosed else { return }
        isClosed = true
        idleTask?.cancel()
        idleTask = nil
        tail?.cancel()
        tail = nil
        executor?.finish()
        if let holderID = curtainHolderID {
            curtainHolderID = nil
            releaseCurtainHolder?(holderID)
        }
        if notify {
            link.send(RemoteMessage(.computerUseClose, channel: channel,
                                    payload: RemoteJSON.encode(RemoteComputerUseClose(reason: reason))))
        }
        AppLogger.notice("远控：\(self.deviceName) 上的 \(self.agentName) 的屏幕会话结束（\(reason.rawValue)）",
                         category: RemoteLog.category)
        onClose?(reason)
    }

    private func scheduleIdle() {
        idleTask?.cancel()
        let limit = idleLimit
        idleTask = Task { [weak self] in
            guard (try? await Task.sleep(for: limit)) != nil else { return }
            self?.close(reason: .idle, notify: true)
        }
    }

    private func send(_ reply: RemoteComputerUseReply, image: Data?) {
        let message = RemoteMessage(.computerUseReply, channel: channel,
                                    payload: RemoteComputerUseReplyFrame.encode(reply, image: image))
        let link = self.link
        // 截图不计入终端输出的背压：一张几百 KB，算进去的话镜像着的终端会以为链路堵了、改发快照。
        link.queue.async { link.sendOnQueue(message, countsTowardBackpressure: false) }
    }

    // MARK: - 做一条请求

    func perform(_ request: RemoteComputerUseRequest) async -> (RemoteComputerUseReply, Data?) {
        var reply = RemoteComputerUseReply(requestID: request.requestID)
        var image: Data?
        func fail(_ code: String, _ message: String) -> (RemoteComputerUseReply, Data?) {
            reply.error = RemoteComputerUseError(code: code, message: message)
            finishReply(&reply)
            return (reply, nil)
        }
        guard environment.isEnabled() else {
            return fail(RemoteComputerUseError.Code.desktopDisabled,
                        String(localized: "Mac 未开启远程桌面。在 Mac 的「设置 › 远程控制 › 高级」中开启。"))
        }
        // 锁屏时若已启用解锁、不在冷却期且授权插件已安装，走服务端 single-flight 免密码解锁并在幕帘背后执行；
        // 未装插件或冷却中安全回落到 `.screenLocked`，绝不盲打锁屏密码框。
        if canControl, environment.isScreenLocked(), let autoUnlock {
            let holderID = curtainHolderID ?? UUID()
            if await autoUnlock(holderID) {
                if isClosed {
                    releaseCurtainHolder?(holderID)
                    return fail(RemoteComputerUseError.Code.screenLocked,
                                String(localized: "那台 Mac 已锁定。程序不能解锁，请用户自行解锁。"))
                }
                curtainHolderID = holderID
            }
        }
        if let windowID = target.windowID {
            guard let window = environment.window(windowID) else {
                return fail(RemoteComputerUseError.Code.windowGone,
                            String(localized: "要操作的窗口不在了，可能已经关闭或挪到了别的桌面"))
            }
            if window.display.bounds != target.bounds { executor?.updateBounds(window.display.bounds) }
            target = window.display
            targetTitle = window.title
        } else {
            guard let display = environment.display(followsMainDisplay ? nil : target.id) else {
                return fail(RemoteComputerUseError.Code.captureFailed, String(localized: "找不到 Mac 的显示器"))
            }
            if display != target {
                let changed = display.id != target.id || display.bounds.size != target.bounds.size
                if display.bounds != target.bounds { executor?.updateBounds(display.bounds) }
                target = display
                lastPlaced = nil
                lastSeen = nil
                // 程序手里的坐标是照旧屏幕的截图算的，换了屏还照点会点到别处：先让它重新截图。
                if changed, request.action.injectsInput || isFocus(request.action) {
                    reply.target = targetInfo
                    return fail(RemoteComputerUseError.Code.displayChanged,
                                String(localized: "那台 Mac 的显示器已变更。请重新截图后再操作。"))
                }
            }
        }
        reply.target = targetInfo
        let action = request.action
        switch action {
        case .screenshot(let shot):
            switch await screenshot(shot) {
            case .success(let shot):
                reply.image = shot.meta
                image = shot.data
            case .failure(let error):
                reply.error = error
            }
            finishReply(&reply)
            return (reply, image)
        case .cursor:
            break
        case .windows:
            reply.windows = environment.listWindows(.onScreen)
        case .focusWindow(let id):
            if let refusal = refusal(for: action, consentConfirmed: request.consentConfirmed == true) {
                reply.error = refusal
                image = await consentImage(for: refusal, into: &reply)
            } else {
                await environment.raiseWindow(id)
                log(action, detail: String(id))
            }
        case .wait(let millis):
            try? await Task.sleep(for: .milliseconds(min(max(millis, 0), Self.maxWaitMillis)))
        case .move, .click, .mouseDown, .mouseUp, .drag, .scroll, .key, .holdKey, .type:
            if let refusal = refusal(for: action, consentConfirmed: request.consentConfirmed == true) {
                reply.error = refusal
                image = await consentImage(for: refusal, into: &reply)
            } else {
                await inject(action, into: &reply)
            }
        }
        if reply.error == nil {
            if action.injectsInput || isFocus(action) {
                try? await Task.sleep(for: .milliseconds(request.settle))
            }
            if let shot = request.screenshotAfter, !isClosed {
                switch await screenshot(shot) {
                case .success(let shot):
                    reply.image = shot.meta
                    image = shot.data
                case .failure(let error):
                    reply.error = error
                }
            }
        }
        finishReply(&reply)
        return (reply, image)
    }

    private func isFocus(_ action: RemoteComputerUseAction) -> Bool {
        if case .focusWindow = action { return true }
        return false
    }

    /// 光标、锁屏、有没有人在动，每条回复都带上。光标此刻的位置也记下来：下一个动作前比对。
    private func finishReply(_ reply: inout RemoteComputerUseReply) {
        let location = environment.cursorLocation?()
        if reply.cursor == nil, let location { reply.cursor = normalized(location) }
        lastSeen = location
        reply.locked = environment.isScreenLocked()
        reply.humanActive = humanInput.isActive(within: Self.humanPriorityNanos)
    }

    private func normalized(_ point: CGPoint) -> RemoteComputerUsePoint {
        let bounds = target.bounds
        return RemoteComputerUsePoint(x: (point.x - bounds.minX) / max(bounds.width, 1),
                                      y: (point.y - bounds.minY) / max(bounds.height, 1))
    }

    static var noControlMessage: String {
        String(localized: "那台 Mac 未授予「\(SystemControlPermission.current.name)」权限，仅可截图。请用户在那台 Mac 的「设置 › 远程控制」中授权。")
    }

    nonisolated static var consentPromptError: RemoteComputerUseError {
        RemoteComputerUseError(code: RemoteComputerUseError.Code.consentPrompt,
                               message: String(localized: "那台 Mac 上有系统授权框，操作会更改隐私设置。需要用户在 uTerm 中确认。"))
    }

    /// 注入前的拒绝条件（写死，不是开关）。`consentConfirmed`：主控端的人确认过这一个动作，只跳过系统授权框那一条。
    private func refusal(for action: RemoteComputerUseAction, consentConfirmed: Bool) -> RemoteComputerUseError? {
        guard canControl, executor != nil else {
            return RemoteComputerUseError(code: RemoteComputerUseError.Code.noControl, message: Self.noControlMessage)
        }
        if environment.isScreenLocked() {
            return RemoteComputerUseError(code: RemoteComputerUseError.Code.screenLocked,
                                          message: String(localized: "那台 Mac 已锁定。程序不能解锁，请用户自行解锁。"))
        }
        if environment.authPromptOnScreen() {
            return RemoteComputerUseError(code: RemoteComputerUseError.Code.authPrompt,
                                          message: String(localized: "那台 Mac 上有系统验证框。程序不能代为验证，请用户自行处理。"))
        }
        if !consentConfirmed, environment.consentPromptBounds() != nil {
            return Self.consentPromptError
        }
        if action.typesKeys, environment.secureInputActive() {
            return Self.secureInputError
        }
        if humanInput.isActive(within: Self.humanPriorityNanos) {
            return Self.userActiveError
        }
        // 上一个动作把光标放在 `lastPlaced`，回复时读到 `lastSeen`；现在光标离这两处都远了：有人在 Mac 前挪了鼠标。
        if let placed = lastPlaced, let seen = lastSeen, let now = environment.cursorLocation?(),
           Self.distance(now, seen) > Self.cursorDriftPoints, Self.distance(now, placed) > Self.cursorDriftPoints {
            humanInput.touch()
            lastPlaced = nil
            lastSeen = now
            return Self.userActiveError
        }
        return nil
    }

    /// 回 `consent_prompt` 时附上授权框那一块的截图，给主控端的人看。截不到就不附（不改错误）。
    private func consentImage(for refusal: RemoteComputerUseError,
                              into reply: inout RemoteComputerUseReply) async -> Data? {
        guard refusal.code == RemoteComputerUseError.Code.consentPrompt,
              let bounds = environment.consentPromptBounds(),
              let area = consentCaptureArea(bounds) else { return nil }
        let region = area.region
        guard let capture = environment.captureScreenshot,
              let result = try? await capture(area.display, RemoteComputerUseShot(maxLongEdge: Self.consentImageLongEdge,
                                                                            maxPixels: 0, region: region,
                                                                            includesCursor: false)) else { return nil }
        reply.image = RemoteComputerUseReply.ImageMeta(width: result.width, height: result.height, region: region,
                                                       format: result.format, capturedAt: result.capturedAt)
        return result.data
    }

    /// 授权框截图的长边（像素）：给人在面板上看清字就够了。
    nonisolated static let consentImageLongEdge = 900

    /// 框在哪块显示器上、占它的哪一块（归一化）。只看一个窗口的会话也按整块显示器截：框不在那个窗口里。
    private func consentCaptureArea(_ bounds: CGRect) -> (display: RemoteDesktopDisplay, region: RemoteComputerUseRect)? {
        var candidates: [RemoteDesktopDisplay] = []
        if target.windowID == nil { candidates.append(target) }
        candidates += environment.listDisplays().compactMap { environment.display($0.id) }
        if let main = environment.display(nil) { candidates.append(main) }
        for display in candidates where display.windowID == nil {
            let overlap = display.bounds.intersection(bounds)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0,
                  display.bounds.width > 0, display.bounds.height > 0 else { continue }
            let region = RemoteComputerUseRect(x: (overlap.minX - display.bounds.minX) / display.bounds.width,
                                               y: (overlap.minY - display.bounds.minY) / display.bounds.height,
                                               width: overlap.width / display.bounds.width,
                                               height: overlap.height / display.bounds.height).clamped
            return (display, region)
        }
        return nil
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }

    private func inject(_ action: RemoteComputerUseAction, into reply: inout RemoteComputerUseReply) async {
        guard let executor else { return }
        let steps: [RemoteComputerUseStep]
        switch RemoteComputerUsePlanner.plan(action, targetSize: target.bounds.size) {
        case .success(let planned): steps = planned
        case .failure(let error):
            reply.error = error
            return
        }
        let outcome = await executor.run(steps)
        if let interrupted = outcome.interrupted { reply.error = interrupted }
        lastPlaced = lastPointerPosition(steps, completed: outcome.completed) ?? lastPlaced
        log(action, detail: Self.describe(action))
    }

    /// 计划里做到的最后一个指针位置（全局坐标）。
    private func lastPointerPosition(_ steps: [RemoteComputerUseStep], completed: Int) -> CGPoint? {
        var done = 0
        var last: CGPoint?
        for step in steps {
            guard case .input(let input) = step else { continue }
            guard done < completed else { break }
            done += 1
            switch input {
            case .move(let x, let y), .button(_, _, _, let x, let y, _):
                last = RemoteDesktopGeometry.globalPoint(x: x, y: y, displayBounds: target.bounds)
            default:
                break
            }
        }
        return last
    }

    /// 日志里的动作细节：坐标、按键；打字只记字数，不记内容。
    static func describe(_ action: RemoteComputerUseAction) -> String {
        func p(_ x: Double, _ y: Double) -> String { String(format: "(%.3f, %.3f)", x, y) }
        switch action {
        case .move(let x, let y), .mouseDown(let x, let y, _), .mouseUp(let x, let y, _): return p(x, y)
        case .click(let x, let y, let button, let count, let modifiers):
            return "\(p(x, y)) \(button.rawValue)×\(count)" + (modifiers.isEmpty ? "" : " " + modifiers.joined(separator: "+"))
        case .drag(let path, _, _, _):
            return path.map { p($0.x, $0.y) }.joined(separator: "→")
        case .scroll(let x, let y, let dx, let dy, let unit, _): return "\(p(x, y)) \(dx),\(dy) \(unit.rawValue)"
        case .key(let combo, let count): return "\(combo)×\(count)"
        case .holdKey(let combo, let millis): return "\(combo) \(millis)ms"
        case .type(let text): return "\(text.count) 字"
        case .focusWindow(let id): return String(id)
        case .screenshot, .cursor, .windows, .wait: return ""
        }
    }

    private func log(_ action: RemoteComputerUseAction, detail: String) {
        AppLogger.notice("远控：\(self.deviceName) 上的 \(self.agentName) \(action.label) \(detail)", category: RemoteLog.category)
    }

    private struct Shot {
        var data: Data
        var meta: RemoteComputerUseReply.ImageMeta
    }

    private func screenshot(_ shot: RemoteComputerUseShot) async -> Result<Shot, RemoteComputerUseError> {
        guard let capture = environment.captureScreenshot else {
            return .failure(RemoteComputerUseError(code: RemoteComputerUseError.Code.captureFailed,
                                                   message: String(localized: "这台 Mac 不能截图")))
        }
        do {
            let result = try await capture(target, shot)
            return .success(Shot(data: result.data, meta: RemoteComputerUseReply.ImageMeta(
                width: result.width, height: result.height, region: shot.region?.clamped, format: result.format,
                capturedAt: result.capturedAt)))
        } catch let error as RemoteComputerUseError {
            return .failure(error)
        } catch {
            return .failure(RemoteComputerUseError(code: RemoteComputerUseError.Code.captureFailed,
                                                   message: String(localized: "截图失败：\(error.localizedDescription)")))
        }
    }
}
