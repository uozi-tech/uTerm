import Foundation

/// 终端、文件、命令三种通道结束之后怎么办（协议 6.6）。画面通道那张表（`ProviderReconnect`）照用，
/// 这里只多认 6.6 加的三种 `code`，以及握手阶段按 HTTP 状态码表达的拒绝。
nonisolated enum ProviderChannelVerdict: Equatable, Sendable {
    /// 终端已经结束（`terminal_gone`），不重连。
    case terminalGone
    /// 同一个终端在别处接上了（`superseded`），不自动重连。
    case superseded
    /// 命令或终端没能起来（4500 `exec_failed` / `terminal_failed`），报告失败，不自动重试。
    case startFailed
    case then(ProviderReconnect)

    /// - Parameters:
    ///   - closeCode: 握手被拒时传 `closeCode(forHandshake:)` 折出来的码。
    ///   - credentialRetried: 上一次已经因为凭据被拒续过一回。
    ///   - afterStart: 关闭码是在发出 `start` 之后收到的（不是握手、链路的 `ACCEPT` 之前的拒绝）。
    static func after(_ kind: ProviderChannelKind, closeCode: Int?, notice: ProviderStreamNotice?,
                      credentialRetried: Bool, afterStart: Bool) -> ProviderChannelVerdict {
        switch closeCode {
        // 4404 / 4409 在画面那张表里是「目标没了 / 换了归属」；终端通道上同一个码另有一种含义，靠 `code` 分。
        // 终端通道上没有说明的 4404 按终端已结束算：目标真没了的话，这个终端也一样接不回来了。
        // 只对发出 `start` 之后的 4404 这样算：握手时还没说要哪个终端，那时的 404 只能是目标不存在。
        case 4404 where kind == .terminal && afterStart && notice?.code != "machine_not_found":
            return .terminalGone
        case 4409 where kind == .terminal && notice?.code == "superseded":
            return .superseded
        case 4500 where notice?.code == "exec_failed" || notice?.code == "terminal_failed":
            return .startFailed
        // 握手的 403：这个账户没有这种通道的权限（6.6）。画面那张表里没有这个码。
        case 4403:
            return .then(.stop(.targetGone))
        default:
            return .then(ProviderReconnect.after(closeCode: closeCode, notice: notice, credentialRetried: credentialRetried))
        }
    }

    /// 握手阶段的拒绝（6.6、7.1）折成 4000 + 状态码，和握手之后的关闭码、链路上的 `CLOSE`（13.4）走同一张表。
    /// 其余的 5xx、连不上都按「没有关闭码就断了」处理：退避重连。
    static func closeCode(forHandshake status: Int?) -> Int? {
        guard let status, [401, 403, 404, 429, 503].contains(status) else { return nil }
        return 4000 + status
    }

    /// 通道打开时抛的错（`ProviderChannelOpener.open`）折成关闭码；打开 / 续会话的请求失败（`ProviderError`）原样交回。
    static func closeCode(forOpenFailure error: any Error) -> Result<Int?, ProviderError> {
        switch error {
        case ProviderSocketError.handshake(let status): return .success(closeCode(forHandshake: status))
        case ProviderSocketError.closed(let code): return .success(code)
        case let error as ProviderError: return .failure(error)
        default: return .success(nil)
        }
    }
}

/// 通道里服务端发的文本消息：`hello`、`state`、`exit`、`unavailable`（第 10、12 节与 6.5）。一个类型装下各节的字段，
/// 没用到的就是 nil；不认识的字段忽略。
nonisolated struct ProviderChannelText: Decodable, Sendable {
    var t: String?
    // hello（终端）
    var terminal: String?
    var offset: UInt64?
    var end: UInt64?
    var detachSeconds: Int?
    // state（终端）
    var busy: Bool?
    var cwd: String?
    var home: String?
    // exit（终端、命令）
    var code: Int?
    var signal: String?
    // unavailable
    var message: String?
    var cause: String?
    var helperCode: String?

    /// `unavailable` 的 `code` 是字符串，`exit` 的 `code` 是数字：同一个键两种类型，分开解。
    var noticeCode: String?

    private enum Keys: String, CodingKey {
        case t, terminal, offset, end, detachSeconds, busy, cwd, home, code, signal, message, cause, helperCode
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        t = try? c.decodeIfPresent(String.self, forKey: .t)
        terminal = try? c.decodeIfPresent(String.self, forKey: .terminal)
        offset = try? c.decodeIfPresent(UInt64.self, forKey: .offset)
        end = try? c.decodeIfPresent(UInt64.self, forKey: .end)
        detachSeconds = try? c.decodeIfPresent(Int.self, forKey: .detachSeconds)
        busy = try? c.decodeIfPresent(Bool.self, forKey: .busy)
        cwd = try? c.decodeIfPresent(String.self, forKey: .cwd)
        home = try? c.decodeIfPresent(String.self, forKey: .home)
        code = try? c.decodeIfPresent(Int.self, forKey: .code)
        noticeCode = try? c.decodeIfPresent(String.self, forKey: .code)
        signal = try? c.decodeIfPresent(String.self, forKey: .signal)
        message = try? c.decodeIfPresent(String.self, forKey: .message)
        cause = try? c.decodeIfPresent(String.self, forKey: .cause)
        helperCode = try? c.decodeIfPresent(String.self, forKey: .helperCode)
    }

    static func parse(_ text: String) -> ProviderChannelText? {
        try? JSONDecoder().decode(ProviderChannelText.self, from: Data(text.utf8))
    }

    /// `unavailable` 时它说明了什么。
    var notice: ProviderStreamNotice? {
        guard t == "unavailable" else { return nil }
        return ProviderStreamNotice(code: noticeCode, message: message, cause: cause, helperCode: helperCode)
    }
}

