import Foundation

/// 命令行这头的屏幕会话：每台 Mac 一个（经 `RemoteMacClient.openComputerUse`），同一个目标连续调用复用，目标或调用方
/// 变了关旧开新；授权结束（`ControlScreenGrants.onEnded`）时关掉。记着每台 Mac 最近一次整屏截图的像素尺寸：
/// 命令行给的坐标按它换成归一化坐标（没截过图时按缺省截图尺寸算）。
@MainActor
final class ControlMacScreens {
    /// 一台连上了的、配对过的 Mac。
    struct Located {
        let id: String
        let name: String
        let client: RemoteMacClient
    }

    typealias Locate = @MainActor (_ needle: String, _ session: UUID?) async throws(ControlFailure) -> Located

    /// 操作哪块屏（窗口或显示器）。
    struct TargetKey: Equatable, Sendable {
        var window: UInt32?
        var display: UInt32?
    }

    /// 坐标基准：目标，与按它截的整屏图有多大。
    struct Base: Equatable, Sendable {
        var target: RemoteComputerUseTarget
        var imageSize: (width: Int, height: Int)

        static func == (lhs: Base, rhs: Base) -> Bool {
            lhs.target == rhs.target && lhs.imageSize == rhs.imageSize
        }
    }

    struct Outcome {
        let macName: String
        let reply: RemoteComputerUseReply
        let image: Data?
        /// 这次请求之后的坐标基准（截了整屏就换成这张图的尺寸）。
        let base: Base
        let canControl: Bool
        let agentName: String
    }

    private struct State {
        let client: RemoteMacClient
        let handle: RemoteComputerUseHandle
        let key: TargetKey
        let agentName: String
        var target: RemoteComputerUseTarget
        var imageSize: (width: Int, height: Int)?
    }

    let grants: ControlScreenGrants
    private let locate: Locate
    private let finished: @MainActor (String) -> Void
    private var states: [String: State] = [:]
    /// 这台 Mac 的授权刚在本机指示条上被停掉：正在等回复的那一次回 `grant_stopped`。
    private var stoppedHere: Set<String> = []
    /// 闲着时被人点了停止（两头都算）：下一条命令先回停止码、不弹面板，程序据此停下来告诉用户；
    /// 用户要继续时再发的命令才重新问。只回一次，过了 `stopNoticeLifetime` 作废。
    private var idleStops: [String: (code: ControlErrorCode, at: Date)] = [:]
    /// 正在发请求的 Mac：这时被停由请求自己报（`closed`），不记到 `idleStops`。
    private var inFlight: Set<String> = []
    static let stopNoticeLifetime: TimeInterval = 15 * 60

    init(grants: ControlScreenGrants, locate: @escaping Locate, finished: @escaping @MainActor (String) -> Void = { _ in }) {
        self.grants = grants
        self.locate = locate
        self.finished = finished
        grants.onEnded = { [weak self] macID, reason in
            guard let self else { return }
            if reason == .stoppedHere { self.stoppedHere.insert(macID) }
            if !self.inFlight.contains(macID) {
                switch reason {
                case .stoppedHere: self.idleStops[macID] = (.grant_stopped, Date())
                case .stoppedOnMac: self.idleStops[macID] = (.stopped_on_mac, Date())
                default: break
                }
            }
            // 被控端停的：会话已经没了。其余的由这头告诉被控端收起指示条。
            self.close(macID: macID, reason: reason == .stoppedOnMac ? nil : .released)
        }
    }

    private static func stopFailure(_ code: ControlErrorCode, macName: String) -> ControlFailure {
        if code == .grant_stopped {
            return ControlFailure(code: .grant_stopped,
                                  message: String(localized: "这台 Mac 上有人点了「停止」，结束了对「\(macName)」屏幕的操作。不要自动重试，告诉用户"))
        }
        return ControlFailure(code: .stopped_on_mac,
                              message: String(localized: "「\(macName)」上有人点了「停止」，结束了程序对屏幕的操作。不要自动重试，告诉用户"))
    }

    /// 关掉这台 Mac 的屏幕会话。`reason` 为 nil：被控端已经关了，不用再告诉它。
    func close(macID: String, reason: RemoteComputerUseClose.Reason? = .released) {
        guard let state = states.removeValue(forKey: macID) else { return }
        if let reason { state.client.closeComputerUse(state.handle, reason: reason) }
    }

