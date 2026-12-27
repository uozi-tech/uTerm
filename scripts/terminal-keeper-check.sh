#!/usr/bin/env bash
# 终端管家（uTermKeeper）真的跑一遍：起终端、崩溃、换新、新旧协议、冒充、数量多、停止全部、退回原来的方式。
# 独立的目录、签名标识和任务名；任务文件放在临时目录，不进「登录项与扩展」，跑完注销。不碰正式版的终端。
# 要一份编好的 uterm-holder.app 和一个团队的签名证书（进程间按团队核对，临时签名过不了）：
#
#   scripts/terminal-keeper-check.sh <uTerm.app> [证书名]
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:?用法：scripts/terminal-keeper-check.sh <uTerm.app> [证书名]}"
identity="${2:-Apple Development}"
base="com.uozi.uterm-keeper-check"
work="$(mktemp -d /tmp/uterm-keeper.XXXXXX)" # socket 的路径有长度限制，要短。
label="$base.$$"
cleanup() {
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  pkill -KILL -f "^$work/" 2>/dev/null || true
  rm -rf "/tmp/${work#/tmp/}"
}
trap cleanup EXIT

cat > "$work/info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>$base</string><key>UTermBundleIDBase</key><string>$base</string></dict></plist>
PLIST
sign() { codesign --force --options runtime --timestamp=none --sign "$identity" --identifier "$1" "$2" 2>/dev/null; }
compile() { # 输出 源码…
  local out="$1"; shift
  swiftc -swift-version 6 -default-isolation nonisolated -o "$out" -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$work/info.plist" "$@" 2>&1 | { grep error: || true; }
}
# 协议新一版的管家和客户端：只把版本号加一。
sed 's/static let version = 1$/static let version = 2/' uTermKeeper/KeeperWire.swift > "$work/KeeperWire.swift"
grep -q 'version = 2' "$work/KeeperWire.swift"
helpers() { # 目录 管家
  mkdir -p "$1"
  cp "$2" "$1/uterm-keeper"
  /usr/bin/ditto "$app/Contents/Helpers/uterm-holder.app" "$1/uterm-holder.app"
  /usr/bin/plutil -replace UTermBundleIDBase -string "$base" "$1/uterm-holder.app/Contents/Info.plist"
  sign "$base.holder" "$1/uterm-holder.app"
  # 顶替 `uterm-ssh`：往控制通道写一句，就知道通道传到了。
  printf '#!/bin/bash\neval "echo hello >&$UTERM_SSH_CONTROL_FD"\nexec sleep 300\n' > "$1/uterm-ssh"
  chmod +x "$1/uterm-ssh"
}
keeper=(uTermKeeper/main.swift uTermKeeper/KeeperServer.swift uTermKeeper/HolderSpawn.swift uTermHolder/CodeSigningTeam.swift)
compile "$work/keeper1" uTermKeeper/KeeperWire.swift "${keeper[@]}"
compile "$work/keeper2" "$work/KeeperWire.swift" "${keeper[@]}"
sign "$base.terminals" "$work/keeper1"; sign "$base.terminals" "$work/keeper2"
helpers "$work/App" "$work/keeper1"; helpers "$work/same" "$work/keeper1"; helpers "$work/newer" "$work/keeper2"; helpers "$work/forged" "$work/keeper1"
codesign --force --sign - --identifier "$base.terminals" "$work/forged/uterm-keeper" 2>/dev/null

mkdir "$work/client"
cat > "$work/client/main.swift" <<'SWIFT'
import Darwin
import Foundation
import os

let work = CommandLine.arguments[1], label = CommandLine.arguments[2], role = CommandLine.arguments[3]
let directory = work + "/s", app = work + "/App", agents = work + "/agents"
func check(_ condition: Bool, _ what: String) {
    guard condition else { print("FAIL \(what)"); exit(1) }
    print("ok   \(what)")
}
func connect(_ name: String) -> FileHandle? {
    guard chdir(directory) == 0 else { return nil }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(name.utf8) + [0]) }
    let ok = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard ok == 0 else { close(fd); return nil }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}
