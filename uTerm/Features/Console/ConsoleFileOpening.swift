import Foundation

/// 控制台里的文件开在 uTerm 里（Markdown，同终端里 ⌘ 点 Markdown 的规矩，`TerminalSession.openTerminalLink`）：
/// Mac 上所在的窗口接了「开在旁边」（本机终端窗口的 Code 标签页，`LocalShellWindowModel.openFile`）时由它开，
/// 别的文件、没有窗口可开时交给系统；手机上整屏看（`MobileConsoleDocumentViewer`）。两端共用。
nonisolated enum ConsoleFileOpening {
    enum Target: Equatable {
        /// 在 uTerm 里开在旁边，绝对路径。
        case inApp(String)
        /// 交给系统（默认 App）。
        case system(URL)
    }

    /// 文件名 / 路径是不是 Markdown（扩展名不分大小写）。手机上 Markdown 附件点开在 uTerm 里整屏看（从 Mac 取来）。
    static func isMarkdown(_ name: String) -> Bool {
        TerminalFilePreviewKind.of(path: name) == .markdown
    }

    static func opensInApp(path: String, available: Bool) -> Bool {
        available && isMarkdown(path)
    }

    /// 附件（存在本机的文件）点开时去哪儿。
    static func target(for url: URL, opensInApp available: Bool) -> Target {
        opensInApp(path: url.path, available: available) ? .inApp(url.path) : .system(url)
    }
}
