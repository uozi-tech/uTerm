import CryptoKit
import Foundation

/// 放到 SSH 主机上的 `agentd`：包里带着哪些、放在哪、几条命令（设计见 `docs/agent-ssh.md`）。
///
/// 命令同 `HostHolder` 的写法：exec 走的是用户的登录 shell，可能是 fish / csh，所以一律包成 `sh -c '…'`，
/// 脚本里不出现单引号和 `!`。
nonisolated enum AgentdHostPackage {
    /// `scripts/build-agentd.sh` 写的 `agentd.json`。
    struct Manifest: Decodable, Equatable, Sendable {
        struct File: Decodable, Equatable, Sendable {
            var sha256: String
            var size: Int
        }

        /// 只增不减的版本号，和 `ready` 里报的是同一个。
        var build: Int
        /// `linux-amd64`、`linux-arm64`、`darwin-amd64`、`darwin-arm64`。
        var files: [String: File]
    }

    /// 主机上那一份。
    struct Installed: Equatable, Sendable {
        var system: String
        /// 装着的最新一份；没装为 0。
        var build: Int
        /// 退出登录后留得下：yes / no / unknown。没装、跑不起来为 nil。
        var survivesLogout: String?
    }

    private static let directory = #"$HOME/.local/share/uterm/agentd"#

    static func manifest(in bundle: Bundle = .main) -> Manifest? {
        guard let url = bundle.url(forResource: "agentd", withExtension: "json", subdirectory: "agentd"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }

    /// `uname -sm` 对应的那一份的名字；不支持的系统为 nil。
    static func platform(forUname uname: String) -> String? {
        let words = uname.split(whereSeparator: \.isWhitespace)
        guard words.count >= 2, words[0] == "Linux" || words[0] == "Darwin" else { return nil }
        let system = words[0].lowercased()
        switch words[1] {
        case "x86_64", "amd64": return system + "-amd64"
        case "aarch64", "arm64": return system + "-arm64"
        default: return nil
        }
    }

    /// 包里的那一份，解压并核对过。
    static func binary(_ platform: String, manifest: Manifest, in bundle: Bundle = .main) -> Data? {
        guard let file = manifest.files[platform],
              let url = bundle.url(forResource: "uterm-agentd-" + platform, withExtension: "lzma", subdirectory: "agentd"),
              let packed = try? Data(contentsOf: url), let data = try? (packed as NSData).decompressed(using: .lzma) as Data,
              data.count == file.size, sha256(data) == file.sha256 else { return nil }
        return data
    }

    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    // MARK: 命令

    /// 找装着的最新一份：`$v` 是版本（没有为 0），`$p` 是路径。别的设备上的 uTerm 可能装了更新的。
    private static let findNewest = """
        d="\(directory)/bin"; v=0; p=""; \
        for f in "$d"/uterm-agentd-*; do n=$(echo "${f##*-}" | tr -cd 0-9); \
        if [ -n "$n" ] && [ "$f" = "$d/uterm-agentd-$n" ] && [ -x "$f" ] && [ "$n" -gt "$v" ]; then v="$n"; p="$f"; fi; done
        """

    /// 只读：系统、装着哪一份、能不能留下。
    static let inspectCommand = script(#"\#(findNewest); uname -sm; echo "agentd-build $v"; [ -z "$p" ] || "$p" probe; true"#)

    static func parseInspection(_ output: String) -> Installed? {
        var installed = Installed(system: "", build: 0)
        var found = false
        // 登录 shell 的启动文件可能打印别的。
        for line in output.split(whereSeparator: \.isNewline).map(String.init) {
            if line.hasPrefix("agentd-build "), let build = Int(line.dropFirst(13)) {
                installed.build = build
                found = true
            } else if !found {
                installed.system = line
            } else if let probe = parseProbe(line) {
                installed.survivesLogout = probe.survivesLogout
            }
        }
        return found ? installed : nil
    }

    struct Probe: Decodable, Equatable, Sendable {
        var agentd: Int
        var sha256: String
        var survivesLogout: String
    }

    static func parseProbe(_ output: String) -> Probe? {
        output.split(whereSeparator: \.isNewline).lazy.compactMap { line in
            line.hasPrefix("{") ? try? JSONDecoder().decode(Probe.self, from: Data(line.utf8)) : nil
        }.first
    }

    /// 标准输入送 `size` 字节。先放在旁边，核对过、跑得起来才换上；目录和文件只有自己能进。
    static func installCommand(build: Int, size: Int, sha256: String) -> String {
        script("""
            umask 077; r="\(directory)"; d="$r/bin"; p="$d/uterm-agentd-\(build)"; t="$d/.upload-$$"; \
            mkdir -p "$d" && chmod 700 "$r" "$d" && head -c \(size) > "$t" && chmod 700 "$t" || { rm -f "$t"; exit 1; }; \
            s=$( (sha256sum "$t" || shasum -a 256 "$t") 2>/dev/null | cut -d" " -f1); \
            case "$s" in ""|\(sha256)) ;; *) rm -f "$t"; echo checksum; exit 1;; esac; \
            o=$("$t" probe); case "$o" in *\(sha256)*) mv -f "$t" "$p"; echo "$o";; *) rm -f "$t"; exit 1;; esac
            """)
    }

    /// 接到常驻的那一个上，没有就起。
    static let attachCommand = script("""
        \(findNewest); r="\(directory)/run"; [ -n "$p" ] || exit 127; \
        exec "$p" attach --socket "$r/agentd.sock" --data "\(directory)/data" --idle-exit 10m
        """)

    /// 用户拒绝了：删掉程序。会话和任务的记录是用户的，不动；正跑着的那一个空闲后自己退出。
    static let uninstallCommand = script(#"rm -f "\#(directory)/bin"/uterm-agentd-*; rmdir "\#(directory)/bin" 2>/dev/null; true"#)

    private static func script(_ body: String) -> String { "sh -c '" + body + "'" }
}