func client(agents: String = agents, idle: Int = 600) -> TerminalKeeper {
    TerminalKeeper(executable: app + "/uterm-keeper", directory: directory, job: DetachedJob(label: label, app: "com.uozi.uterm-keeper-check", directory: agents), idleSeconds: idle,
                   log: Logger(subsystem: "check", category: "keeper")) { connect(KeeperProtocol.socketName) }
}
func request(_ name: String, executable: String = HolderSpawn.loginShell(), arguments: [String] = ["-sh"], control: Int32? = nil, owns: Bool = false) -> KeeperRequest.Spawn {
    .init(arguments: [directory, name + ".sock", "80", "24", "/tmp", executable] + arguments, environment: ["HOME=/var/empty", "PATH=/usr/bin:/bin", "TERM=xterm", "UTERM_SSH_CONTROL_FD=\(control ?? 0)"],
          logPath: directory + "/holder.log", ownsResponsibility: owns, controlFD: control)
}
func start(_ keeper: TerminalKeeper, _ name: String, owns: Bool = false) -> pid_t? {
    guard case .started(let pid) = keeper.spawn(request(name, owns: owns), control: nil) else { return nil }
    for _ in 0..<400 { if let handle = connect(name + ".sock") { try? handle.close(); return pid }; usleep(5_000) }
    return nil
}
func isAlive(_ pid: pid_t) -> Bool { ProcessTree.path(of: pid) != nil }
func responsible(_ pid: pid_t) -> pid_t {
    typealias Ask = @convention(c) (pid_t) -> pid_t
    return unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid"), to: Ask.self)(pid)
}
func swap(_ next: String) {
    let old = app + "-\(UUID().uuidString.prefix(4))"
    rename(app, old)
    rename(work + "/" + next, app)
}
/// 和 App 一样：叫这个终端结束。
func terminate(_ name: String) {
    guard let handle = connect(name + ".sock") else { return }
    handle.write(Data(HolderFrame(.terminate).encoded()))
    usleep(20_000)
}
signal(SIGPIPE, SIG_IGN)
try! FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

// 别的角色：由主流程另起一个进程来扮。
switch role {
case "impostor": // 别的程序，照着协议说话。
    guard let handle = connect(KeeperProtocol.socketName) else { exit(3) }
    try? KeeperWire.send(KeeperRequest(keeper: app + "/uterm-keeper", spawn: request("stolen")), over: handle.fileDescriptor)
    exit((try? KeeperWire.receive(KeeperReply.self, over: handle.fileDescriptor)) == nil ? 0 : 4)
case "fake": // 占着 socket 冒充管家，看能不能骗到环境变量。
    chdir(directory)
    unlink(KeeperProtocol.socketName)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(KeeperProtocol.socketName.utf8) + [0]) }
    _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    listen(fd, 4)
    print("listening"); fflush(stdout)
    let peer = accept(fd, nil, nil)
    exit((try? KeeperWire.receive(KeeperRequest.self, over: peer)) == nil ? 0 : 4)
case "one": // 新一版的客户端起一个终端。
    guard let pid = start(client(), CommandLine.arguments[4]) else { exit(5) }
    print(pid)
    exit(0)
case "die": // 起完就被强制结束，像 App 崩溃。
    guard let pid = start(client(), "orphan") else { exit(5) }
    print(pid); fflush(stdout)
    kill(getpid(), SIGKILL)
default: break
}
func run(_ program: String, _ arguments: [String]) -> (status: Int32, output: String) {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(filePath: work + "/client/" + program)
    process.arguments = [work, label] + arguments
    process.standardOutput = pipe
    try! process.run()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return (process.terminationStatus, output.trimmingCharacters(in: .whitespacesAndNewlines))
}

// 登记不成：很快说用不了，由调用方照原来的方式起。
let broken = client(agents: "/dev/null/nowhere"), before = Date()
check(broken.spawn(request("none"), control: nil) == .unavailable && Date().timeIntervalSince(before) < 2, "登记不成时很快退回原来的方式")
let again = Date()
check(broken.spawn(request("none"), control: nil) == .unavailable && Date().timeIntervalSince(again) < 0.05, "之后一分钟不再每次都等")

// 起终端。
let keeper = client()
check(keeper.status == nil, "看状态不会拉起它")
let cold = Date(), first = start(keeper, "a")!, coldTime = Date().timeIntervalSince(cold)
let boss = keeper.status!.pid, group = ProcessTree.coalition(of: boss)
check(ProcessTree.coalition(of: first) == group && group != ProcessTree.coalition(of: getpid()), "起出来的和管家一组，和叫它的程序不同组（第一个用了 \(Int(coldTime * 1000)) 毫秒）")
let second = start(keeper, "b", owns: true)!
check(responsible(first) == boss && responsible(second) == second, "默认的权限算管家的，「自己负责」的算自己的")
check(keeper.status?.terminals == 2, "数得出有几个")
let file = try! String(contentsOfFile: agents + "/\(label).plist", encoding: .utf8)
check(!file.contains("RunAtLoad") && !file.contains("HOME"), "登录时不运行，文件里没有环境变量")

// SSH 终端的控制通道。
var pair: [Int32] = [-1, -1]
socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
guard case .started(let ssh) = keeper.spawn(request("ssh", executable: app + "/uterm-ssh", arguments: ["uterm-ssh"], control: 3, owns: true), control: pair[1]) else { check(false, "起不了 SSH 终端"); exit(1) }
close(pair[1])
var said = [UInt8](repeating: 0, count: 16)
let count = read(pair[0], &said, 16)
check(count > 0 && String(decoding: said[..<count], as: UTF8.self).hasPrefix("hello"), "SSH 终端的控制通道传到了")
kill(ssh, SIGKILL)
var rest = [UInt8](repeating: 0, count: 16)
_ = fcntl(pair[0], F_SETFL, O_NONBLOCK)

