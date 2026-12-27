#!/usr/bin/env bash
# 内嵌的 Tolo 真的起停一遍（uTermShellAgent 的 ToloLauncher）：临时的主目录、数据目录和端口，不碰正式版和用户的数据。
# 测试包在沙盒里起不了这样的进程，所以是个脚本。先跑 scripts/build-tolo.sh。只走没有登记的启动方式，不登记任何东西。
set -euo pipefail

cd "$(dirname "$0")/.."
tolo="$(cd "${UTERM_TOLO:-build/tolo}" && pwd)" # 要查签好名的，指到 App 包里的 Contents/Resources/tolo。
[ -x "$tolo/uterm-tolo" ] || { echo "先跑 scripts/build-tolo.sh" >&2; exit 1; }
work="$(mktemp -d /tmp/uterm-tolo.XXXXXX)" # 数据库 socket 的路径有长度限制，要短。
trap 'pkill -f -- "--data $work/" 2>/dev/null && sleep 3; rm -rf "$work"' EXIT
mkdir "$work/home"
cat > "$work/main.swift" <<'SWIFT'
import Darwin
import Foundation
import os

let work = CommandLine.arguments[1], executable = CommandLine.arguments[2]
let data = work + "/data"
var isClean = false
func check(_ condition: Bool, _ what: String) {
    guard condition else {
        print("FAIL \(what)")
        // 开始前确认过没有别的在跑，留下的都是这次起的。
        if isClean { processes().forEach { kill($0, SIGKILL) } }
        exit(1)
    }
    print("ok   \(what)")
}
func launcher(_ executable: String = executable) -> ToloLauncher {
    ToloLauncher(executable: executable, directory: data, ports: 28390...28399,
                 job: DetachedJob(label: "com.uozi.uterm-tolo-check", app: "com.uozi.uterm-tolo-check", directory: "/dev/null/nowhere"),
                 environment: ["CFFIXED_USER_HOME": work + "/home", "LANG": "en_US.UTF-8"], log: Logger(subsystem: "check", category: "tolo"))
}
func wait<T>(_ start: (@escaping @Sendable (T) -> Void) -> Void) -> T {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var value: T?
    start { value = $0; done.signal() }
    guard done.wait(timeout: .now() + 90) == .success else { check(false, "没有等到答复"); fatalError() }
    return value!
}
func open(_ launcher: ToloLauncher) -> (address: String?, key: String?, problem: String?) { wait { done in launcher.open { done(($0?.address, $0?.key, $1)) } } }
func processes() -> [pid_t] {
    var pids = [pid_t](repeating: 0, count: 8192)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    let folder = (executable as NSString).deletingLastPathComponent
    return pids.prefix(Int(count)).filter { $0 > 1 && ProcessTree.path(of: $0)?.hasPrefix(folder) == true }
}
func answers(_ address: String?, _ key: String?) -> Bool {
    var request = URLRequest(url: URL(string: (address ?? "http://127.0.0.1:1") + "/api/auth/local/ticket")!, timeoutInterval: 5)
    request.httpMethod = "POST"
    request.setValue("Bearer " + (key ?? ""), forHTTPHeaderField: "Authorization")
    return wait { done in URLSession.shared.dataTask(with: request) { _, response, _ in done((response as? HTTPURLResponse)?.statusCode == 200) }.resume() }
}
func isFree(_ lock: String) -> Bool {
    let descriptor = Darwin.open(data + "/" + lock, O_RDWR)
    defer { close(descriptor) }
    return descriptor >= 0 && flock(descriptor, LOCK_EX | LOCK_NB) == 0
}

signal(SIGCHLD, SIG_IGN) // 和辅助程序一样。
let one = launcher(), two = launcher()
check(processes().isEmpty, "开始前没有在跑的")
isClean = true
let first = open(one)
check(answers(first.address, first.key), "起得来，密钥能登录 \(first.problem ?? "")")
check(!isFree("app.lock"), "uTerm 用着的时候锁着")
let running = Set(processes())
let again = open(two)
check(again.address == first.address && again.key == first.key && Set(processes()).isSuperset(of: running), "再接上还是同一个")
func status(_ launcher: ToloLauncher) -> ToloReport { wait { done in launcher.status { done($0) } } }
func stop(_ launcher: ToloLauncher, byUser: Bool = false) -> String? { wait { done in launcher.stop(uninstalls: false, byUser: byUser) { done($0) } } }
let now = status(two)
check(now.pid != nil && !now.isDetached && !now.isOutdated && now.address == first.address && now.key == first.key, "看得到状态")
one.leave(); two.leave(); usleep(200_000)
check(isFree("app.lock"), "不用了就松开")

// 主程序被强制结束：数据库、后端、连接器还留着，再打开时清掉、起新的，端口不变。
for pid in processes() where ProcessTree.path(of: pid)?.hasSuffix("/uterm-tolo") == true { kill(pid, SIGKILL) }
usleep(300_000)
let recovered = open(one)
check(answers(recovered.address, recovered.key), "被强制结束后能恢复 \(recovered.problem ?? "")")
check(recovered.address == first.address && recovered.key != first.key, "地址不变，密钥换了")

let problem = stop(one)
check(problem == nil && processes().isEmpty, "停得干净 \(problem ?? "")")
check(status(one).pid == nil && processes().isEmpty, "没在跑时看状态不会拉起它")
_ = open(one)
let last = stop(launcher())
check(last == nil && processes().isEmpty, "uTerm 重开之后也停得下来")

// 有定时任务时要不要自动拉起。这个文件平时由后台自己写。
check(!status(one).startsByItself, "没有定时任务的不拉起")
FileManager.default.createFile(atPath: data + "/starts-by-itself", contents: nil)
check(status(one).startsByItself, "有定时任务的要拉起")
_ = stop(one, byUser: true)
check(!status(one).startsByItself, "用户停过的不拉起")
_ = open(one)
_ = stop(one)
FileManager.default.createFile(atPath: data + "/starts-by-itself", contents: nil)
check(status(one).startsByItself, "再打开过就恢复，退出时一起结束的不算停过")
let broken = open(launcher("/usr/bin/false"))
check(broken.address == nil && broken.problem?.contains("uterm-tolo.log") == true, "起不来时说明原因，不一直等")
SWIFT
swiftc -swift-version 5 -o "$work/check" "$work/main.swift" uTermShellAgent/DetachedJob.swift uTermShellAgent/AgentdLauncher.swift uTermShellAgent/ToloLauncher.swift uTermShellAgent/ToloReport.swift uTermKeeper/HolderSpawn.swift uTermKeeper/KeeperWire.swift uTermFiles/*.swift 2>&1 | { grep error: || true; }
"$work/check" "$work" "$tolo/uterm-tolo"
