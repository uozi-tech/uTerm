import CryptoKit
import Foundation

/// 放到 SSH 主机上的 Tolo 连接器：放在哪、几条命令、怎么认它们的输出（设计见 `docs/tolo-ssh.md`）。
///
/// 写法同 `AgentdHostPackage`：整条包成 `sh -c '…'`，里面不出现单引号和 `!`，登录 shell 是 zsh、fish、csh 都成立。
/// 不拼用户输入；密钥只走标准输入。
nonisolated enum ToloHostPackage {
    /// 主机上的样子。
    struct Installed: Equatable, Sendable {
        /// 能用的架构（`amd64`、`arm64`）；用不了为 nil，原因在 `problem`。
        var architecture: String?
        var problem: Problem?
        /// 装着的版本，例如 `v0.5.75`；没装为 nil。
        var version: String?
        /// 配对过。
        var isPaired = false
        var isRunning = false
    }

    enum Problem: String, Sendable { case system, architecture, libc, home, space }

    /// 传上去的那一份。
    struct Package: Equatable, Sendable {
        var version: String
        var size: Int
        var sha256: String
    }

    /// 包里带着的（tolo 的 `tools/embedded-host/build-hosts.sh`）。
    struct Manifest: Decodable, Equatable, Sendable {
        struct File: Decodable, Equatable, Sendable { var sha256: String; var size: Int }

        var version: String
        /// `amd64`、`arm64`。
        var files: [String: File]

        func package(_ architecture: String) -> Package? {
            files[architecture].map { Package(version: version, size: $0.size, sha256: $0.sha256) }
        }
    }

    /// 包里放它们的地方。
    static let folder = Bundle.main.resourceURL?.appending(path: "tolo/hosts")

    static func manifest(in folder: URL? = folder) -> Manifest? {
        guard let url = folder?.appending(path: "hosts.json"), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }

    /// 解压并核对过的那一份，120 多 MB。
    static func binary(_ architecture: String, manifest: Manifest, in folder: URL? = folder) -> Data? {
        guard let file = manifest.files[architecture], let url = folder?.appending(path: "tolo-connect-linux-\(architecture).lzma"),
              let packed = try? Data(contentsOf: url, options: .mappedIfSafe), let data = try? (packed as NSData).decompressed(using: .lzma) as Data,
              data.count == file.size, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == file.sha256 else { return nil }
        return data
    }

    /// 同 tolo 的约定（它的 `docs/ssh-hosts.md`）。
    static let directory = "$HOME/.tolo-connect"
    static let marker = "tolo-channel"

    /// 只读：系统合不合适、装着哪一份、配对过没有、在不在跑。规则同 tolo 的 `tools/ssh-host/check.sh`。
    static let inspectCommand = script("""
        d="\(directory)"; \(findRunning); p=""; a=""; \
        case "$(uname -s)" in Linux) ;; *) p=system;; esac; \
        case "$(uname -m)" in x86_64|amd64) a=amd64;; aarch64|arm64) a=arm64;; *) p=${p:-architecture};; esac; \
        case "$(getconf GNU_LIBC_VERSION 2>/dev/null)" in "glibc "*) ;; *) p=${p:-libc};; esac; \
        [ -n "$HOME" ] && [ -w "$HOME" ] || p=${p:-home}; \
        f=$(df -Pk "$HOME" 2>/dev/null | awk "NR == 2 { print \\$4 }"); \
        [ -x "$d/tolo-connect" ] || [ "${f:-0}" -ge 400000 ] || p=${p:-space}; \
        echo "tolo-host ${p:-ok} $a"; \
        [ -z "$p" ] && [ -x "$d/tolo-connect" ] && echo "tolo-version $("$d/tolo-connect" --version 2>/dev/null | tail -n 1)"; \
        [ -s "$d/runtime.json" ] && echo tolo-paired; \
        \(isRunning) && echo tolo-running; true
        """)

    static func parseInspection(_ output: String) -> Installed? {
        var found: Installed?
        // 登录 shell 的启动文件可能打印别的。
        for line in output.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ").map(String.init)
            switch words.first {
            case "tolo-host" where words.count >= 2:
                let isUsable = words[1] == "ok" && words.count == 3
                found = Installed(architecture: isUsable ? words[2] : nil, problem: isUsable ? nil : Problem(rawValue: words[1]))
                guard isUsable || found?.problem != nil else { return nil }
            case "tolo-version" where words.count >= 2: found?.version = words.last
            case "tolo-paired": found?.isPaired = true
            case "tolo-running": found?.isRunning = true
            default: break
            }
        }
        return found
    }

    /// 标准输入送 `size` 字节。先放在旁边，核对过、跑得起来才换上；正在跑的那一个映射着旧文件，不受影响。
    static func installCommand(_ package: Package) -> String {
        script("""
            umask 077; d="\(directory)"; t="$d/.upload-$$"; \
            mkdir -p "$d" && chmod 700 "$d" && head -c \(package.size) > "$t" && chmod 700 "$t" || { rm -f "$t"; exit 1; }; \
            s=$( (sha256sum "$t" || shasum -a 256 "$t") 2>/dev/null | cut -d" " -f1); \
            [ "$s" = \(package.sha256) ] || { rm -f "$t"; echo tolo-checksum; exit 1; }; \
            "$t" --version >/dev/null 2>&1 || { rm -f "$t"; echo tolo-cannot-run; exit 1; }; \
            mv -f "$t" "$d/tolo-connect" && echo tolo-installed
            """)
    }

    /// 标准输入送 `Configuration`：里面有令牌，不出现在命令行、环境变量和日志里。
    static let pairCommand = script("""
        umask 077; d="\(directory)"; t="$d/.runtime-$$"; cat > "$t" && [ -s "$t" ] && mv -f "$t" "$d/runtime.json" && echo tolo-paired || { rm -f "$t"; exit 1; }
        """)

    /// 没在跑就起，断了 SSH 也留着。工具的 `PATH` 在登录 shell 的 profile 里，所以经它起。
    static let startCommand = script("""
        umask 077; d="\(directory)"; \(findRunning); [ -s "$d/runtime.json" ] || exit 1; \
        if \(isRunning); then echo tolo-running; exit; fi; \
        export TOLO_DISABLE_GLOBAL_CLI=1 TOLO_DISABLE_AGENT_AUTO_UPDATE=1 TOLO_DISABLE_CLAUDE_HISTORY=1 TOLO_ASK_BEFORE_DOWNLOADS=1; \
        s="setsid"; command -v setsid >/dev/null 2>&1 || s="nohup"; \
        l="-lc"; case "$SHELL" in *csh) l="-c";; esac; \
        $s "${SHELL:-/bin/sh}" $l "exec \\"$d/tolo-connect\\" --worker --config \\"$d/runtime.json\\"" </dev/null >"$d/connector.log" 2>&1 & \
        n=0; while [ $n -lt 20 ]; do sleep 0.25; if \(isRunning); then echo tolo-running; exit; fi; n=$((n+1)); done; tail -n 3 "$d/connector.log"; exit 1
        """)

    /// 从标记的下一个字节开始就是通道的数据。
    static let channelCommand = script("""
        d="\(directory)"; [ -x "$d/tolo-connect" ] || exit 127; echo "\(marker)"; exec "$d/tolo-connect" host-channel "$d/server.sock"
        """)

    /// 请它正常退出：正在做的会记成中断，下次接着原来的会话。
    static let stopCommand = script("""
        d="\(directory)"; \(findRunning); p=$(running); [ -z "$p" ] || kill -TERM $p; \
        n=0; while \(isRunning) && [ $n -lt 40 ]; do sleep 0.25; n=$((n+1)); done; if \(isRunning); then echo tolo-running; exit 1; fi; echo tolo-stopped
        """)

    /// 停下之后再调。`~/tolo` 里可能有用户的文件，只在空的时候删；项目和 Claude 自己的记录不动。
    /// 用户自己在这台主机上装过 tolo（`~/.tolo/connect`）时，和它共用的 `~/.tolo` 与缓存也不动。
    static let removeCommand = script("""
        rm -rf "\(directory)"; [ -e "$HOME/.tolo/connect" ] || rm -rf "$HOME/.cache/tolo" "$HOME/.tolo"; \
        rmdir "$HOME/tolo/.sessions" "$HOME/tolo" "$HOME/.cache" 2>/dev/null; [ -e "\(directory)" ] || echo tolo-removed
        """)

    /// 在跑的那一个：只认完整的配置路径，用户自己装的 tolo 不算。精简的系统没有 `pgrep`，所以看 `/proc`；
    /// 别的系统（在 Mac 上测试时）才用它。脚本自己的命令行里是没展开的 `$d`，不会认成自己。
    private static let findRunning = """
        running() { m="tolo-connect --worker --config $d/runtime.json"; \
        if [ -d /proc/1 ]; then for p in /proc/[0-9]*; do \
        [ -O "$p" ] && { tr "\\0" " " < "$p/cmdline"; } 2>/dev/null | grep -qF -- "$m" && echo "${p#/proc/}"; done; \
        else pgrep -u "$(id -u)" -f "$m"; fi; }
        """
    private static let isRunning = #"[ -n "$(running)" ]"#

    /// 输出里有没有这一行；登录 shell 可能打印别的。
    static func succeeded(_ output: String, _ word: String) -> Bool { output.split(whereSeparator: \.isNewline).contains { $0 == word } }

    private static func script(_ body: String) -> String { "sh -c '" + body + "'" }

    // MARK: 配对

    /// 主机上的 `runtime.json`。网址不会真的去连：都经 `serverSocket`。
    struct Configuration: Codable, Equatable, Sendable {
        var server = "http://localhost"
        var serverSocket = "server.sock"
        var token: String
        var dataDirectory = "~/.tolo-connect/data"
    }

    /// 令牌由两边各自算，不在网络上传。算法同 tolo 的 `tolo-runtime-v1`。
    static func token(setup: String, client: String, device: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data("tolo-runtime-v1\0\(client)\0\(device)".utf8), using: SymmetricKey(data: Data(setup.utf8)))
            .map { String(format: "%02x", $0) }.joined()
    }
}