    /// 授权（没有就问人）→ 开 / 复用会话 → 发请求 → 记下坐标基准。`make` 按此刻的坐标基准拼出请求。
    func perform(_ needle: String, session: UUID?, caller: ControlScreenCaller, key: TargetKey,
                 make: (Base) throws(ControlFailure) -> RemoteComputerUseRequest) async throws(ControlFailure) -> Outcome {
        let located = try await locate(needle, session)
        defer { finished(located.id) }
        guard located.client.supportsComputerUse else {
            throw ControlFailure(code: .mac_too_old, message: RemoteComputerUseClientError.macTooOld.localizedDescription)
        }
        if let stop = idleStops.removeValue(forKey: located.id),
           Date().timeIntervalSince(stop.at) < Self.stopNoticeLifetime {
            stoppedHere.remove(located.id)
            throw Self.stopFailure(stop.code, macName: located.name)
        }
        let grant = try await grants.authorize(macID: located.id, macName: located.name, caller: caller)
        stoppedHere.remove(located.id)
        inFlight.insert(located.id)
        defer { inFlight.remove(located.id) }
        var retried = false
        /// 人在授权框的确认面板上点了「允许这一次」：同一个动作带上确认重发（不按新的坐标基准重拼，人确认的就是它）。
        var confirmed: RemoteComputerUseRequest?
        while true {
            let state = try await openedSession(for: located, key: key, agentName: grant.caller.name)
            let base = Base(target: state.target, imageSize: state.imageSize
                ?? RemoteComputerUseGeometry.imageSize(target: state.target, shot: RemoteComputerUseShot()))
            let request: RemoteComputerUseRequest
            if let confirmed { request = confirmed } else { request = try make(base) }
            do {
                let (reply, image) = try await Self.withHeartbeat {
                    try await located.client.performComputerUse(state.handle, request, timeout: Self.timeout(for: request, base: base))
                }
                grants.touch(located.id)
                let after = record(reply, request: request, macID: located.id, fallback: base)
                if let error = reply.error {
                    if error.code == RemoteComputerUseError.Code.consentPrompt, confirmed == nil {
                        confirmed = try await confirmConsent(request, base: base, image: image, located: located,
                                                             caller: grant.caller)
                        continue
                    }
                    throw ControlFailure(code: Self.code(error.code), message: error.message)
                }
                return Outcome(macName: located.name, reply: reply, image: image, base: after,
                               canControl: state.handle.info.canControl, agentName: grant.caller.name)
            } catch let failure as ControlFailure {
                throw failure
            } catch RemoteComputerUseClientError.closed(let reason) {
                states[located.id] = nil
                if stoppedHere.remove(located.id) != nil {
                    throw Self.stopFailure(.grant_stopped, macName: located.name)
                }
                if reason == .stoppedOnMac {
                    throw Self.stopFailure(.stopped_on_mac, macName: located.name)
                }
                // 闲太久被被控端收掉、连接换过：开一个新会话再做一次。
                guard !retried else {
                    throw ControlFailure(code: .operation_failed, message: RemoteComputerUseClientError.closed(reason).localizedDescription)
                }
                retried = true
            } catch RemoteProtocolError.timeout {
                throw ControlFailure(code: .command_timeout,
                                     message: String(localized: "「\(located.name)」没有在时限内回复这次屏幕操作"))
            } catch {
                states[located.id] = nil
                throw ControlFailure(code: .connect_failed, message: error.localizedDescription)
            }
        }
    }

    /// 屏上有系统授权框：问人确认这一个动作。批了返回带确认的同一个请求（新的请求号）。
    private func confirmConsent(_ request: RemoteComputerUseRequest, base: Base, image: Data?, located: Located,
                                caller: ControlScreenCaller) async throws(ControlFailure) -> RemoteComputerUseRequest {
        let outcome = try await grants.confirm(macID: located.id, macName: located.name, caller: caller,
                                               action: Self.describe(request.action, base: base), image: image)
        switch outcome {
        case .allowed:
            var again = request
            again.requestID = UUID()
            again.consentConfirmed = true
            return again
        case .ended(let reason):
            stoppedHere.remove(located.id)
            switch reason {
            case .stoppedHere: throw Self.stopFailure(.grant_stopped, macName: located.name)
            case .stoppedOnMac: throw Self.stopFailure(.stopped_on_mac, macName: located.name)
            case .idle, .released, .callerGone:
                throw ControlFailure(code: .operation_failed,
                                     message: String(localized: "等确认的时候，对「\(located.name)」屏幕的授权已经结束了"))
            }
        }
    }

