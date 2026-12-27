#!/usr/bin/env bash
# 常驻的 agentd 真的起停一遍（uTermShellAgent 的 AgentdLauncher、DetachedJob）：独立的数据目录、socket 和任务名，不碰正式版的。
# 测试包在沙盒里起不了这样的进程，所以是个脚本。先跑 scripts/build-agentd.sh --source。
#
#   scripts/agentd-detached-check.sh             # 只验证退回来的启动方式和停止，不登记任何东西
#   scripts/agentd-detached-check.sh --launchd   # 再临时登记一个 launchd 任务（不放进「登录项与扩展」），跑完注销
set -euo pipefail

cd "$(dirname "$0")/.."
[ -x build/agentd/uterm-agentd ] || { echo "先跑 scripts/build-agentd.sh --source" >&2; exit 1; }
work="$(mktemp -d /tmp/uterm-detached.XXXXXX)" # socket 的路径有长度限制，要短。
label="com.uozi.uterm-detached-check.$$"
trap 'launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true; pkill -f "^$work/" 2>/dev/null || true; rm -rf "$work"' EXIT
cp build/agentd/uterm-agentd "$work/uterm-agentd"
cat > "$work/main.swift" <<'SWIFT'
import Darwin
import Foundation
import os

let work = CommandLine.arguments[1], label = CommandLine.arguments[2]
func check(_ condition: Bool, _ what: String) {
    guard condition else { print("FAIL \(what)"); exit(1) }
    print("ok   \(what)")
}
func connect(_ directory: String) -> FileHandle? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array((directory + "/agentd.sock").utf8) + [0]
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    let ok = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard ok == 0 else { close(fd); return nil }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}
func launcher(_ name: String, agents: String) -> AgentdLauncher {
    let directory = work + "/" + name
    try! FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let environment = ["HOME=\(NSHomeDirectory())", "PATH=/usr/bin:/bin", "TERM=xterm-256color", "SECRET=no"]
    return AgentdLauncher(executable: work + "/uterm-agentd", directory: directory, job: DetachedJob(label: label, app: "com.uozi.uterm-detached-check", directory: agents),
                          shell: "/bin/sh", environment: environment, log: Logger(subsystem: "check", category: "agentd")) { connect(directory) }
}
func wait<T>(_ start: (@escaping @Sendable (T) -> Void) -> Void) -> T {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var value: T?
    start { value = $0; done.signal() }
    guard done.wait(timeout: .now() + 40) == .success else { check(false, "没有等到答复"); fatalError() }
    return value!
}
func open(_ launcher: AgentdLauncher) -> (FileHandle?, String?) { wait { done in launcher.open { done(($0, $1)) } } }
func status(_ launcher: AgentdLauncher) -> AgentdLauncher.Status? { wait { done in launcher.status { running, _ in done(running) } } }
func stop(_ launcher: AgentdLauncher) -> String? { wait { done in launcher.stop { done($0) } } }
/// 自己起的、已经结束还没收走的不算。
func isAlive(_ pid: pid_t) -> Bool { ProcessTree.path(of: pid) != nil }

/// 旧的刚收到退出请求时可能还接得上：和 App 一样，再连到换了为止。
func openSuccessor(of old: pid_t, _ launcher: AgentdLauncher) -> Bool {
    for _ in 0..<20 {
        guard open(launcher).0 != nil else { return false }
        if let now = status(launcher), now.pid != old { return now.isDetached }
        usleep(100_000)
    }
    return false
}

/// 停止：连同子进程和自己另开了会话的。
func checkTree() {
    let shell = Process()
    shell.executableURL = URL(filePath: "/bin/sh")
    shell.arguments = ["-c", "trap '' TERM; sleep 300 & perl -MPOSIX -e 'setsid(); sleep 300' & (sleep 300 & wait) & wait; wait; wait"]
    try! shell.run()
    usleep(500_000)
    let found = ProcessTree.descendants(of: shell.processIdentifier)
    check(found.count >= 4, "找得到名下的 \(found.count) 个进程")
    check(ProcessTree.end(shell.processIdentifier, outsider: getpid(), grace: 0.5), "都结束了，包括不理会 SIGTERM 的")
    check(found.allSatisfy { !isAlive($0.pid) }, "没有留下孤儿")
    check(ProcessTree.end(999_999, outsider: getpid()), "已经不在的不算失败")
}