// 借它的权限。
check(run("impostor", ["impostor"]).status == 0 && connect("stolen.sock") == nil, "别的程序叫不动它")
check(keeper.spawn(request("ls", executable: "/bin/ls"), control: nil) == .unavailable && connect("ls.sock") == nil, "自己人也只能起登录 shell 和 uterm-ssh")

// 崩溃、退出、注销。
let fresh = client()
kill(boss, SIGKILL)
usleep(200_000)
check(isAlive(first) && isAlive(second), "管家崩溃，终端还在")
let third = start(fresh, "c")!
let boss2 = fresh.status!.pid
check(boss2 != boss && ProcessTree.coalition(of: third) == group, "再开终端时它重新起来，还在同一组")
let orphan = pid_t(run("client", ["die"]).output)!
check(isAlive(orphan) && ProcessTree.coalition(of: orphan) == group, "叫它的程序被强制结束，终端还在")

// App 换版本。
let running = fresh.status!.pid
swap("same")
let fourth = start(fresh, "d")!
check(fresh.status?.pid == running && [first, second, third, orphan].allSatisfy(isAlive), "App 更新，管家原地换新，终端都没断")
check(ProcessTree.path(of: running)?.hasSuffix("/App/uterm-keeper") == true && ProcessTree.path(of: fourth)?.contains("/App/uterm-holder.app") == true, "换完用的是新的一份")
check(responsible(third) == running, "默认终端的权限仍算管家的")
swap("newer")
let fifth = pid_t(run("newer", ["one", "e"]).output)
check(fifth.map(isAlive) == true && fresh.status?.pid == running && [first, second, third, fourth, orphan].allSatisfy(isAlive), "协议也更新了，照样原地换新")
let sixth = start(fresh, "f")
check(sixth.map(isAlive) == true && fresh.status?.pid == running, "旧版的 App 还能用新的管家，不换回去")
swap("forged")
check(run("newer", ["one", "forged"]).status == 5 && connect("forged.sock") == nil, "换上来的不是同团队签的：不换过去，退回原来的方式")
check(isAlive(running) && [first, second, third, fourth, orphan].allSatisfy(isAlive), "旧的管家和终端照常")

// 停止全部，不留孤儿。
for name in ["a", "b", "c", "d", "e", "f", "orphan"] { terminate(name) }
usleep(1_500_000)
check(![first, second, third, fourth, fifth!, sixth!, orphan].contains(where: isAlive), "全部结束，没有留下 holder")
let left = ProcessTree.members(of: group!).filter { $0 != running }
check(left.isEmpty, "这一组里只剩管家自己 \(left)")
kill(running, SIGTERM)
usleep(300_000)

// 数量多；没有终端后自己退出。
swap(try! FileManager.default.contentsOfDirectory(atPath: work).first { $0.hasPrefix("App-") && FileManager.default.contentsEqual(atPath: work + "/\($0)/uterm-keeper", andPath: work + "/keeper1") }!)
let busy = client(idle: 2), many = Date()
let pids = (0..<60).compactMap { start(busy, "m\($0)") }
check(pids.count == 60 && busy.status?.terminals == 60, "一次开 60 个，每个平均 \(Int(Date().timeIntervalSince(many) * 1000 / 60)) 毫秒，只有一个管家")
let owner = busy.status!.pid
sleep(3)
check(isAlive(owner), "有终端在就不退")
for index in 0..<60 { terminate("m\(index)") }
usleep(4_500_000)
check(!pids.contains(where: isAlive) && !isAlive(owner), "都结束了，它自己也退出")

// 冒充管家。
let fake = Process(), fakeOutput = Pipe()
fake.executableURL = URL(filePath: work + "/client/impostor")
fake.arguments = [work, label, "fake"]
fake.standardOutput = fakeOutput
try! fake.run()
_ = fakeOutput.fileHandleForReading.availableData
check(client().spawn(request("fake"), control: nil) == .unavailable, "认得出冒充的管家，退回原来的方式")
fake.waitUntilExit()
check(fake.terminationStatus == 0, "没有把环境变量交给它")
SWIFT
shared=(uTermKeeper/HolderSpawn.swift uTermHolder/CodeSigningTeam.swift uTermHolder/HolderWire.swift uTermShellAgent/DetachedJob.swift uTermShellAgent/TerminalKeeper.swift uTermFiles/*.swift)
build() { swiftc -swift-version 5 -o "$work/client/$1" -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$work/info.plist" "$work/client/main.swift" "$2" "${shared[@]}" 2>&1 | { grep error: || true; }; }
build client uTermKeeper/KeeperWire.swift
build newer "$work/KeeperWire.swift"
cp "$work/client/client" "$work/client/impostor"
sign "$base.ShellAgent" "$work/client/client"; sign "$base.ShellAgent" "$work/client/newer"; sign "$base.other" "$work/client/impostor"
"$work/client/client" "$work" "$label" main
