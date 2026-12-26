import XCTest
@testable import uTerm

/// 会话是不是正在别处用着：命令的样子、怎么看它的输出。命令在真的系统上跑见 `scripts/agent-session-use-check.sh`。
final class AgentSessionUseTests: XCTestCase {
    private let id = "0b0e5f3a-1c2d-4e5f-8a9b-0c1d2e3f4a5b", other = "1c0e5f3a-1c2d-4e5f-8a9b-0c1d2e3f4a5b"

    private func use(_ lines: [String], _ tool: AgentHistoryTool = .codex, in directory: String? = "/srv/shop") -> AgentSessionUse {
        AgentSessionUseProbe.use(of: .init(tool: tool, sessionID: id.uppercased(), directory: directory),
                                 in: (["Welcome to host | enjoy", "N|100000"] + lines).joined(separator: "\n") + "\n")
    }

    private func process(_ tool: String = "codex", tty: String = "pts/3", etime: String = "10:00", hasID: Bool = false, otherID: Bool = false,
                         resumes: Bool = false, moved: Bool = false, app: String = "") -> String {
        "P|42|\(tool)|\(tty)|\(etime)|" + [hasID, otherID, resumes, moved].map { $0 ? "1" : "0" }.joined(separator: "|") + "|" + app
    }

    func testCommandIsSafeForAnyLoginShell() throws {
        XCTAssertNil(AgentSessionUseProbe.command(sessionID: "a'; rm -rf ~; '"))
        let command = try XCTUnwrap(AgentSessionUseProbe.command(sessionID: id.uppercased()))
        XCTAssertTrue(command.hasPrefix("sh -c '") && command.hasSuffix("'"))
        XCTAssertFalse(command.dropFirst(7).dropLast().contains("'"))
        XCTAssertFalse(command.contains("!"), "csh 里会被展开")
        XCTAssertFalse(command.contains("\n"))
        XCTAssertTrue(command.contains("id=\(id);"))
    }

    func testAnOpenFileIsCertain() {
        let place = AgentSessionUse.Place(app: "Terminal", tty: "ttys003", pid: 42)
        XCTAssertEqual(use([process(tty: "ttys003", app: "Terminal"), "F|42|rollout-2026-12-26T10-00-00-\(id).jsonl"]), .open(place))
        XCTAssertEqual(use([process(tty: "??", app: "ChatGPT"), "F|42|rollout-2026-12-26T10-00-00-\(id).jsonl"]),
                       .open(.init(app: "ChatGPT", pid: 42)), "没有终端的也算")
        XCTAssertEqual(use([process(), "F|42|rollout-2026-12-26T10-00-00-\(other).jsonl", "C|42|/srv/shop", "M|100000"]), .free, "认得出用的是别的会话")
        XCTAssertEqual(use([process(), "F|42|rollout-2026-12-26T10-00-00-\(id).jsonl"], .claude), .free, "别的工具")
        XCTAssertEqual(use([process("agy", tty: "?"), "F|42|conversations/\(id).db"], .antigravity), .suspected(.init(pid: 42)), "留在后台的，先问")
    }

    func testTheIDOnTheCommandLine() {
        XCTAssertEqual(use([process(hasID: true)]), .open(.init(tty: "pts/3", pid: 42)))
        XCTAssertEqual(use([process(hasID: true), "F|42|rollout-2026-12-26T10-00-00-\(other).jsonl"]), .free, "起来之后换过会话")
    }

    func testGuessesByDirectoryAndTime() {
        let place = AgentSessionUse.suspected(.init(tty: "pts/3", pid: 42))
        XCTAssertEqual(use([process(), "C|42|/srv/shop", "M|99990"]), place)
        XCTAssertEqual(use([process(), "C|42|/srv/shop", "M|90000"]), .free, "它起来之后没写过")
        XCTAssertEqual(use([process(etime: "1-02:00:00"), "C|42|/srv/shop", "M|90000"]), place, "跑了一天多的")
        XCTAssertEqual(use([process(), "C|42|/srv/other", "M|99990"]), .free)
        XCTAssertEqual(use([process(moved: true), "C|42|/srv/other", "M|99990"]), place, "命令行里换了目录：看不出在哪，只看时间")
        XCTAssertEqual(use([process(resumes: true), "C|42|/srv/shop", "M|90000"]), place, "从列表里挑了一份旧的，还没写")
        XCTAssertEqual(use([process(otherID: true), "C|42|/srv/shop", "M|99990"]), .free)
        XCTAssertEqual(use([process(tty: "??"), "C|42|/srv/shop", "M|99990"]), .free, "后台服务不猜")
        XCTAssertEqual(use([process(), "C|42|/srv/shop", "M|99990"], in: nil), .free)
        XCTAssertEqual(use([process(), "C|42|/private/tmp/\\xe9\\xa1\\xb9", "M|99990"], in: "/tmp/项"), place, "macOS 的真路径、转义的中文")
        XCTAssertEqual(use([]), .free)
        XCTAssertEqual(AgentSessionUseProbe.use(of: .init(tool: .codex, sessionID: id), in: "ps: command not found"), .free)
    }
}