    /// 给确认面板看的动作描述：坐标按程序用的截图像素写，打字只露前 20 个字。
    nonisolated static func describe(_ action: RemoteComputerUseAction, base: Base) -> String {
        func p(_ x: Double, _ y: Double) -> String {
            let pixel = RemoteComputerUseGeometry.pixel(normalized: RemoteComputerUsePoint(x: x, y: y), imageSize: base.imageSize)
            return String(format: "(%.0f, %.0f)", pixel.x, pixel.y)
        }
        func holding(_ modifiers: [String]) -> String {
            modifiers.isEmpty ? "" : String(localized: "，同时按住 \(modifiers.joined(separator: "+"))")
        }
        switch action {
        case .move(let x, let y):
            return String(localized: "把鼠标移到截图上的 \(p(x, y))")
        case .click(let x, let y, let button, let count, let modifiers):
            var text = switch button {
            case .left: String(localized: "点按截图上的 \(p(x, y))")
            case .right: String(localized: "右键点按截图上的 \(p(x, y))")
            case .middle: String(localized: "中键点按截图上的 \(p(x, y))")
            }
            if count > 1 { text += String(localized: "，连按 \(count) 下") }
            return text + holding(modifiers)
        case .mouseDown(let x, let y, _):
            return String(localized: "在截图上的 \(p(x, y)) 按下鼠标键")
        case .mouseUp(let x, let y, _):
            return String(localized: "在截图上的 \(p(x, y)) 松开鼠标键")
        case .drag(let path, _, let modifiers, _):
            guard let first = path.first, let last = path.last else { return action.label }
            return String(localized: "从截图上的 \(p(first.x, first.y)) 拖到 \(p(last.x, last.y))") + holding(modifiers)
        case .scroll(let x, let y, _, _, _, let modifiers):
            return String(localized: "在截图上的 \(p(x, y)) 滚动") + holding(modifiers)
        case .key(let combo, let count):
            return count > 1 ? String(localized: "按 \(combo)，\(count) 次") : String(localized: "按 \(combo)")
        case .holdKey(let combo, let millis):
            return String(localized: "按住 \(combo) \(String(millis)) 毫秒")
        case .type(let text):
            let preview = text.count > 20 ? String(text.prefix(20)) + "…" : text
            return String(localized: "输入 \(text.count) 个字：「\(preview)」")
        case .focusWindow(let id):
            return String(localized: "把窗口 \(String(id)) 提到最前")
        case .screenshot, .cursor, .windows, .wait:
            return action.label
        }
    }

    private func openedSession(for located: Located, key: TargetKey, agentName: String) async throws(ControlFailure) -> State {
        if let state = states[located.id] {
            if state.client === located.client, state.key == key, state.agentName == agentName,
               state.client.isComputerUseOpen(state.handle) {
                return state
            }
            close(macID: located.id)
        }
        let request = RemoteComputerUseOpenRequest(agentName: agentName, displayID: key.display, windowID: key.window)
        do {
            let handle = try await located.client.openComputerUse(request)
            located.client.onComputerUseClosed = { [weak self] channel, reason in
                self?.sessionClosed(macID: located.id, channel: channel, reason: reason)
            }
            let state = State(client: located.client, handle: handle, key: key, agentName: agentName,
                              target: handle.info.target, imageSize: nil)
            states[located.id] = state
            return state
        } catch RemoteComputerUseClientError.macTooOld {
            throw ControlFailure(code: .mac_too_old, message: RemoteComputerUseClientError.macTooOld.localizedDescription)
        } catch RemoteComputerUseClientError.openFailed(let failure, let message) {
            let code: ControlErrorCode = switch failure {
            case .disabled: .desktop_disabled
            case .screenPermission: .screen_permission
            case .windowGone: .window_gone
            case .captureFailed: .capture_failed
            }
            throw ControlFailure(code: code, message: message)
        } catch {
            throw ControlFailure(code: .connect_failed, message: error.localizedDescription)
        }
    }

    private func sessionClosed(macID: String, channel: UInt32, reason: RemoteComputerUseClose.Reason) {
        guard let state = states[macID], state.handle.channel == channel else { return }
        states[macID] = nil
        if reason == .stoppedOnMac { grants.end(macID, reason: .stoppedOnMac) }
    }

