#if DEBUG
import AppKit

/// 打包签名后的这份 App 自己开两个本机终端：`uTerm --check-terminal`（scripts/tolo-native-check.sh 一起跑）。
/// 一个照这份包平时的方式，一个经终端管家（缺省关着，见 `TerminalKeeperPreference`；`keeper-` 开头的命名空间：临时任务，不进「登录项与扩展」）。
/// 都是新的会话，用完就关，不碰已经开着的终端。只看终端本身，不看窗口。
@MainActor
enum TerminalSelfCheck {
    static let isAsked = ProcessInfo.processInfo.arguments.contains("--check-terminal")

    static func check() async {
        await check("平时的方式", namespace: LocalShellNamespace.current)
        await check("经终端管家", namespace: "keeper-check")
        exit(0)
    }

    private static func check(_ name: String, namespace: String) async {
        let backend = LocalShellBackend(client: LocalShellService.shared.client, namespace: namespace, directory: "/tmp", columns: 80, rows: 24)
        let session = TerminalSession()
        await session.connect(using: backend)
        await wait("\(name)：终端开了") { session.connectionState == .connected }
        guard session.connectionState == .connected else { return print("没有开：\(session.connectionState)") }
        _ = await TrackedRunInjectionGate.waitForLineEditor(shadow: session.shadow) { session.connectionState == .connected }
        try? await session.injectInput("echo check-$((6*7)) in $PWD", appendEnter: true)
        await wait("\(name)：打命令有输出") { session.shadow.viewportText().contains("check-42 in") }
        let shell = await backend.pid ?? 0
        await backend.close()
        await wait("\(name)：关掉就结束") { shell > 0 && kill(shell, 0) != 0 }
    }

    private static func wait(_ what: String, until done: () -> Bool) async {
        for _ in 0..<150 where !done() { try? await Task.sleep(for: .milliseconds(100)) }
        print(done() ? "ok   \(what)" : "FAIL \(what)")
    }
}
#endif
