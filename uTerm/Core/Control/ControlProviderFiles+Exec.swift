import Foundation

/// `ControlProviderFiles` 里要在目标上起程序的那几样：列 git 跟踪的文件、复制（`cp`）、补丁（`patch`）、扩展属性
/// （`xattr`，Mac 自带）、跑命令。都走命令通道（协议第 12 节），经连接池的执行器与 `SupervisedExec`：静默超时、总时长
/// 上限、超时终止进程组都和 `run` 一样。
///
/// 注入：路径、属性名一律经 `ControlHandler.shellJoin` 单引号引用；补丁正文、属性值经标准输入或十六进制交过去，
/// 不拼进命令里。
extension ControlProviderFiles.Operation {

    /// 一次工具调用的结果。
    nonisolated struct ToolResult {
        let output: String
        let exitCode: Int?
        let truncated: Bool
        let timedOut: Bool
        let timeoutReason: String?
        let killed: Bool
        let durationMs: Int
    }

    /// 在目标上跑一条命令。目标没有命令通道时回 `unsupported`。
    /// - Parameter keepsEnd: 输出超过 `maxBytes` 时留结尾（`mac run`，同配对过的 Mac），缺省留开头。
    func tool(_ command: String, stdin: Data? = nil, idle: Int = 30, maxDuration: Int = 120,
              maxBytes: Int = 256 * 1024, keepsEnd: Bool = false) async throws -> ToolResult {
        guard owner.hasExec else { throw ControlProviderFiles.unsupported(request.op) }
        let started = Date()
        let executor = try await owner.pool.executor(for: owner.spec, maxLines: 1_000_000, maxBytes: maxBytes)
        let limits = SupervisedExec.Limits(idle: .seconds(idle), maxDuration: .seconds(maxDuration),
                                           maxLines: 1_000_000, maxBytes: maxBytes, keepsEnd: keepsEnd)
        // `SupervisedExec` 的结果去掉了首尾的换行（`run` 的口径）；没截断时从包装后的原始输出里取原样的那段，
        // `mac run` 才和配对过的 Mac 一字不差。`redact` 在裁剪之前看得到整段，借它取一份。
        let verbatim = Verbatim()
        let outcome = await SupervisedExec.run(command, on: executor, limits: limits, stdin: stdin,
                                               redact: { raw in verbatim.capture(raw); return raw })
        let elapsed = Int(Date().timeIntervalSince(started) * 1000)
        switch outcome {
        case .completed(let result):
            let output = result.truncated ? result.output : (verbatim.output ?? result.output)
            return ToolResult(output: output, exitCode: result.exitCode, truncated: result.truncated,
                              timedOut: false, timeoutReason: nil, killed: false, durationMs: elapsed)
        case .stalled(let stalled):
            return ToolResult(output: stalled.partial.output, exitCode: nil, truncated: stalled.partial.truncated,
                              timedOut: true, timeoutReason: stalled.reason.rawValue, killed: stalled.kill == .signalled,
                              durationMs: elapsed)
        case .failed(let failure):
            if let connect = failure.underlying as? ControlConnectError { throw connect }
            throw RemoteFileError(.unreachable, failure.rawText)
        }
    }

    private func quoted(_ parts: [String]) -> String { ControlHandler.shellJoin(parts) }

    /// 包装输出里命令自己的那段：退出码哨兵前面那个换行是包装加的（`SSHCommandExecutor.wrapAnnouncingPID`）。
    private nonisolated final class Verbatim: @unchecked Sendable {
        private let lock = NSLock()
        private var captured: String?

        func capture(_ raw: String) {
            guard let range = raw.range(of: "\n" + SSHCommandExecutor.sentinel + ":", options: .backwards) else { return }
            lock.withLock { captured = String(raw[..<range.lowerBound]) }
        }

        var output: String? { lock.withLock { captured } }
    }

    // MARK: - git 跟踪的文件

    /// 根目录在 git 仓库里、目标上又有 git 时，按 git 的口径列文件（已跟踪的加上没被忽略的新文件），同
    /// `RemoteFileService.gitFiles`：找 git 只在 `RemoteFileService.gitCandidates` 里找（Mac 上不碰会弹安装框的
    /// `/usr/bin/git`；不是 Mac 的目标上才用 PATH 里的）。没有命令通道、不在仓库里、没有 git、列表被截断都回 nil，
    /// 调用方退回按名字跳过的遍历。
    func gitFiles(root: String) async -> [String]? {
        guard owner.hasExec else { return nil }
        let listing = quoted(["-C", root, "ls-files", "-z", "-co", "--exclude-standard"])
        let candidates = quoted(RemoteFileService.gitCandidates)
        let command = "for g in \(candidates); do if [ -x \"$g\" ]; then exec \"$g\" \(listing); fi; done\n"
            + "[ \"$(uname)\" = Darwin ] || exec git \(listing)\nexit 127"
        guard let result = try? await tool(command, idle: 10, maxDuration: 15, maxBytes: 64 << 20),
              result.exitCode == 0, !result.truncated, !result.timedOut else { return nil }
        return result.output.split(separator: "\0").map(String.init)
    }