    /// 记下新的目标与坐标基准（只认整屏的截图；放大看一块不改基准，同 Anthropic 工具的约定）。
    private func record(_ reply: RemoteComputerUseReply, request: RemoteComputerUseRequest, macID: String,
                        fallback: Base) -> Base {
        guard var state = states[macID] else { return fallback }
        if let target = reply.target { state.target = target }
        if let image = reply.image, image.region == nil { state.imageSize = (image.width, image.height) }
        states[macID] = state
        return Base(target: state.target, imageSize: state.imageSize
            ?? RemoteComputerUseGeometry.imageSize(target: state.target, shot: RemoteComputerUseShot()))
    }

    /// 等回复的时限：截图 15 秒；动作 = 等界面的时间 + 动作本身的时长 + 10 秒；顺带截图再加 15 秒。
    static func timeout(for request: RemoteComputerUseRequest, base: Base) -> Duration {
        var millis = 10_000 + request.settle
        switch request.action {
        case .screenshot:
            millis = 15_000
        case .wait(let wait):
            millis += min(max(wait, 0), RemoteComputerUseSession.maxWaitMillis)
        default:
            let size = CGSize(width: base.target.width, height: base.target.height)
            if case .success(let steps) = RemoteComputerUsePlanner.plan(request.action, targetSize: size) {
                millis += steps.reduce(0) { total, step in
                    if case .pause(let pause) = step { return total + pause }
                    return total + 2
                }
            }
        }
        if request.screenshotAfter != nil { millis += 15_000 }
        return .milliseconds(millis)
    }

    static func code(_ raw: String) -> ControlErrorCode {
        ControlErrorCode(rawValue: raw) ?? .operation_failed
    }

    private static func withHeartbeat<T: Sendable>(_ work: () async throws -> T) async throws -> T {
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                IOActivity.touch()
            }
        }
        defer { ticker.cancel() }
        return try await work()
    }
}

// MARK: - handler

/// 远程 Mac 的屏幕：`mac-screen` / `mac-windows` / `mac-cursor` / `mac-act` / `mac-release`。
/// 门禁只有一道：`ControlScreenGrants.authorize`（有就过，没有就弹面板等人点）。不受「允许执行命令与写入」管。
extension ControlHandler {
    static let screenActions: Set<ControlAction> = [.macScreen, .macWindows, .macCursor, .macAct, .macRelease]

    func handleMacScreen(_ request: ControlRequest, macs: any ControlRemoteMacs) async throws -> ControlResponse {
        let arguments = request.mac ?? ControlMacArguments()
        if request.action == .macRelease {
            let count = macs.releaseScreen(arguments.target)
            return .success(id: request.id, message: count == 0
                ? String(localized: "没有要放掉的 Mac")
                : String(localized: "已放掉 \(count) 台 Mac 的连接，屏幕授权已结束"))
        }
        guard let screens = macs.screens else {
            throw ControlFailure(code: .app_not_ready, message: String(localized: "远程 Mac 的屏幕入口还没准备好，稍后重试"))
        }
        let screenArguments = arguments.screen ?? ControlMacScreenArguments()
        let caller = screens.grants.caller(peerPID: ControlRequestContext.current?.peerPID, claimedName: arguments.agent)
        let key = ControlMacScreens.TargetKey(window: screenArguments.window, display: screenArguments.display)
        let session = arguments.session.flatMap(UUID.init(uuidString:))
        let outcome = try await screens.perform(arguments.target ?? "", session: session, caller: caller, key: key) {
            base throws(ControlFailure) in
            try Self.screenRequest(request, arguments: screenArguments, base: base)
        }
        return Self.screenResponse(request, arguments: screenArguments, outcome: outcome)
    }

    // MARK: 请求

