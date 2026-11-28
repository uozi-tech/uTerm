import Darwin
import Foundation
import OSLog

/// `console.sock` 的服务端：桥接进程（Claude Code 拉起的 channel MCP 服务）经它和聊天窗口收发。
///
/// 连接、成帧、心跳、`SCM_RIGHTS` 全部借 `ControlServer`（另起一个实例，监听另一个文件），动作只认
/// `console-*` 一组。和命令行接口的两个开关无关：控制台是用户在界面里建的，socket 0600、只有本用户能连，
/// 门禁与命令行接口一样就是这些（见 `docs/cli-and-skills.md`「为什么没有 token 鉴权」）。
@MainActor
final class ConsoleChatService {
    static let shared = ConsoleChatService()

    private static let logger = Logger(subsystem: "com.uozi.uTerm", category: "ConsoleChat")
    private var server: ControlServer?
    /// 控制台 id → 聊天。由 `ConsoleRuntime` 提供，测试里换成假的。
    var hubLookup: (UUID) -> ConsoleChatHub? = { ConsoleRuntime.shared.hub(for: $0) }
    var nameLookup: (UUID) -> String? = { ConsoleProfileStore.shared.profile($0)?.name }
    private(set) var startupError: String?

    var socketURL: URL { ControlProtocol.consoleSocketURL }

    func startIfNeeded() {
        guard server == nil else { return }
        try? FileManager.default.createDirectory(at: socketURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let server = ControlServer(socketURL: socketURL, requestHandler: { request in
            await ConsoleChatService.shared.handle(request)
        })
        startupError = server.start()
        if let startupError {
            Self.logger.error("console socket failed: \(startupError, privacy: .public)")
            return
        }
        self.server = server
    }

    func stop() {
        server?.stop()
        server = nil
    }

    func handle(_ request: ControlRequest) async -> ControlResponse {
        if request.action == .ping {
            return .success(id: request.id, message: "pong")
        }
        guard request.action.group == .console else {
            return .failure(id: request.id, code: .invalid_request,
                            message: String(localized: "控制台的 socket 只接 console-* 动作"))
        }
        guard let payload = request.console, let consoleID = UUID(uuidString: payload.console),
              let hub = hubLookup(consoleID) else {
            return .failure(id: request.id, code: .invalid_request,
                            message: String(localized: "没有这个控制台（可能已被删除）"))
        }
        do {
            var response = ControlResponse.success(id: request.id, message: "ok")
            response.console = try await perform(request.action, payload: payload, hub: hub, consoleID: consoleID)
            return response
        } catch let error as ConsoleAttachmentError {
            let message: String
            switch error {
            case .tooLarge:
                message = String(localized: "附件太大（上限 \(Int(ConsoleWire.maxAttachmentBytes / 1024 / 1024)) MB）")
            case .notFound:
                message = String(localized: "没有这个附件")
            case .unreadable:
                message = String(localized: "附件读不出来")
            }
            return .failure(id: request.id, code: error == .tooLarge ? .file_too_large : .file_not_found, message: message)
        } catch {
            return .failure(id: request.id, code: .operation_failed, message: error.localizedDescription)
        }
    }

    private func perform(_ action: ControlAction, payload: ConsoleWireRequest, hub: ConsoleChatHub,
                         consoleID: UUID) async throws -> ConsoleWireResponse {
        switch action {
        case .consoleHello:
            hub.hello(payload.hello ?? ConsoleBridgeHello(version: "unknown"))
            return ConsoleWireResponse(name: nameLookup(consoleID), cursor: 0)
        case .consolePoll:
            let wait = min(max(payload.waitSeconds ?? ConsoleWire.defaultPollSeconds, 0), ConsoleWire.maxPollSeconds)
            let result = await hub.poll(cursor: payload.cursor ?? 0, waitSeconds: wait)
            return ConsoleWireResponse(events: result.events, cursor: result.cursor)
        case .consolePost:
            guard let post = payload.post else { throw ConsoleAttachmentError.unreadable }
            let context = ControlRequestContext.current
            var files: [(name: String, mime: String?, data: Data)] = []
            for file in (post.files ?? []).prefix(ConsoleWire.maxFilesPerPost) {
                guard let fd = context?.takeFileDescriptor() else { break }
                let data = try await Self.readAll(fd: fd)
                files.append((file.name, file.mime, data))
            }
            try hub.post(post, files: files)
            return ConsoleWireResponse()
        case .consoleFetch:
            guard let id = payload.attachment else { throw ConsoleAttachmentError.notFound }
            let (info, url) = try hub.attachmentData(id)
            guard let fd = ControlRequestContext.current?.takeFileDescriptor() else { throw ConsoleAttachmentError.unreadable }
            try await Self.copy(url, to: fd)
            return ConsoleWireResponse(attachment: info)
        default:
            throw ConsoleAttachmentError.unreadable
        }
    }

    /// 读完一个交来的 fd（之后关掉）。超过上限抛 `tooLarge`。读在后台线程上，不卡主线程。
    nonisolated static func readAll(fd: Int32) async throws -> Data {
        try await Task.detached(priority: .utility) {
            defer { Darwin.close(fd) }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 256 * 1024)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ConsoleAttachmentError.unreadable
                }
                if count == 0 { break }
                data.append(buffer, count: count)
                guard Int64(data.count) <= ConsoleWire.maxAttachmentBytes else { throw ConsoleAttachmentError.tooLarge }
                IOActivity.touch()
            }
            return data
        }.value
    }

    /// 把附件写进交来的 fd（之后关掉）。
    nonisolated static func copy(_ url: URL, to fd: Int32) async throws {
        try await Task.detached(priority: .utility) {
            defer { Darwin.close(fd) }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { throw ConsoleAttachmentError.notFound }
            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw ConsoleAttachmentError.unreadable
                    }
                    offset += written
                    IOActivity.touch()
                }
            }
        }.value
    }
}
