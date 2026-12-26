#!/usr/bin/env bash
# macOS 主机：把 App 往主机上发的那几条命令（AgentdHostPackage）在这台 Mac 上真的跑一遍。主目录是临时的，不经 SSH、
# 不开「远程登录」、不碰用户的登录。测试包在沙盒里起不了这样的进程，所以是个脚本。
#
#   scripts/build-agentd.sh --source <agent-core 源码目录>
#   scripts/agentd-mac-host-check.sh
set -euo pipefail

cd "$(dirname "$0")/.."
host="build/agentd/host"
[ -f "$host/agentd.json" ] || { echo "先跑 scripts/build-agentd.sh --source" >&2; exit 1; }
work="$(mktemp -d /tmp/uterm-mac.XXXXXX)" # socket 的路径有长度限制，要短。
trap 'pkill -f "^$work/" 2>/dev/null || true; rm -rf "$work"' EXIT
cat > "$work/main.swift" <<'SWIFT'
import Foundation

let arguments = CommandLine.arguments
let manifest = try JSONDecoder().decode(AgentdHostPackage.Manifest.self, from: Data(contentsOf: URL(filePath: arguments[1] + "/agentd.json")))
let work = arguments[2]

/// 和 sshd 的 exec 通道一样：登录 shell 的 `-c`。
func start(_ shell: String, _ home: String, _ command: String) throws -> (process: Process, input: FileHandle, output: FileHandle) {
    let process = Process(), input = Pipe(), output = Pipe()
    process.executableURL = URL(filePath: shell)
    process.arguments = ["-c", command]
    process.environment = ["HOME": home, "SHELL": shell, "PATH": "/usr/bin:/bin", "SSH_CONNECTION": "192.0.2.1 1 192.0.2.2 22"]
    process.currentDirectoryURL = URL(filePath: home)
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    return (process, input.fileHandleForWriting, output.fileHandleForReading)
}

func run(_ shell: String, _ home: String, _ command: String, _ data: Data = Data()) throws -> String {
    let (process, input, output) = try start(shell, home, command)
    try input.write(contentsOf: data)
    try input.close()
    let text = try output.readToEnd() ?? Data()
    process.waitUntilExit()
    return String(decoding: text, as: UTF8.self)
}

func check(_ condition: Bool, _ what: String) {
    guard condition else { print("FAIL \(what)"); exit(1) }
    print("ok   \(what)")
}

for shell in arguments.dropFirst(3) {
    let name = URL(filePath: shell).lastPathComponent, home = work + "/" + name
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let before = AgentdHostPackage.parseInspection(try run(shell, home, AgentdHostPackage.inspectCommand))
    check(before?.build == 0, "\(name): 还没装")
    guard let platform = AgentdHostPackage.platform(forUname: before?.system ?? ""), let file = manifest.files[platform] else {
        check(false, "\(name): \(before?.system ?? "") 有对应的程序")
        exit(1)
    }
    let packed = try Data(contentsOf: URL(filePath: arguments[1] + "/uterm-agentd-\(platform).lzma"))
    let binary = try (packed as NSData).decompressed(using: .lzma) as Data
    check(AgentdHostPackage.sha256(binary) == file.sha256, "\(name): \(platform) 的 SHA-256")
    let probe = AgentdHostPackage.parseProbe(try run(shell, home, AgentdHostPackage.installCommand(build: manifest.build, size: binary.count, sha256: file.sha256), binary))
    check(probe?.agentd == manifest.build && probe?.survivesLogout != "no", "\(name): 装上、跑得起来")
    let damaged = try run(shell, home, AgentdHostPackage.installCommand(build: 999, size: 3, sha256: file.sha256), Data([1, 2, 3]))
    check(damaged.contains("checksum"), "\(name): 传坏了不装")
    for round in ["起一个", "接回同一个"] {
        let (process, input, output) = try start(shell, home, AgentdHostPackage.attachCommand)
        let ready = String(decoding: output.availableData, as: UTF8.self)
        check(ready.contains(#""type":"ready""#), "\(name): \(round)")
        try input.close()
        process.waitUntilExit()
    }
    let residents = try run(shell, home, "sh -c 'pgrep -f \"^$HOME/.local/share/uterm/agentd/bin/.*--socket\" | wc -l'")
    check(residents.trimmingCharacters(in: .whitespacesAndNewlines) == "1", "\(name): 通道断了它还在，只有一个")
    let modes = try run(shell, home, "sh -c 'cd ~/.local/share/uterm/agentd && stat -f %Lp . bin run run/agentd.sock'")
    check(modes.split(whereSeparator: \.isNewline) == ["700", "700", "700", "600"], "\(name): 只有自己能进")
    _ = try run(shell, home, AgentdHostPackage.uninstallCommand)
    check(AgentdHostPackage.parseInspection(try run(shell, home, AgentdHostPackage.inspectCommand))?.build == 0, "\(name): 拒绝后删得掉")
}
SWIFT
swiftc -o "$work/check" uTerm/Features/AgentSession/SSH/AgentdHostPackage.swift "$work/main.swift"
"$work/check" "$host" "$work" /bin/zsh /bin/bash /bin/tcsh
