#!/usr/bin/env bash
# 放 Tolo 连接器到 SSH 主机上的那几条命令（`ToloHostPackage`），在真的 shell 里从头到尾跑一遍：看、装、配对、起、停、删。
# 不连任何主机。
#
#   scripts/tolo-ssh-check.sh                                  # 这台 Mac，临时主目录，假的连接器
#   scripts/tolo-ssh-check.sh --docker <容器> <linux 连接器>    # 本机容器里的用户 dev，真的连接器；容器自己先起好
set -euo pipefail

cd "$(dirname "$0")/.."
work="$(mktemp -d /tmp/uterm-tolo-ssh.XXXXXX)"
trap 'pkill -f "$work/" 2>/dev/null || true; rm -rf "$work"' EXIT
cat > "$work/main.swift" <<'SWIFT'
import Foundation

let arguments = CommandLine.arguments, work = arguments[1]
let package = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
let container = arguments.count > 3 ? arguments[3] : nil
func check(_ ok: Bool, _ what: String) {
    print(ok ? "ok   \(what)" : "FAIL \(what)")
    if !ok { exit(1) }
}
/// 和 sshd 一样：把整条命令交给登录 shell。
func run(_ shell: String, _ command: String, input: Data = Data(), home: String) -> String {
    let process = Process(), output = Pipe(), stdin = Pipe()
    if let container {
        (process.executableURL, process.arguments) = (URL(filePath: "/usr/local/bin/docker"), ["exec", "-i", "-u", "dev", "-e", "HOME=/home/dev", container, shell, "-c", command])
        for path in ["/opt/homebrew/bin/docker", NSHomeDirectory() + "/.orbstack/bin/docker"] where FileManager.default.isExecutableFile(atPath: path) { process.executableURL = URL(filePath: path) }
    } else {
        (process.executableURL, process.arguments) = (URL(filePath: shell), ["-c", command])
        process.environment = ["HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": shell, "USER": NSUserName()]
    }
    (process.standardOutput, process.standardError, process.standardInput) = (output, FileHandle.nullDevice, stdin)
    try! process.run()
    let writer = stdin.fileHandleForWriting
    DispatchQueue.global().async { try? writer.write(contentsOf: input); try? writer.close() }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

signal(SIGPIPE, SIG_IGN)
let sha = AgentdHostPackage.sha256(package)
let shells = container == nil ? ["/bin/sh", "/bin/bash", "/bin/zsh", "/bin/dash", "/bin/tcsh"] : ["/bin/bash"]
for shell in shells {
    let home = work + "/home" + shell.replacingOccurrences(of: "/", with: "-")
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    func go(_ command: String, _ input: Data = Data()) -> String { run(shell, command, input: input, home: home) }
    func ok(_ output: String, _ word: String) -> Bool { ToloHostPackage.succeeded(output, word) }
    func look() -> ToloHostPackage.Installed? { ToloHostPackage.parseInspection(go(ToloHostPackage.inspectCommand)) }

    let first = look()
    check(container == nil ? first?.problem == .system : first == .init(architecture: "arm64"), "\(shell)：看得懂（\(String(describing: first?.problem))）")
    check(!ok(go(ToloHostPackage.startCommand), "tolo-running"), "没装就起不来")
    check(ok(go(ToloHostPackage.installCommand(.init(version: "v", size: package.count, sha256: String(repeating: "0", count: 64))), package), "tolo-checksum"), "校验和不对不装")
    check(!ok(go(ToloHostPackage.installCommand(.init(version: "v", size: package.count, sha256: sha)), package.dropLast(10)), "tolo-installed"), "没传完不装")
    check(ok(go(ToloHostPackage.installCommand(.init(version: "v", size: package.count, sha256: sha)), package), "tolo-installed"), "装上")
    let configuration = try JSONEncoder().encode(ToloHostPackage.Configuration(token: String(repeating: "a", count: 64)))
    check(ok(go(ToloHostPackage.pairCommand, configuration), "tolo-paired"), "写配置")
    check(!ok(go(ToloHostPackage.pairCommand), "tolo-paired"), "空的配置不写")
    let paired = look()
    check(paired?.isPaired == true && paired?.isRunning == false, "配对过，没在跑")
    check(ok(go(ToloHostPackage.startCommand), "tolo-running"), "起得来")
    check(ok(go(ToloHostPackage.startCommand), "tolo-running"), "再起一次还是它")
    check(look()?.isRunning == true, "看得出在跑")
    if container == nil {
        try FileManager.default.createDirectory(atPath: home + "/.tolo/connect", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/tolo/mine", withIntermediateDirectories: true)
        let mode = try FileManager.default.attributesOfItem(atPath: home + "/.tolo-connect/runtime.json")[.posixPermissions] as? Int
        check(mode == 0o600, "配置只有自己能读")
        check(go(ToloHostPackage.channelCommand).hasSuffix("tolo-channel\nCHANNEL"), "通道从标记之后开始")
        let count = try String(contentsOfFile: home + "/.tolo-connect/starts", encoding: .utf8).split(separator: "\n").count
        check(count == 1, "只起了一个")
    } else {
        check(look()?.version?.hasPrefix("v") == true, "认得版本 \(look()?.version ?? "")")
    }
    check(ok(go(ToloHostPackage.stopCommand), "tolo-stopped"), "停得下来")
    check(look()?.isRunning == false, "停了")
    check(ok(go(ToloHostPackage.removeCommand), "tolo-removed") && look()?.isPaired == false && look()?.version == nil, "删干净")
    if container == nil {
        check(FileManager.default.fileExists(atPath: home + "/.tolo/connect") && FileManager.default.fileExists(atPath: home + "/tolo/mine"), "用户自己装的 tolo 和文件还在")
    }
}
SWIFT
cat > "$work/tolo-connect" <<'SH'
#!/bin/sh
case "$1" in
--version) echo "tolo-connect v0.0.1" ;;
--worker) echo start >> "$HOME/.tolo-connect/starts"; trap 'exit 0' TERM; while :; do sleep 0.1; done ;;
host-channel) printf CHANNEL ;;
esac
SH
swiftc -swift-version 5 -o "$work/check" "$work/main.swift" uTerm/Features/Tolo/SSH/ToloHostPackage.swift uTerm/Features/AgentSession/SSH/AgentdHostPackage.swift 2>&1 | { grep error: || true; }
if [ "${1:-}" = --docker ]; then "$work/check" "$work" "$3" "$2"; else "$work/check" "$work" "$work/tolo-connect"; fi
