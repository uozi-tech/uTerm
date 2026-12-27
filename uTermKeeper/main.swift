import Dispatch
import Darwin

// uterm-keeper：终端管家，见 `KeeperServer`。用法：uterm-keeper <目录> [空闲多少秒退出]
// 自己的路径用 launchd 给的 argv[0]，不用 `proc_pidpath`：App 换新时旧文件可能被挪走，要找的是现在这个位置上的。
let arguments = CommandLine.arguments
guard arguments.count >= 2, arguments[0].hasPrefix("/") else {
    fputs("usage: /path/to/uterm-keeper <dir> [idle seconds]\n", stderr)
    exit(64)
}
let keeper = KeeperServer(program: arguments[0], directory: arguments[1], idleSeconds: arguments.count > 2 ? Double(arguments[2]) ?? 600 : 600)
keeper.start()
dispatchMain()