/// 客户端往通道里发的一条 JSON 文本。
nonisolated enum ProviderChannelJSON {
    static func text(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // 这几种消息都是本端自己拼的简单结构，编不出来是程序错误。
        let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// 只有 `t` 的消息（`terminate`、`eof`）。
    static func bare(_ type: String) -> String {
        text(["t": type])
    }
}

/// 通道开了，但在说上话（终端的 `hello`、命令的 `hello`、SFTP 的版本应答）之前就结束了。`code` 是关闭码。
nonisolated struct ProviderChannelNotReady: Error {
    var code: Int?
    var notice: ProviderStreamNotice?
    /// 开头那条有副作用的消息（命令的 `start`）已经发出去了：`hello` 也许只是丢在路上，事情可能已经做了。
    var mayHaveStarted = false
}

nonisolated extension ProviderChannelOpener {
    /// 开一条通道，交给 `prepare` 说完开头的话。凭据被拒续一次再开；连不上、服务端一时不行的再试一次；按规则该停的
    /// 抛 `ProviderChannelError`。`prepare` 抛 `ProviderChannelNotReady` 表示还没说上话连接就没了，其余的错误原样抛出。
    ///
    /// 重来只在确定什么都还没做的时候：握手被拒、或者开头的话还没发出去。开头的话已经发出去（命令的 `start`，
    /// `mayHaveStarted`）之后，只有服务端明确说没起来（4401 凭据不对、4500 没能起来、按规则停下）才算数，
    /// 其余的断开（没有关闭码、4408、5xx……）一律抛 `outcomeUnknown`：再发一遍可能把命令跑两次。
    ///
    /// 只给一次性的通道（命令、文件）用：终端断了要接回，有自己的重连（`ProviderTerminalBackend`）。
    func openChannel<T>(_ kind: ProviderChannelKind,
                        prepare: (any ProviderSocket) async throws -> T) async throws -> T {
        var credentialRetried = false
        var attempts = 0
        while true {
            try Task.checkCancellation()
            attempts += 1
            let code: Int?
            let notice: ProviderStreamNotice?
            let socket: any ProviderSocket
            do {
                socket = try await open(kind)
            } catch {
                switch ProviderChannelVerdict.closeCode(forOpenFailure: error) {
                case .failure(let error): throw ProviderChannelError.from(error)
                case .success(let closed): (code, notice) = (closed, nil)
                }
                try await decide(kind, code: code, notice: notice, afterStart: false, mayHaveStarted: false,
                                 attempts: attempts, credentialRetried: &credentialRetried)
                continue
            }
            let mayHaveStarted: Bool
            do {
                return try await prepare(socket)
            } catch let failed as ProviderChannelNotReady {
                socket.close()
                (code, notice, mayHaveStarted) = (failed.code, failed.notice, failed.mayHaveStarted)
            } catch {
                socket.close()
                throw error
            }
            try await decide(kind, code: code, notice: notice, afterStart: true, mayHaveStarted: mayHaveStarted,
                             attempts: attempts, credentialRetried: &credentialRetried)
        }
    }

    /// 还没说上话就结束了：该停就抛，要续就续，否则返回再试（`mayHaveStarted` 时不再试，见 `openChannel`）。
    private func decide(_ kind: ProviderChannelKind, code: Int?, notice: ProviderStreamNotice?, afterStart: Bool,
                        mayHaveStarted: Bool, attempts: Int, credentialRetried: inout Bool) async throws {
        let verdict = ProviderChannelVerdict.after(kind, closeCode: code, notice: notice,
                                                   credentialRetried: credentialRetried, afterStart: afterStart)
        if mayHaveStarted {
            switch verdict {
            case .startFailed, .then(.stop):
                break
            case .then(.afterRenew) where code == 4401:
                break
            default:
                throw ProviderChannelError.outcomeUnknown
            }
        }
        switch verdict {
        case .startFailed:
            throw ProviderChannelError.startFailed(kind, detail: notice?.message)
        case .terminalGone:
            throw ProviderChannelError.terminalGone
        case .superseded:
            throw ProviderChannelError.superseded
        case .then(.stop(let reason)):
            throw ProviderChannelError.stopped(reason, detail: notice?.message)
        case .then(.afterRenew):
            guard attempts < 3 else { throw ProviderChannelError.disconnected }
            credentialRetried = credentialRetried || code == 4401
            do {
                try await renewCredential()
            } catch let error as ProviderError {
                throw ProviderChannelError.from(error)
            }
        case .then:
            guard attempts < 2 else { throw ProviderChannelError.disconnected }
        }
    }
}