    // MARK: - 复制、补丁、扩展属性

    func copy() async throws {
        guard owner.hasExec else { throw ControlProviderFiles.unsupported(request.op) }
        let path = try await resolve(request.path)
        let destination = try await resolve(request.newPath)
        guard await exists(path) else { throw RemoteFileError(.notFound, String(localized: "\(path)：不存在")) }
        if await exists(destination) {
            guard request.has(RemoteFileOption.replace) else {
                throw RemoteFileError(.exists, String(localized: "\(destination)：已经存在"))
            }
            try await remove(destination, recursive: true)
        }
        let result = try await tool(quoted(["cp", "-pR", path, destination]), maxDuration: 3600)
        guard result.exitCode == 0 else {
            throw RemoteFileError(.failed, "\(path)：\(result.output.suffix(500))")
        }
    }

    /// unified diff 经标准输入交给目标上的 `patch`（参数同配对过的 Mac）。
    func patch() async throws {
        guard owner.hasExec else { throw ControlProviderFiles.unsupported(request.op) }
        let directory = try await resolve(request.path ?? "~")
        guard !body.isEmpty else { throw RemoteFileError(.invalid, String(localized: "补丁是空的")) }
        var arguments = ["patch", "-p\(max(0, request.strip ?? 1))", "--batch", "--forward", "--no-backup-if-mismatch",
                         "-r", "-"]
        if request.has(RemoteFileOption.dryRun) { arguments.append("--dry-run") }
        let result = try await tool("cd -- " + quoted([directory]) + " && " + quoted(arguments), stdin: body,
                                    maxBytes: 64 * 1024)
        reply.exec = Self.execResult(result)
        reply.path = directory
        output = Data(result.output.utf8)
        if result.exitCode != 0 {
            throw RemoteFileError(.conflict, String(localized: "补丁没打上：\(String(result.output.suffix(2000)))"))
        }
    }

    /// Mac 自带的 `xattr`。值经十六进制来回（`-px` / `-wx`），二进制也不走样。
    func extendedAttribute() async throws {
        guard owner.hasExec else { throw ControlProviderFiles.unsupported(request.op) }
        let path = try await resolve(request.path)
        let action = request.action ?? "list"
        func name() throws -> String {
            guard let name = request.name, !name.isEmpty else { throw RemoteFileError(.invalid, String(localized: "缺少属性名")) }
            return name
        }
        let arguments: [String]
        switch action {
        case "list": arguments = ["xattr", path]
        case "get": arguments = ["xattr", "-px", try name(), path]
        case "set": arguments = ["xattr", "-wx", try name(), body.map { String(format: "%02x", $0) }.joined(), path]
        case "remove": arguments = ["xattr", "-d", try name(), path]
        default: throw RemoteFileError(.invalid, String(localized: "xattr 的 action 只能是 list / get / set / remove"))
        }
        let result = try await tool(quoted(arguments))
        guard result.exitCode == 0 else {
            let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let missing = detail.localizedCaseInsensitiveContains("No such")
            throw RemoteFileError(missing ? .notFound : .failed, "\(path)：\(detail.prefix(300))")
        }
        switch action {
        case "list":
            reply.names = result.output.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        case "get":
            let hex = result.output.filter(\.isHexDigit)
            var bytes = Data(capacity: hex.count / 2)
            var index = hex.startIndex
            while let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex), index < hex.endIndex {
                if let byte = UInt8(hex[index..<next], radix: 16) { bytes.append(byte) }
                index = next
            }
            output = bytes
        default:
            break
        }
    }

    // MARK: - 跑命令

    /// 在用户的登录 shell 里跑一整串命令（同配对过的 Mac：`-l -c`，目录缺省是主目录；输出超过上限时留结尾）。
    func exec() async throws {
        guard let command = request.command, !command.isEmpty else {
            throw RemoteFileError(.invalid, String(localized: "缺少要跑的命令"))
        }
        let directory = try await resolve(request.path ?? "~")
        guard Self.isDirectory(try await sftp.stat(directory).permissions ?? 0) else {
            throw RemoteFileError(.notDirectory, String(localized: "\(directory)：路径里有一段不是目录"))
        }
        let wrapped = "cd -- " + quoted([directory]) + " || exit 1\nexec \"${SHELL:-/bin/sh}\" -l -c " + quoted([command])
        let result = try await tool(wrapped,
                                    idle: Int(min(max(1, request.seconds ?? 60), 1800)),
                                    maxDuration: Int(min(max(1, request.maxDuration ?? 3600), 21600)),
                                    maxBytes: min(max(1, request.maxBytes ?? 16000), RemoteFileLimits.maxChunkBytes),
                                    keepsEnd: true)
        reply.exec = Self.execResult(result)
        reply.path = directory
        output = Data(result.output.utf8)
    }

    static func execResult(_ result: ToolResult) -> RemoteFileExecResult {
        RemoteFileExecResult(exitCode: result.exitCode.map { Int32(clamping: $0) }, timedOut: result.timedOut,
                             timeoutReason: result.timeoutReason, killed: result.killed, truncated: result.truncated,
                             durationMs: result.durationMs)
    }
}
