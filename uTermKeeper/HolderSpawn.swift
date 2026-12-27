import Darwin
import Foundation

/// 起一个 `uterm-holder`。管家起，管家用不了时 `uTermShellAgent` 自己起，是同一份代码。
nonisolated enum HolderSpawn {
    /// `control`：（这边的 fd，在 holder 里放到哪）。
    static func start(_ holder: String, arguments: [String], environment: [String], logPath: String, control: (from: Int32, to: Int32)?, ownsResponsibility: Bool) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        setDetachedFlags(&attributes)
        if ownsResponsibility { disclaimResponsibility(&attributes) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_addopen(&actions, 2, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        if let control { posix_spawn_file_actions_adddup2(&actions, control.from, control.to) }

        let cArguments = ([holder] + arguments).map { strdup($0) } + [nil], cEnvironment = environment.map { strdup($0) } + [nil]
        defer {
            cArguments.forEach { free($0) }
            cEnvironment.forEach { free($0) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, holder, &actions, &attributes, cArguments, cEnvironment)
        guard result == 0 else { throw KeeperWire.Failure(what: String(cString: strerror(result))) }
        return pid
    }

    /// 自己一个会话，不带走任何 fd，信号回到默认：起它的服务结束时它照常跑。
    static func setDetachedFlags(_ attributes: inout posix_spawnattr_t?) {
        var noSignals = sigset_t(), allSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
    }

    /// 让新进程自己当责任进程（Terminal、iTerm、lldb 都这么起子进程）。
    ///
    /// 本地网络权限按责任进程放行。默认责任进程是 App：App 一死，系统立刻丢弃这个进程树上局域网连接的包，
    /// App 重开也恢复不了，写一次就 EHOSTUNREACH。holder 自己当责任进程后，权限归它（它是 App 包 `uterm-holder.app`，说明文字在包的 Info.plist 里），
    /// 跟 App 活不活无关。文稿等隐私授权也跟着归它，所以本机 shell 要用户选，SSH 用不到这些授权，总是这样起。SPI 没有头文件，SDK 也不保证有符号，所以按名字找；找不到就退回默认行为。
    static func disclaimResponsibility(_ attributes: inout posix_spawnattr_t?) {
        typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let symbol = dlsym(defaultHandle, "responsibility_spawnattrs_setdisclaim") else { return }
        _ = unsafeBitCast(symbol, to: Disclaim.self)(&attributes, 1)
    }

    /// 用户的登录 shell（目录服务里的 `UserShell`），取不到就用 zsh。
    static func loginShell() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/bin/zsh"
    }
}