    nonisolated static func screenRequest(_ request: ControlRequest, arguments: ControlMacScreenArguments,
                                          base: ControlMacScreens.Base) throws(ControlFailure) -> RemoteComputerUseRequest {
        let action: RemoteComputerUseAction
        switch request.action {
        case .macScreen:
            action = .screenshot(try shot(arguments, base: base, region: true))
        case .macWindows:
            action = .windows
        case .macCursor:
            action = .cursor
        case .macAct:
            guard let act = request.mac?.act else {
                throw ControlFailure(code: .invalid_request, message: String(localized: "缺少要做的动作"))
            }
            action = try screenAction(act, norm: arguments.norm == true, base: base)
        default:
            throw ControlFailure(code: .invalid_request, message: String(localized: "动作 \(request.action.rawValue) 不是屏幕动作"))
        }
        let after = arguments.shot == true && request.action == .macAct ? try shot(arguments, base: base, region: false) : nil
        return RemoteComputerUseRequest(action: action, settleMillis: arguments.settleMillis, screenshotAfter: after)
    }

    nonisolated static func shot(_ arguments: ControlMacScreenArguments, base: ControlMacScreens.Base,
                                 region: Bool) throws(ControlFailure) -> RemoteComputerUseShot {
        var shot = RemoteComputerUseShot()
        if let edge = arguments.maxLongEdge {
            guard edge >= 64, edge <= 8192 else {
                throw ControlFailure(code: .invalid_request, message: String(localized: "--max 要在 64 到 8192 之间"))
            }
            shot.maxLongEdge = edge
            // 调了长边就不再按缺省的像素上限压（那是给缺省尺寸配的）。
            shot.maxPixels = 0
        }
        if arguments.jpeg == true { shot.format = .jpeg }
        if arguments.noCursor == true { shot.includesCursor = false }
        if region, let values = arguments.region {
            guard values.count == 4, values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else {
                throw ControlFailure(code: .invalid_request, message: String(localized: "--region 要写成 X,Y,W,H，宽高大于 0"))
            }
            if arguments.norm == true {
                shot.region = RemoteComputerUseRect(x: values[0], y: values[1], width: values[2], height: values[3]).clamped
            } else {
                let width = Double(max(base.imageSize.width, 1)), height = Double(max(base.imageSize.height, 1))
                shot.region = RemoteComputerUseRect(x: values[0] / width, y: values[1] / height,
                                                    width: values[2] / width, height: values[3] / height).clamped
            }
        }
        return shot
    }

    nonisolated static func screenAction(_ act: ControlMacScreenAction, norm: Bool,
                                         base: ControlMacScreens.Base) throws(ControlFailure) -> RemoteComputerUseAction {
        func point(_ x: Double?, _ y: Double?) throws(ControlFailure) -> RemoteComputerUsePoint {
            guard let x, let y, x.isFinite, y.isFinite else {
                throw ControlFailure(code: .invalid_request, message: String(localized: "缺少坐标 X Y"))
            }
            return norm ? RemoteComputerUsePoint(x: x, y: y)
                        : RemoteComputerUseGeometry.normalized(pixel: (x, y), imageSize: base.imageSize)
        }
        func button() throws(ControlFailure) -> RemoteComputerUseButton {
            guard let raw = act.button else { return .left }
            guard let button = RemoteComputerUseButton(rawValue: raw) else {
                throw ControlFailure(code: .invalid_request, message: String(localized: "鼠标键只能是 left / right / middle"))
            }
            return button
        }
        let modifiers = act.modifiers ?? []
        switch act.kind {
        case "move":
            let p = try point(act.x, act.y)
            return .move(x: p.x, y: p.y)
        case "click":
            let p = try point(act.x, act.y)
            return .click(x: p.x, y: p.y, button: try button(), count: act.count ?? 1, modifiers: modifiers)
        case "down":
            let p = try point(act.x, act.y)
            return .mouseDown(x: p.x, y: p.y, button: try button())
        case "up":
            let p = try point(act.x, act.y)
            return .mouseUp(x: p.x, y: p.y, button: try button())
        case "drag":
            let raw = act.path ?? []
            guard raw.count >= 2, raw.allSatisfy({ $0.count == 2 }) else {
                throw ControlFailure(code: .invalid_request, message: String(localized: "拖动至少要有起点和终点两个点"))
            }
            var path: [RemoteComputerUsePoint] = []
            for pair in raw { path.append(try point(pair[0], pair[1])) }
            return .drag(path: path, button: try button(), modifiers: modifiers,
                         durationMillis: act.millis ?? RemoteComputerUsePlanner.defaultDragMillis)
        case "scroll":
            let p = try point(act.x, act.y)
            let amount = act.amount ?? 3
            let unit: RemoteComputerUseScrollUnit = act.pixels == true ? .pixels : .lines
            switch act.direction {
            case "up": return .scroll(x: p.x, y: p.y, dx: 0, dy: -amount, unit: unit, modifiers: modifiers)
            case "down": return .scroll(x: p.x, y: p.y, dx: 0, dy: amount, unit: unit, modifiers: modifiers)
            case "left": return .scroll(x: p.x, y: p.y, dx: -amount, dy: 0, unit: unit, modifiers: modifiers)
            case "right": return .scroll(x: p.x, y: p.y, dx: amount, dy: 0, unit: unit, modifiers: modifiers)
            default:
                throw ControlFailure(code: .invalid_request, message: String(localized: "滚动方向只能是 up / down / left / right"))
            }
        case "key":
            guard let combo = act.combo, !combo.isEmpty else {
                throw ControlFailure(code: .invalid_request, message: String(localized: "缺少按键"))
            }
            if let hold = act.holdMillis { return .holdKey(combo: combo, durationMillis: hold) }
            return .key(combo: combo, repeatCount: act.repeatCount ?? 1)
        case "type":
            guard let text = act.text, !text.isEmpty else {
                throw ControlFailure(code: .invalid_request, message: String(localized: "缺少要输入的文字"))
            }
            return .type(text: text)
        case "focus":
            guard let id = act.windowID else {
                throw ControlFailure(code: .invalid_request, message: String(localized: "缺少窗口 id（见 mac windows）"))
            }
            return .focusWindow(id: id)
        case "wait":
            return .wait(millis: act.millis ?? 1000)
        default:
            throw ControlFailure(code: .invalid_request, message: String(localized: "认不出动作「\(act.kind)」"))
        }
    }