/// 登记不成时：照旧能用，而且只有一个。
func checkFallback() {
    let one = launcher("fallback", agents: "/dev/null/nowhere"), two = launcher("fallback", agents: "/dev/null/nowhere")
    check(status(one) == nil && stop(one) == nil, "没在跑时看状态、停止都不会拉起它")
    let first = open(one), second = open(two)
    check(first.0 != nil && second.0 != nil, "登记不成也连得上 \(first.1 ?? "")")
    let running = status(one)
    check(running != nil && running?.pid == status(two)?.pid && running?.isDetached == false, "只有一个，标着没有独立")
    let mode = try! FileManager.default.attributesOfItem(atPath: work + "/fallback/agentd.sock")[.posixPermissions] as? Int
    check(mode == 0o600, "socket 只有自己能连")
    kill(running!.pid, SIGKILL)
    usleep(200_000)
    let again = open(one)
    check(again.0 != nil && status(one)?.pid != running?.pid, "崩溃之后能重新拉起来")
    let last = status(one)!.pid
    check(stop(one) == nil && !isAlive(last) && status(one) == nil, "停得下来")
}

/// 单独起的那一种。任务文件放在临时目录里，不会出现在「登录项与扩展」里。
func checkLaunchd() {
    let agents = work + "/agents", one = launcher("job", agents: agents), two = launcher("job", agents: agents)
    let first = open(one), second = open(two)
    check(first.0 != nil && second.0 != nil, "单独起的连得上 \(first.1 ?? "")")
    let running = status(one)!
    check(running.isDetached && status(two)?.pid == running.pid, "只有一个，标着独立")
    check(ProcessTree.coalition(of: running.pid) != ProcessTree.coalition(of: getpid()), "和起它的程序不同组")
    let file = try! String(contentsOfFile: agents + "/\(label).plist", encoding: .utf8)
    check(file.contains("xterm-256color") && !file.contains("SECRET") && !file.contains("RunAtLoad"), "文件里没有多余的环境变量，登录时不运行")
    kill(running.pid, SIGKILL)
    usleep(300_000)
    check(open(one).0 != nil && status(one)?.isDetached == true && status(one)?.pid != running.pid, "崩溃之后能重新拉起来，还是独立的")
    for round in 1...3 {
        let pid = status(one)!.pid
        kill(pid, SIGKILL)
        check(openSuccessor(of: pid, one), "连着崩溃第 \(round) 次，马上重起，仍然独立")
    }
    // 换包：旧的正在退，新的马上来接。
    let old = status(one)!.pid
    kill(old, SIGTERM)
    check(openSuccessor(of: old, two), "旧的退了马上起新的，仍然独立")
    let last = status(one)!.pid
    let problem: String? = wait { done in one.uninstall { done($0) } }
    check(problem == nil && !isAlive(last) && !FileManager.default.fileExists(atPath: agents + "/\(label).plist"), "停下并移除")
}

/// 旧版起的（没登记）还在退：等它，不退回旧的启动方式。
func checkHandOver() {
    let agents = work + "/agents2"
    let old = launcher("swap", agents: "/dev/null/nowhere"), new = launcher("swap", agents: agents)
    check(open(old).0 != nil && status(new)?.isDetached == false, "接着用旧版起的那一个")
    let pid = status(new)!.pid
    kill(pid, SIGTERM)
    check(openSuccessor(of: pid, new), "它退了之后换成独立的")
    let problem: String? = wait { done in new.uninstall { done($0) } }
    check(problem == nil, "停下并移除")
}

// 和辅助程序一样忽略 SIGCHLD：这种进程里 waitpid 拿不到退出码，用错了会把失败当成功。
signal(SIGCHLD, SIG_IGN)
checkTree()
checkFallback()
if CommandLine.arguments.contains("--launchd") {
    checkLaunchd()
    checkHandOver()
}
SWIFT
swiftc -swift-version 5 -o "$work/check" "$work/main.swift" uTermShellAgent/DetachedJob.swift uTermShellAgent/AgentdLauncher.swift uTermKeeper/HolderSpawn.swift uTermKeeper/KeeperWire.swift uTermFiles/*.swift 2>&1 | { grep error: || true; }
"$work/check" "$work" "$label" "$@"
