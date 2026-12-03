import XCTest
@testable import uTerm

/// 用户报的：Claude Code 在仓库根目录跑，把计划写进了 `.claude/worktrees/<名字>/` 里，回复里的
/// `docs/plans/custody-nodes.md` 是相对那个 worktree 的。⌘ 点按当前目录拼出来的文件不存在，之前什么都不做。
final class TerminalLinkWorktreeTests: XCTestCase {
    private let repo = "/Users/me/Workspace/telemetry"

    private func dir(_ name: String) -> RemoteEntry {
        RemoteEntry(name: name, posixPermissions: 0o040755, size: nil, modifiedAt: nil)
    }

    func test_existing_file_opens_as_is() async {
        let sftp = MockSFTP()
        await sftp.setFile("\(repo)/README.md", data: Data("x".utf8), mtime: .now)
        let found = await TerminalLinkWorktree.locate("\(repo)/README.md", provider: sftp)
        XCTAssertEqual(found, "\(repo)/README.md")
    }

    func test_missing_file_is_found_in_a_claude_worktree() async {
        let sftp = MockSFTP(tree: ["\(repo)/.claude/worktrees": [dir("other"), dir("custody-nodes")]])
        await sftp.setFile("\(repo)/.claude/worktrees/custody-nodes/docs/plans/custody-nodes.md",
                           data: Data("# plan".utf8), mtime: .now)
        let found = await TerminalLinkWorktree.locate("\(repo)/docs/plans/custody-nodes.md", provider: sftp)
        XCTAssertEqual(found, "\(repo)/.claude/worktrees/custody-nodes/docs/plans/custody-nodes.md")
    }

    /// Claude 在子目录里跑（cwd 是 `repo/app`），worktree 在仓库根目录下：往上找。
    func test_worktree_of_an_ancestor_directory() async {
        let sftp = MockSFTP(tree: ["\(repo)/.claude/worktrees": [dir("feat")]])
        await sftp.setFile("\(repo)/.claude/worktrees/feat/app/main.go", data: Data(), mtime: .now)
        let found = await TerminalLinkWorktree.locate("\(repo)/app/main.go", provider: sftp)
        XCTAssertEqual(found, "\(repo)/.claude/worktrees/feat/app/main.go")
    }

    /// 几个 worktree 里都有：取最近改过的（刚写的那一份）。
    func test_several_worktrees_pick_the_newest() async {
        let sftp = MockSFTP(tree: ["\(repo)/.claude/worktrees": [dir("a"), dir("b")]])
        await sftp.setFile("\(repo)/.claude/worktrees/a/plan.md", data: Data(), mtime: .now.addingTimeInterval(-3600))
        await sftp.setFile("\(repo)/.claude/worktrees/b/plan.md", data: Data(), mtime: .now)
        let found = await TerminalLinkWorktree.locate("\(repo)/plan.md", provider: sftp)
        XCTAssertEqual(found, "\(repo)/.claude/worktrees/b/plan.md")
    }

    /// 往上找的是这个文件所在目录及其上层，最近的在前；已经在 worktree 里的路径不往外找。
    func test_splits() {
        let splits = TerminalLinkWorktree.splits("/a/b/c.md").map { "\($0.ancestor)|\($0.rest)" }
        XCTAssertEqual(splits, ["/a/b|c.md", "/a|b/c.md", "/|a/b/c.md"])
        XCTAssertTrue(TerminalLinkWorktree.splits("/r/.claude/worktrees/x/c.md").isEmpty)
    }

    func test_nowhere_returns_nil() async {
        let sftp = MockSFTP(tree: ["\(repo)/.claude/worktrees": [dir("a")]])
        let found = await TerminalLinkWorktree.locate("\(repo)/plan.md", provider: sftp)
        XCTAssertNil(found)
    }
}