    // MARK: 响应

    nonisolated static func screenResponse(_ request: ControlRequest, arguments: ControlMacScreenArguments,
                                           outcome: ControlMacScreens.Outcome) -> ControlResponse {
        let reply = outcome.reply
        var payload = ControlMacPayload()
        payload.name = outcome.macName
        payload.role = ControlMacRole.host
        let base = outcome.base
        var state = ControlMacScreenState(
            width: base.target.width, height: base.target.height, baseWidth: base.imageSize.width,
            baseHeight: base.imageSize.height, window: base.target.windowID, windowTitle: base.target.windowTitle,
            display: base.target.displayID, canControl: outcome.canControl, locked: reply.locked,
            humanActive: reply.humanActive, agent: outcome.agentName)
        if let cursor = reply.cursor {
            let pixel = RemoteComputerUseGeometry.pixel(normalized: cursor, imageSize: base.imageSize)
            state.cursorX = (pixel.x * 10).rounded() / 10
            state.cursorY = (pixel.y * 10).rounded() / 10
        }
        payload.screenState = state
        if let image = outcome.image, let meta = reply.image {
            var region: [Double]?
            if let area = meta.region {
                region = [area.x * Double(base.imageSize.width), area.y * Double(base.imageSize.height),
                          area.width * Double(base.imageSize.width), area.height * Double(base.imageSize.height)]
                    .map { ($0 * 10).rounded() / 10 }
            }
            payload.screen = ControlMacScreenPayload(width: meta.width, height: meta.height, format: meta.format.rawValue,
                                                     base64: image.base64EncodedString(), region: region)
        }
        if let windows = reply.windows {
            payload.windows = windows.map {
                ControlMacWindow(id: $0.id, app: $0.app, title: $0.title, width: $0.width, height: $0.height)
            }
        }
        var response = ControlResponse.success(id: request.id, message: screenMessage(request, payload: payload))
        response.mac = payload
        return response
    }

    nonisolated private static func screenMessage(_ request: ControlRequest, payload: ControlMacPayload) -> String {
        let name = payload.name ?? ""
        switch request.action {
        case .macScreen:
            guard let screen = payload.screen else { return name }
            return String(localized: "「\(name)」的截图 \(String(screen.width))×\(String(screen.height))")
        case .macWindows:
            return String(localized: "「\(name)」上有 \(payload.windows?.count ?? 0) 个窗口")
        case .macCursor:
            guard let state = payload.screenState, let x = state.cursorX, let y = state.cursorY else { return name }
            return String(localized: "光标在 \(String(format: "%.0f", x)), \(String(format: "%.0f", y))")
        default:
            let kind = request.mac?.act?.kind ?? ""
            return String(localized: "已在「\(name)」上完成 \(kind)")
        }
    }
}
