import Foundation
@testable import uTerm

/// 跑真工具的用例自己的一份 `agentd`：包里的程序，socket 和数据目录都在测试的临时目录里。
///
/// 不经 `openAgentd`：那是用户的 App 正用着的那一份，连上去会看见、还会放掉用户的会话。
/// 由辅助程序在沙盒外起（编码工具要用户的 `PATH` 与登录状态），socket 放在容器里，测试宿主才连得上。
@MainActor
final class IsolatedAgentd {
    private let directory: URL
    private let pid: String
    private let shell: RemoteMacFileProvider

    private init(directory: URL, pid: String, shell: RemoteMacFileProvider) {
        self.directory = directory
        self.pid = pid
        self.shell = shell
    }

    static func start() async throws -> IsolatedAgentd {
        // socket 的路径不能超过 104 字节，名字取短的。
        let directory = FileManager.default.temporaryDirectory.appending(path: "ag-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let program = Bundle.main.bundleURL.appending(path: "Contents/Helpers/uterm-agentd").path
        let shell = RemoteMacFileProvider.localShellAgent()
        let command = "exec \"$0\" --socket \"$1/s\" --data \"$1\" --idle-exit 2m"
        let pid = try await shell.exec("nohup \"$SHELL\" -lc '\(command)' '\(program)' '\(directory.path)' </dev/null >/dev/null 2>'\(directory.path)/log' & echo $!")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let agentd = IsolatedAgentd(directory: directory, pid: pid, shell: shell)
        let deadline = Date().addingTimeInterval(20)
        while true {
            do {
                _ = try agentd.open()
                return agentd
            } catch {
                guard Date() < deadline else {
                    let log = (try? String(contentsOf: directory.appending(path: "log"), encoding: .utf8)) ?? ""
                    await agentd.stop()
                    throw BotTools.Failure("agentd 没起来：\(error) \(log)")
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func connect() throws -> AgentdSocket { AgentdSocket(try open()) }

    /// 只停自己起的这一个。
    func stop() async {
        if Int32(pid) != nil { _ = try? await shell.exec("kill \(pid)") }
        try? FileManager.default.removeItem(at: directory)
    }

    private func open() throws -> FileHandle {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(directory.appending(path: "s").path.utf8)
        guard path.count < MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return handle
    }
}
