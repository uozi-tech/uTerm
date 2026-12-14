import CoreGraphics
import Foundation

/// `input-v1` 的一条消息（协议第 7 节）。坐标是当前画面上的 0..1，以用户看到的、已经摆正的画面为准。
nonisolated enum ProviderInputMessage: Equatable, Sendable {
    enum Button: String, Sendable { case left, right, middle }
    enum TouchPhase: String, Sendable { case down, move, up, cancel }
    enum Hardware: String, Sendable { case home, power, volumeUp, volumeDown }
    /// `left` 是逆时针。
    enum Turn: String, Sendable { case left, right }

    // `pointer` 档
    case move(x: Double, y: Double)
    case button(Button, down: Bool, x: Double? = nil, y: Double? = nil)
    /// 像素，符号同浏览器的 `WheelEvent`：正的 `dy` 是往下翻。
    case wheel(dx: Double, dy: Double, x: Double? = nil, y: Double? = nil)
    case clipboard(String)
    // `touch` 档
    case touch(TouchPhase, x: Double, y: Double)
    case hardware(Hardware, down: Bool)
    case text(String)
    /// 把目标的界面转四分之一圈（目标的 `features` 里有 `rotate` 才发）。
    case rotate(Turn)
    // 两档都有
    /// `code` 是 W3C 的 `KeyboardEvent.code`，见 `ProviderKeyCode`。
    case key(code: String, down: Bool)
    case release

    /// 还没发出去时，后来的同类消息可以直接顶掉它：指针移动与手指移动只有最后的位置有用。
    func canReplace(_ other: ProviderInputMessage) -> Bool {
        switch (self, other) {
        case (.move, .move), (.touch(.move, _, _), .touch(.move, _, _)): return true
        default: return false
        }
    }

    var json: String {
        var fields: [String: Any]
        func unit(_ value: Double) -> Double {
            // 五位小数在 8K 的画面上也不到十分之一像素；不截的话每条消息多出十几个没用的字节。
            (min(1, max(0, value.isFinite ? value : 0)) * 100_000).rounded() / 100_000
        }
        switch self {
        case .move(let x, let y):
            fields = ["t": "move", "x": unit(x), "y": unit(y)]
        case .button(let button, let down, let x, let y):
            fields = ["t": "button", "button": button.rawValue, "down": down]
            if let x, let y { fields["x"] = unit(x); fields["y"] = unit(y) }
        case .wheel(let dx, let dy, let x, let y):
            fields = ["t": "wheel", "dx": Self.wheel(dx), "dy": Self.wheel(dy)]
            if let x, let y { fields["x"] = unit(x); fields["y"] = unit(y) }
        case .clipboard(let text):
            fields = ["t": "clipboard", "text": text]
        case .touch(let phase, let x, let y):
            fields = ["t": "touch", "phase": phase.rawValue, "x": unit(x), "y": unit(y)]
        case .hardware(let name, let down):
            fields = ["t": "hardware", "name": name.rawValue, "down": down]
        case .text(let text):
            fields = ["t": "text", "text": text]
        case .rotate(let direction):
            fields = ["t": "rotate", "direction": direction.rawValue]
        case .key(let code, let down):
            fields = ["t": "key", "code": code, "down": down]
        case .release:
            fields = ["t": "release"]
        }
        let data = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    /// 单次滚动至多 4000（协议 7.2）。
    private static func wheel(_ value: Double) -> Double {
        (min(4000, max(-4000, value.isFinite ? value : 0)) * 10).rounded() / 10
    }

    /// 剪贴板至多 256 KiB（协议 7.2）。
    static let maxClipboardBytes = 256 << 10
    /// 一条消息至多 1 MiB；`text` 留出 JSON 转义的余量。
    static let maxTextBytes = 64 << 10
}

/// macOS 的虚拟键码 ↔ W3C `KeyboardEvent.code`。两端的键盘事件在这个 App 里都先归成虚拟键码
/// （`RemoteKeyMap`），所以只要这一张表。
nonisolated enum ProviderKeyCode {
    static func code(forVirtualKey key: UInt16) -> String? {
        table[key]
    }

    private static let table: [UInt16: String] = [
        0x00: "KeyA", 0x01: "KeyS", 0x02: "KeyD", 0x03: "KeyF", 0x04: "KeyH", 0x05: "KeyG", 0x06: "KeyZ",
        0x07: "KeyX", 0x08: "KeyC", 0x09: "KeyV", 0x0A: "IntlBackslash", 0x0B: "KeyB", 0x0C: "KeyQ",
        0x0D: "KeyW", 0x0E: "KeyE", 0x0F: "KeyR", 0x10: "KeyY", 0x11: "KeyT", 0x12: "Digit1", 0x13: "Digit2",
        0x14: "Digit3", 0x15: "Digit4", 0x16: "Digit6", 0x17: "Digit5", 0x18: "Equal", 0x19: "Digit9",
        0x1A: "Digit7", 0x1B: "Minus", 0x1C: "Digit8", 0x1D: "Digit0", 0x1E: "BracketRight", 0x1F: "KeyO",
        0x20: "KeyU", 0x21: "BracketLeft", 0x22: "KeyI", 0x23: "KeyP", 0x24: "Enter", 0x25: "KeyL",
        0x26: "KeyJ", 0x27: "Quote", 0x28: "KeyK", 0x29: "Semicolon", 0x2A: "Backslash", 0x2B: "Comma",
        0x2C: "Slash", 0x2D: "KeyN", 0x2E: "KeyM", 0x2F: "Period", 0x30: "Tab", 0x31: "Space",
        0x32: "Backquote", 0x33: "Backspace", 0x35: "Escape", 0x36: "MetaRight", 0x37: "MetaLeft",
        0x38: "ShiftLeft", 0x39: "CapsLock", 0x3A: "AltLeft", 0x3B: "ControlLeft", 0x3C: "ShiftRight",
        0x3D: "AltRight", 0x3E: "ControlRight", 0x3F: "Fn", 0x40: "F17", 0x41: "NumpadDecimal",
        0x43: "NumpadMultiply", 0x45: "NumpadAdd", 0x47: "NumLock", 0x48: "AudioVolumeUp",
        0x49: "AudioVolumeDown", 0x4A: "AudioVolumeMute", 0x4B: "NumpadDivide", 0x4C: "NumpadEnter",
        0x4E: "NumpadSubtract", 0x4F: "F18", 0x50: "F19", 0x51: "NumpadEqual", 0x52: "Numpad0",
        0x53: "Numpad1", 0x54: "Numpad2", 0x55: "Numpad3", 0x56: "Numpad4", 0x57: "Numpad5", 0x58: "Numpad6",
        0x59: "Numpad7", 0x5A: "F20", 0x5B: "Numpad8", 0x5C: "Numpad9", 0x5D: "IntlYen", 0x5E: "IntlRo",
        0x5F: "NumpadComma", 0x60: "F5", 0x61: "F6", 0x62: "F7", 0x63: "F3", 0x64: "F8", 0x65: "F9",
        0x66: "Lang2", 0x67: "F11", 0x68: "Lang1", 0x69: "F13", 0x6A: "F16", 0x6B: "F14", 0x6D: "F10",
        0x6E: "ContextMenu", 0x6F: "F12", 0x71: "F15", 0x72: "Help", 0x73: "Home", 0x74: "PageUp",
        0x75: "Delete", 0x76: "F4", 0x77: "End", 0x78: "F2", 0x79: "PageDown", 0x7A: "F1", 0x7B: "ArrowLeft",
        0x7C: "ArrowRight", 0x7D: "ArrowDown", 0x7E: "ArrowUp",
    ]
}

nonisolated enum ProviderInputState: Equatable, Sendable {
    case connecting
    /// `display` 是目标的显示尺寸（点），Provider 可以不给。
    case ready(profile: ProviderInputProfile, display: CGSize?)
    /// 这个目标现在不能输入（只有只看的权限，或 Provider 暂时拒绝）：画面照看。
    case viewOnly
    /// 输入的路数满了。
    case busy
    case closed
}

/// 待发的输入。界面在主线程上往里放，通道在自己的任务里取；顺序就是放进来的顺序。
///
/// 不用 `AsyncStream`：它没法看队尾。指针与手指的移动来得比网络发得快时，要让新的位置顶掉还没发出去的旧位置，
/// 否则队列越积越长、画面上的指针追着几秒前的位置走。
nonisolated final class ProviderInputQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [ProviderInputMessage] = []
    private var waiter: CheckedContinuation<Void, Never>?
    private var finished = false

    /// 没连上的时候积到这么多就不再收：攒下的输入在重连之后一股脑打过去比丢掉更糟。
    static let limit = 512

    func push(_ message: ProviderInputMessage) {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard !finished else { return nil }
            if let last = pending.last, message.canReplace(last) {
                pending[pending.count - 1] = message
            } else if pending.count < Self.limit {
                pending.append(message)
            }
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume()
    }

    /// 取走现在排着的全部；没有就等。结束之后返回 nil。
    func next() async -> [ProviderInputMessage]? {
        while true {
            let batch = lock.withLock { () -> [ProviderInputMessage]? in
                if !pending.isEmpty {
                    defer { pending = [] }
                    return pending
                }
                return finished ? nil : []
            }
            guard let batch else { return nil }
            if !batch.isEmpty { return batch }
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock { () -> Bool in
                    if !pending.isEmpty || finished { return true }
                    waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
    }

    /// 丢掉还没发的。断线时用：隔了一阵才连上，再补发断线前的点击没有意义。
    func drop() {
        lock.withLock { pending = [] }
    }

    func finish() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            finished = true
            pending = []
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume()
    }
}

/// `input-v1` 的客户端：握手、按顺序发、空闲时保活、断了重连。
///
/// 输入通道的关闭码不作数（协议 7.1）：这里断了只管退避重连，要不要彻底停下由画面通道的结果决定，
/// 画面停下时调用方调 `shutdown()`。
actor ProviderInputChannel {
    nonisolated let queue = ProviderInputQueue()

    private let lease: ProviderSessionLease
    private let connector: any ProviderSocketConnector
    private let onState: @Sendable (ProviderInputState) async -> Void
    /// Provider 没接受某条消息（协议 7.1 的 `error`），带它给的说明。连接照留。
    private let onRefusal: @Sendable (String) async -> Void
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    private var socket: (any ProviderSocket)?
    private var isShutDown = false

    /// 20 秒没有发过消息就发一次 WebSocket 层的 ping（协议 7.1）。
    static let idlePing: TimeInterval = 20

    init(lease: ProviderSessionLease, connector: any ProviderSocketConnector = ProviderURLSessionConnector(),
         onState: @escaping @Sendable (ProviderInputState) async -> Void,
         onRefusal: @escaping @Sendable (String) async -> Void = { _ in },
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.lease = lease
        self.connector = connector
        self.onState = onState
        self.onRefusal = onRefusal
        self.sleep = sleep
    }

    /// 放进队列，立即返回。没连上时积着的会在断线时丢掉。
    nonisolated func send(_ message: ProviderInputMessage) {
        queue.push(message)
    }

    func shutdown() {
        isShutDown = true
        queue.finish()
        socket?.close()
    }

    private var isOver: Bool { Task.isCancelled || isShutDown }

    private struct Hello: Decodable {
        var t: String?
        var display: [Double]?
        var message: String?
    }

    func run() async {
        var backoff = ProviderBackoff()
        var credentialRetried = false
        defer { socket?.close() }

        while !isOver {
            await onState(.connecting)
            let grant: ProviderSessionGrant
            do {
                grant = try await lease.grant()
            } catch {
                guard await pause(backoff.next()) else { break }
                continue
            }
            guard let input = grant.input, let url = URL(string: input.url),
                  let profile = ProviderInputProfile(rawValue: input.profile) else {
                await onState(.viewOnly)
                return
            }

            do {
                let socket = try await connector.connect(to: url, subprotocols: grant.subprotocols)
                self.socket = socket
                backoff.reset()
                credentialRetried = false
                await serve(socket, profile: profile)
                socket.close()
                self.socket = nil
                queue.drop()
                if isOver { break }
                guard await pause(backoff.next()) else { break }
            } catch ProviderSocketError.handshake(status: 401) where !credentialRetried {
                credentialRetried = true
                _ = try? await lease.renew()
            } catch ProviderSocketError.handshake(status: 403) {
                await onState(.viewOnly)
                guard await pause(30) else { break }
            } catch ProviderSocketError.handshake(status: 429) {
                await onState(.busy)
                return
            } catch {
                guard await pause(backoff.next()) else { break }
            }
        }
        await onState(.closed)
    }

    private func pause(_ delay: TimeInterval) async -> Bool {
        do {
            try await sleep(delay)
            return !isOver
        } catch {
            return false
        }
    }

    private func serve(_ socket: any ProviderSocket, profile: ProviderInputProfile) async {
        await onState(.ready(profile: profile, display: nil))
        // 读：握手后的那条 `hello`、Provider 没接受的消息（`error`），以及连接什么时候断。
        let reader = Task { [onState, onRefusal] in
            while let message = try? await socket.receive() {
                guard case .text(let text) = message,
                      let heard = try? JSONDecoder().decode(Hello.self, from: Data(text.utf8)) else { continue }
                if heard.t == "error" {
                    await onRefusal(heard.message ?? "")
                    continue
                }
                guard heard.t == "hello", let display = heard.display, display.count == 2,
                      display[0] > 0, display[1] > 0 else { continue }
                await onState(.ready(profile: profile, display: CGSize(width: display[0], height: display[1])))
            }
            socket.close()
        }
        // 保活：队列在等的时候没法同时计时，所以另起一个任务定时往队列外发 ping。
        let lastSend = ProviderInputClock()
        let keepAlive = Task { [sleep] in
            while !Task.isCancelled {
                try? await sleep(5)
                if lastSend.elapsed() >= Self.idlePing {
                    lastSend.mark()
                    guard (try? await socket.ping()) != nil else { return socket.close() }
                }
            }
        }
        // 读的那一侧先发现断线时，要把在等队列的写放出来。
        let wake = Task { [queue] in
            await reader.value
            if !Task.isCancelled { queue.push(.release) }
        }
        defer {
            keepAlive.cancel()
            reader.cancel()
            wake.cancel()
        }

        while !isOver {
            guard let batch = await queue.next() else { return }
            for message in batch {
                do {
                    try await socket.send(message.json)
                    lastSend.mark()
                } catch {
                    return
                }
            }
        }
    }
}

/// 上一次发消息是什么时候。读写在两个任务里，所以加锁。
private nonisolated final class ProviderInputClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ContinuousClock.now

    func mark() { lock.withLock { last = .now } }
    func elapsed() -> TimeInterval {
        let duration = lock.withLock { ContinuousClock.now - last }
        return Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
