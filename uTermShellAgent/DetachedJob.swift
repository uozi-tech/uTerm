import Darwin
import Foundation

/// 登记成系统的后台项目、由 launchd 起的一个程序：它自成一组（coalition），不再算在 uTerm 名下。
///
/// 只 `setsid` 不够：那样起的程序仍和 App 同组，在程序坞里「强制退出」「停止在后台运行」时系统把整组一起结束；App 退出后
/// 图标也留在程序坞，直到它们都结束。临时登记（`launchctl bootstrap` 一个别处的文件）也不够：强制退出时系统会把 App
/// 登记过、又不在「登录项与扩展」里的任务一并清掉（2026-12-27 实测）。
///
/// 所以写成用户 `~/Library/LaunchAgents` 里的一个文件，在「登录项与扩展」里看得到，用户能关。没有 `RunAtLoad`：登录时不运行，
/// 要用时才起。不用 `SMAppService`：沙盒 App 登记不了不带沙盒的程序；同一个 bundle id 有两份 App 时它会指错；更新要先注销，
/// 会打断正在跑的。
///
/// 权限仍算在 uTerm 名下：程序在 App 包里、同一个团队签名，系统按所在的包归属（docs/agent-session.md「独立于 uTerm 运行」）。
nonisolated struct DetachedJob {
    let label: String
    /// 「登录项与扩展」里归到哪个 App。
    let app: String
    var directory = NSHomeDirectory() + "/Library/LaunchAgents"

    private static let launchctl = "/bin/launchctl"
    private var domain: String { "gui/\(getuid())" }
    private var file: String { directory + "/\(label).plist" }

    /// 登记并起来。调用前要确认它没在跑（`pid`）：里面写的可能是上一个版本的路径，要重新登记。
    /// 文件会一直留着，所以 `environment` 里只能放固定的几项；别的由程序自己从登录 shell 取。
    func start(_ executable: String, _ arguments: [String], environment: [String: String], logPath: String) throws {
        let description: [String: Any] = [
            "Label": label,
            "AssociatedBundleIdentifiers": [app],
            "ProgramArguments": [executable] + arguments,
            "EnvironmentVariables": environment,
            "StandardErrorPath": logPath,
            // 用户在等它答话，不按后台任务限速。
            "ProcessType": "Interactive",
            // 它自己正常退出时，用户让它留下的程序（比如开发服务器）照旧留着；要一起结束的走 `ProcessTree`。
            "AbandonProcessGroup": true,
            "ExitTimeOut": 10,
            // 缺省要隔 10 秒才肯再起：刚起来就崩溃、刚换新时会一直等着。
            "ThrottleInterval": 1,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: description, format: .xml, options: 0)
        // 没变就不动它：每改一次，系统都可能再通知用户一次。
        if FileManager.default.contents(atPath: file) != data {
            unload()
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try data.write(to: URL(filePath: file), options: .atomic)
        }
        if Self.run(["list", label]).status != 0 { try check(Self.run(["bootstrap", domain, file])) }
        try check(Self.run(["kickstart", "\(domain)/\(label)"]))
    }

    private func check(_ result: (status: Int32, output: String)) throws {
        // 用户在「登录项与扩展」里关掉了也走这里。
        guard result.status == 0 else { throw Failure(status: result.status, text: result.output) }
    }

    /// 登记着、正在跑的那个进程。
    var pid: pid_t? {
        let result = Self.run(["list", label])
        guard result.status == 0, let line = result.output.split(separator: "\n").first(where: { $0.contains("\"PID\" = ") }) else { return nil }
        return pid_t(line.filter(\.isNumber))
    }

    var isInstalled: Bool { FileManager.default.fileExists(atPath: file) }

    /// 注销并删掉文件，「登录项与扩展」里就没有它了。还在跑的会被要求退出。
    func remove() {
        unload()
        try? FileManager.default.removeItem(atPath: file)
    }

    private func unload() { _ = Self.run(["bootout", "\(domain)/\(label)"]) }

    struct Failure: LocalizedError {
        let status: Int32
        let text: String
        var errorDescription: String? { "launchctl \(status) \(text.trimmingCharacters(in: .whitespacesAndNewlines))" }
    }

    /// 不能用 `Process`：辅助程序忽略 `SIGCHLD`，它拿到的退出码永远是 0，没登记上也会当成登记了（见 `ExitWatch`）。
    private static func run(_ arguments: [String]) -> (status: Int32, output: String) {
        do {
            let done = try RemoteFileService.spawn(executable: launchctl, arguments: [launchctl] + arguments, directory: nil,
                                                   idleSeconds: 10, maxDuration: 10, maxBytes: 64 * 1024, terminateGraceSeconds: 0)
            return (done.result.exitCode ?? -1, String(decoding: done.output, as: UTF8.self))
        } catch { return (-1, error.localizedDescription) }
    }
}

