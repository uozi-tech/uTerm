import CryptoKit
import Network
import XCTest
@testable import uTerm

final class ProviderInputTests: XCTestCase {
    private func object(_ message: ProviderInputMessage) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(message.json.utf8)) as? NSDictionary)
    }

    func testMessagesAreTheJSONTheProtocolNames() throws {
        XCTAssertEqual(try object(.move(x: 0.25, y: 0.5)), ["t": "move", "x": 0.25, "y": 0.5])
        XCTAssertEqual(try object(.button(.right, down: true, x: 1.5, y: -3)),
                       ["t": "button", "button": "right", "down": true, "x": 1, "y": 0], "越界的坐标钳到边上")
        XCTAssertEqual(try object(.button(.left, down: false)), ["t": "button", "button": "left", "down": false])
        XCTAssertEqual(try object(.wheel(dx: 0, dy: 99999)), ["t": "wheel", "dx": 0, "dy": 4000], "单次滚动至多 4000")
        XCTAssertEqual(try object(.key(code: "KeyA", down: true)), ["t": "key", "code": "KeyA", "down": true])
        XCTAssertEqual(try object(.clipboard("你好\n\"x\"")), ["t": "clipboard", "text": "你好\n\"x\""])
        XCTAssertEqual(try object(.touch(.down, x: 0.123456789, y: 1)), ["t": "touch", "phase": "down", "x": 0.12346, "y": 1])
        XCTAssertEqual(try object(.touch(.cancel, x: 0, y: 0)), ["t": "touch", "phase": "cancel", "x": 0, "y": 0])
        XCTAssertEqual(try object(.hardware(.volumeUp, down: true)), ["t": "hardware", "name": "volumeUp", "down": true])
        XCTAssertEqual(try object(.text("hi")), ["t": "text", "text": "hi"])
        XCTAssertEqual(try object(.rotate(.left)), ["t": "rotate", "direction": "left"])
        XCTAssertEqual(try object(.rotate(.right)), ["t": "rotate", "direction": "right"])
        XCTAssertEqual(try object(.release), ["t": "release"])
        XCTAssertEqual(try object(.move(x: .nan, y: .infinity)), ["t": "move", "x": 0, "y": 0], "不是数的坐标不能发出去")
    }

    func testKeyCodesComeFromVirtualKeys() {
        // 虚拟键码按键位排，不按字母排：0x00 是 A，0x0B 是 B，0x08 是 C。
        XCTAssertEqual(ProviderKeyCode.code(forVirtualKey: 0x00), "KeyA")
        XCTAssertEqual(ProviderKeyCode.code(forVirtualKey: 0x0B), "KeyB")
        XCTAssertEqual(ProviderKeyCode.code(forVirtualKey: 0x08), "KeyC")
        XCTAssertEqual(ProviderKeyCode.code(forVirtualKey: 0x17), "Digit5")
        XCTAssertEqual(ProviderKeyCode.code(forVirtualKey: 0x16), "Digit6")
        XCTAssertEqual(ProviderKeyCode.code(forVirtualKey: 0x24), "Enter")
        XCTAssertEqual(ProviderKeyCode.code(forVirtualKey: 0x33), "Backspace")
        XCTAssertEqual(ProviderKeyCode.code(forVirtualKey: 0x75), "Delete")
        XCTAssertEqual(ProviderKeyCode.code(forVirtualKey: 0x37), "MetaLeft")
        XCTAssertEqual(ProviderKeyCode.code(forVirtualKey: 0x36), "MetaRight")
        XCTAssertEqual(ProviderKeyCode.code(forVirtualKey: 0x7E), "ArrowUp")
        XCTAssertEqual(ProviderKeyCode.code(forVirtualKey: 0x4C), "NumpadEnter")
        XCTAssertNil(ProviderKeyCode.code(forVirtualKey: 0x34))
        // 现有的键位表（HID → 虚拟键码、字符 → 虚拟键码）给出的每一个键这里都要认识，否则那个键在这条路上按不出来。
        for usage in 0x04...0x65 {
            guard let key = RemoteKeyMap.keyCode(hidUsage: usage) else { continue }
            XCTAssertNotNil(ProviderKeyCode.code(forVirtualKey: key), "HID 0x\(String(usage, radix: 16)) → 虚拟键码 \(key)")
        }
        for character in "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./` \t\n" {
            guard let key = RemoteKeyMap.keyCode(for: character) else { continue }
            XCTAssertNotNil(ProviderKeyCode.code(forVirtualKey: key.code), "字符 \(character)")
        }
    }

    func testQueueKeepsOrderAndLetsANewerPositionReplaceAnUnsentOne() async {
        let queue = ProviderInputQueue()
        queue.push(.move(x: 0.1, y: 0.1))
        queue.push(.move(x: 0.2, y: 0.2))
        queue.push(.button(.left, down: true))
        queue.push(.move(x: 0.3, y: 0.3))
        queue.push(.move(x: 0.4, y: 0.4))
        queue.push(.button(.left, down: false))
        queue.push(.touch(.down, x: 0.5, y: 0.5))
        queue.push(.touch(.move, x: 0.6, y: 0.6))
        queue.push(.touch(.move, x: 0.7, y: 0.7))
        queue.push(.touch(.up, x: 0.7, y: 0.7))
        let batch = await queue.next()
        XCTAssertEqual(batch, [
            .move(x: 0.2, y: 0.2), .button(.left, down: true), .move(x: 0.4, y: 0.4), .button(.left, down: false),
            .touch(.down, x: 0.5, y: 0.5), .touch(.move, x: 0.7, y: 0.7), .touch(.up, x: 0.7, y: 0.7),
        ], "只有紧挨着的两次移动才合并：按下与抬起之间的位置不能跨过去")

        let waiting = Task { await queue.next() }
        try? await Task.sleep(for: .milliseconds(20))
        queue.push(.release)
        let woken = await waiting.value
        XCTAssertEqual(woken, [.release])

        for _ in 0..<(ProviderInputQueue.limit + 50) { queue.push(.key(code: "KeyA", down: true)) }
        let capped = await queue.next()
        XCTAssertEqual(capped?.count, ProviderInputQueue.limit)
        queue.push(.release)
        queue.drop()
        queue.finish()
        let ended = await queue.next()
        XCTAssertNil(ended)
    }

    private func channel(_ steps: [ProviderFakeConnector.Step], broker: ProviderFakeBroker = ProviderFakeBroker())
        -> (ProviderInputChannel, ProviderTestMailbox<ProviderInputState>, ProviderFakeConnector, ProviderFakeBroker) {
        let states = ProviderTestMailbox<ProviderInputState>()
        let connector = ProviderFakeConnector(steps)
        let lease = ProviderSessionLease(broker: broker, targetID: "vm_1", channels: [.screen, .input])
        let channel = ProviderInputChannel(lease: lease, opener: ProviderRouter(lease: lease, connector: connector), onState: { states.put($0) }, sleep: providerTestSleep)
        let task = Task { await channel.run() }
        addTeardownBlock {
            await channel.shutdown()
            task.cancel()
            await lease.end()
        }
        return (channel, states, connector, broker)
    }

    private func wait(_ states: ProviderTestMailbox<ProviderInputState>, for match: @escaping @Sendable (ProviderInputState) -> Bool) async throws -> ProviderInputState {
        try await within {
            while true {
                let state = await states.take()
                if match(state) { return state }
            }
        }
    }

    func testChannelSendsInOrderOnTheInputAddressWithTheSameCredential() async throws {
        let socket = ProviderFakeSocket()
        let broker = ProviderFakeBroker()
        broker.profile = "touch"
        let (channel, states, connector, _) = channel([.socket(socket)], broker: broker)
        _ = try await wait(states) { $0 == .ready(profile: .touch, display: nil) }
        XCTAssertEqual(connector.connected.map(\.absoluteString), ["wss://console.example.com/input"])
        XCTAssertEqual(connector.subprotocols, [["uterm.ticket", "ticket-1"]])

        socket.feed(.text(#"{"t":"hello","display":[430,932],"more":1}"#))
        let ready = try await wait(states) { if case .ready(_, let display) = $0 { return display != nil } else { return false } }
        XCTAssertEqual(ready, .ready(profile: .touch, display: CGSize(width: 430, height: 932)))

        channel.send(.touch(.down, x: 0.5, y: 0.5))
        channel.send(.touch(.up, x: 0.5, y: 0.5))
        channel.send(.hardware(.home, down: true))
        var sent: [String] = []
        for _ in 0..<3 {
            let text = try await within { await socket.sent.take() }
            sent.append(((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])?["t"] as? String ?? "")
        }
        XCTAssertEqual(sent, ["touch", "touch", "hardware"])
    }

    func testHandshakeStatusesDecideWhatHappensNext() async throws {
        // 401：续一次再连。
        let socket = ProviderFakeSocket()
        let (_, states, connector, broker) = channel([.refuse(401), .socket(socket)])
        _ = try await wait(states) { if case .ready = $0 { return true } else { return false } }
        XCTAssertEqual(broker.calls, ["open", "renew"])
        XCTAssertEqual(connector.subprotocols.map(\.last), ["ticket-1", "ticket-2"])

        // 403：这个目标现在不能输入，画面照看。
        let (_, forbidden, _, _) = channel([.refuse(403)])
        _ = try await wait(forbidden) { $0 == .viewOnly }

        // 429：路数满了，不再试。
        let (_, busy, limited, _) = channel([.refuse(429)])
        _ = try await wait(busy) { $0 == .busy }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(limited.subprotocols.count, 1)
    }

    func testSessionWithoutAnInputChannelIsViewOnly() async throws {
        let broker = ProviderFakeBroker()
        broker.offersInput = false
        let (_, states, connector, _) = channel([], broker: broker)
        _ = try await wait(states) { $0 == .viewOnly }
        XCTAssertTrue(connector.subprotocols.isEmpty)
    }

    func testADroppedConnectionReconnectsAndForgetsWhatWasNotSent() async throws {
        let first = ProviderFakeSocket(), second = ProviderFakeSocket()
        let (channel, states, _, _) = channel([.socket(first), .socket(second)])
        _ = try await wait(states) { if case .ready = $0 { return true } else { return false } }
        first.finish(code: 4408)
        _ = try await wait(states) { $0 == .connecting }
        _ = try await wait(states) { if case .ready = $0 { return true } else { return false } }
        channel.send(.key(code: "KeyA", down: true))
        var text = try await within { await second.sent.take() }
        // 读的那一侧发现断线时放进队列的那条 `release` 可能落在重连之后：放开本来就没按着的键，无害。
        if text.contains("release") { text = try await within { await second.sent.take() } }
        XCTAssertTrue(text.contains("KeyA"))
    }
}

/// 对着一个原始的 TCP 监听核对 `URLSessionWebSocketTask` 发出去的握手，以及它怎么把服务端的回应交上来。
/// 这几条是和真的 Provider 最容易对不上的地方：凭据走子协议、不带 `Origin`、自定义的关闭码。
final class ProviderSocketHandshakeTests: XCTestCase {
    /// 只会握手、发几帧、关掉的 WebSocket 服务端。
    private final class Server: @unchecked Sendable {
        enum Reply {
            /// 101，选中第几个子协议（nil = 不选），之后发这些帧，最后以这个关闭码结束。
            case accept(select: Int?, frames: [Data], close: UInt16?)
            case refuse(Int)
        }

        let listener: NWListener
        let request = ProviderTestMailbox<String>()
        private let reply: Reply
        private let queue = DispatchQueue(label: "provider.test.server")

        init(_ reply: Reply) throws {
            self.reply = reply
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: self?.queue ?? .main)
                self?.read(connection, buffer: Data())
            }
        }

        func start() async throws -> URL {
            let ready = ProviderTestMailbox<UInt16>()
            listener.stateUpdateHandler = { state in
                if case .ready = state { ready.put(self.listener.port?.rawValue ?? 0) }
            }
            listener.start(queue: queue)
            let port = await ready.take()
            return URL(string: "ws://127.0.0.1:\(port)/v1/screen")!
        }

        private func read(_ connection: NWConnection, buffer: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, error in
                guard let self, let data, error == nil else { return }
                let buffer = buffer + data
                guard let text = String(data: buffer, encoding: .utf8), text.contains("\r\n\r\n") else {
                    return self.read(connection, buffer: buffer)
                }
                self.request.put(text)
                self.respond(connection, to: text)
            }
        }

        private func header(_ name: String, in request: String) -> String? {
            request.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix(name.lowercased() + ":") }
                .map { String($0.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces) }
        }

        private func respond(_ connection: NWConnection, to request: String) {
            switch reply {
            case .refuse(let status):
                let body = "HTTP/1.1 \(status) No\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(body.utf8), completion: .contentProcessed { _ in connection.cancel() })
            case .accept(let select, let frames, let close):
                let key = header("Sec-WebSocket-Key", in: request) ?? ""
                let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
                    .base64EncodedString()
                var head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                    + "Sec-WebSocket-Accept: \(accept)\r\n"
                let offered = (header("Sec-WebSocket-Protocol", in: request) ?? "")
                    .components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if let select, offered.indices.contains(select) { head += "Sec-WebSocket-Protocol: \(offered[select])\r\n" }
                var out = Data((head + "\r\n").utf8)
                frames.forEach { out.append($0) }
                if let close { out.append(Data([0x88, 2, UInt8(close >> 8), UInt8(close & 0xFF)])) }
                connection.send(content: out, completion: .contentProcessed { _ in })
            }
        }

        /// 服务端发的帧不加掩码。只用到短于 126 字节的。
        static func text(_ string: String) -> Data { Data([0x81, UInt8(string.utf8.count)]) + Data(string.utf8) }
        static func binary(_ data: Data) -> Data { Data([0x82, UInt8(data.count)]) + data }
    }

    func testHandshakeCarriesTheCredentialAsSubprotocolsAndNothingElse() async throws {
        let server = try Server(.accept(select: 0, frames: [Server.text(#"{"t":"hello"}"#), Server.binary(Data([1, 2, 3]))], close: 4408))
        let url = try await server.start()
        defer { server.listener.cancel() }

        let socket = try await within { try await ProviderURLSessionConnector().connect(to: url, subprotocols: ["uterm.ticket", "abc.def"]) }
        let request = try await within { await server.request.take() }
        let lower = request.lowercased()
        XCTAssertTrue(lower.contains("sec-websocket-protocol: uterm.ticket, abc.def"), request)
        // 带着 Origin 出示凭据的只能是拿到了凭据的网页，Provider 会拒绝；原生客户端的握手里不能有它。
        XCTAssertFalse(lower.contains("\r\norigin:"), request)
        XCTAssertFalse(lower.contains("\r\ncookie:"), request)
        XCTAssertFalse(lower.contains("\r\nauthorization:"), request)
        XCTAssertFalse(request.components(separatedBy: "\r\n")[0].contains("?"), "凭据不进 URL")

        let first = try await within { try await socket.receive() }
        XCTAssertEqual(first, .text(#"{"t":"hello"}"#))
        let second = try await within { try await socket.receive() }
        XCTAssertEqual(second, .binary(Data([1, 2, 3])))
        do {
            _ = try await within { try await socket.receive() }
            XCTFail("连接应当已经关闭")
        } catch {
            XCTAssertEqual(error as? ProviderSocketError, .closed(code: 4408), "协议自定义的关闭码要原样交上来")
        }
        socket.close()
    }

    func testServerMustSelectTheFirstSubprotocol() async throws {
        for select in [nil, 1] as [Int?] {
            let server = try Server(.accept(select: select, frames: [], close: nil))
            let url = try await server.start()
            defer { server.listener.cancel() }
            do {
                _ = try await within { try await ProviderURLSessionConnector().connect(to: url, subprotocols: ["uterm.ticket", "abc.def"]) }
                XCTFail("没有选中第一项应当按打开失败处理")
            } catch {
                XCTAssertNotNil(error as? ProviderSocketError, "\(error)")
            }
        }
    }

    func testRefusedHandshakeReportsItsStatus() async throws {
        for status in [401, 403, 429] {
            let server = try Server(.refuse(status))
            let url = try await server.start()
            defer { server.listener.cancel() }
            do {
                _ = try await within { try await ProviderURLSessionConnector().connect(to: url, subprotocols: ["uterm.ticket", "abc.def"]) }
                XCTFail("应当握手失败")
            } catch {
                XCTAssertEqual(error as? ProviderSocketError, .handshake(status: status))
            }
        }
    }
}
