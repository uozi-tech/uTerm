import Foundation

/// ⌘ 点的路径找不到时，到 Claude Code 的 worktree 里找（两端共用）。
///
/// Claude Code 在仓库根目录跑，却常在 `.claude/worktrees/<名字>/` 里干活，回复里写的相对路径是相对那个 worktree 的：
/// 按终端的当前目录拼出来的文件不存在。这时沿着路径往上，看每一级目录下的 `.claude/worktrees/*/` 里有没有同一个
/// 相对路径；有几份取最近改过的那份（刚写的）。只在原路径打不开时才找。
nonisolated enum TerminalLinkWorktree {
    static let directory = ".claude/worktrees"
    /// 最多往上找几级（每一级是一次列目录，SSH 上是一个来回）。
    static let maxLevels = 8

    /// `path` 能打开就是它；否则在上层目录的 worktree 里找。都没有是 nil。
    static func locate(_ path: String, provider: any SFTPProviding) async -> String? {
        if let stat = try? await provider.stat(path), TerminalLinkTarget.isOpenableFile(stat) { return path }
        for (ancestor, rest) in splits(path) {
            let root = ancestor == "/" ? "/\(directory)" : "\(ancestor)/\(directory)"
            guard let entries = try? await provider.list(path: root) else { continue }
            var best: (path: String, mtime: Date)?
            for entry in entries where entry.isDirectory || entry.isSymlink {
                let candidate = "\(root)/\(entry.name)/\(rest)"
                guard let stat = try? await provider.stat(candidate), TerminalLinkTarget.isOpenableFile(stat) else { continue }
                if best.map({ stat.mtime > $0.mtime }) ?? true { best = (candidate, stat.mtime) }
            }
            if let best { return best.path }
        }
        return nil
    }

    /// 上层目录与它下面剩下的相对路径，从近到远。已经在某个 worktree 里的路径不再往它外面找。
    static func splits(_ path: String) -> [(ancestor: String, rest: String)] {
        let parts = path.split(separator: "/").map(String.init)
        guard path.hasPrefix("/"), parts.count >= 2, !path.contains("/\(directory)/") else { return [] }
        return (max(0, parts.count - maxLevels)..<parts.count).reversed().map { cut in
            ("/" + parts[..<cut].joined(separator: "/"), parts[cut...].joined(separator: "/"))
        }
    }
}