/// 一个程序和它起的所有东西，要一起结束时用。
nonisolated enum ProcessTree {
    struct Member: Hashable {
        let pid: pid_t
        /// PID 会被重用：开始时间也对得上才是同一个。
        let startedAt: UInt64
    }

    /// 结束 `root` 和它名下的全部进程，回有没有都结束。先请它自己收尾，到时间还在的强制结束。
    /// 和 `outsider`（App 自己）不同组的，按组找：脱离了父进程的也找得到，又不会碰到别人的。同组的只能按父子关系找。
    static func end(_ root: pid_t, outsider: pid_t, grace: TimeInterval = 5) -> Bool {
        guard let first = member(root) else { return true }
        let group = coalition(of: root).flatMap { $0 == coalition(of: outsider) ? nil : $0 }
        let children = descendants(of: root)
        kill(root, SIGTERM)
        if !wait(grace, until: { !isAlive(first) }) {
            kill(root, SIGKILL)
            _ = wait(1, until: { !isAlive(first) })
        }
        func rest() -> Set<Member> {
            var found = children.filter(isAlive)
            if let group { found.formUnion(members(of: group).compactMap(member)) }
            return found
        }
        for signal in [SIGTERM, SIGKILL] {
            let left = rest()
            if left.isEmpty { return !isAlive(first) }
            for one in left { kill(one.pid, signal) }
            _ = wait(1, until: { rest().isEmpty })
        }
        return rest().isEmpty && !isAlive(first)
    }

    static func descendants(of root: pid_t) -> Set<Member> {
        var children: [pid_t: [pid_t]] = [:]
        for pid in all() { if let parent = info(pid)?.pbi_ppid { children[pid_t(parent), default: []].append(pid) } }
        var found: Set<Member> = [], waiting = [root]
        while let next = waiting.popLast() {
            for child in children[next] ?? [] {
                if let one = member(child), found.insert(one).inserted { waiting.append(child) }
            }
        }
        return found
    }

    static func startedAt(_ pid: pid_t) -> Date? {
        info(pid).map { Date(timeIntervalSince1970: TimeInterval($0.pbi_start_tvsec)) }
    }

    /// 正在跑 `executable` 的那一个。
    static func running(_ executable: String) -> pid_t? {
        guard let resolved = realpath(executable, nil) else { return nil }
        defer { free(resolved) }
        let path = String(cString: resolved)
        return all().first { self.path(of: $0) == path }
    }

    static func path(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return count > 0 ? String(decoding: buffer.prefix(Int(count)), as: UTF8.self) : nil
    }

    /// 系统按这个分组结束一个 App 的全部进程。没有公开的头文件；取不到就按父子关系找。
    static func coalition(of pid: pid_t) -> UInt64? {
        var ids = [UInt64](repeating: 0, count: 5) // 前两个是资源组、进程组的编号，后面保留。
        let size = Int32(ids.count * MemoryLayout<UInt64>.size)
        return proc_pidinfo(pid, 20 /* PROC_PIDCOALITIONINFO */, 0, &ids, size) == size && ids[0] != 0 ? ids[0] : nil
    }

    /// 归在这一组里的全部进程。
    static func members(of group: UInt64) -> [pid_t] { all().filter { coalition(of: $0) == group } }

    private static func all() -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 256)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return pids.prefix(Int(max(count, 0))).filter { $0 > 1 }
    }

    private static func info(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    private static func member(_ pid: pid_t) -> Member? {
        info(pid).flatMap { $0.pbi_status == SZOMB ? nil : Member(pid: pid, startedAt: $0.pbi_start_tvsec * 1_000_000 + $0.pbi_start_tvusec) }
    }

    private static func isAlive(_ one: Member) -> Bool { member(one.pid) == one }

    private static func wait(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else { return false }
            usleep(20_000)
        }
        return true
    }
}
