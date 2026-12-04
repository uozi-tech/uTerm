import SwiftUI
import XCTest
@testable import uTerm

/// 聊天里的网址、文件路径可以点（2026-11-28 用户报：控制台里 Claude 写的 PR 网址、文件路径都点不了）。
/// 认的规则在 `MarkdownAutolink`，点了怎么开在 `ConsoleLinkOpener`。
@MainActor
final class ConsoleLinkTests: XCTestCase {
    private func links(_ text: String, paths: Bool = true) -> [MarkdownAutolink] {
        MarkdownAutolink.segments(in: text, paths: paths).compactMap(\.link)
    }

    func testBareURLsInChineseSentencesAreLinks() throws {
        let text = "dns01 seed 修复：PR #2157 https://github.com/0xJacky/nginx-ui/pull/2157（开到 dev，没合并）"
        let segments = MarkdownAutolink.segments(in: text, paths: false)
        XCTAssertEqual(segments.map(\.text).joined(), text, "切开再拼回来一字不差")
        XCTAssertEqual(links(text, paths: false),
                       [.web(try XCTUnwrap(URL(string: "https://github.com/0xJacky/nginx-ui/pull/2157")))],
                       "全角括号不算进网址")
        XCTAssertEqual(links("见 <https://example.com/a>。", paths: false).count, 1)
        XCTAssertEqual(links("合并前核对 (https://example.com/x).", paths: false),
                       [.web(try XCTUnwrap(URL(string: "https://example.com/x")))], "末尾的括号、句号去掉")
        XCTAssertEqual(links("mailto:a@b.c ssh://host file:///etc/hosts", paths: false), [], "只认 http(s)")
    }

    func testPathsAreRecognizedConservatively() {
        XCTAssertEqual(links("改了 internal/cert/issue.go:120 和 /Users/me/a.md"),
                       [.path("internal/cert/issue.go:120"), .path("/Users/me/a.md")])
        XCTAssertEqual(links("配置在 ~/.claude/settings.json，"), [.path("~/.claude/settings.json")])
        XCTAssertEqual(links("分支 fix/2150-dns01-resolver-seed，版本 v3.0.8，e.g. 这样"), [], "分支名、版本号、缩写不认")
        XCTAssertEqual(links("看 github.com/0xJacky/nginx-ui"), [], "没写 scheme 的域名不当路径")
        XCTAssertEqual(links("运行 /remote-control 或 /compact"), [], "斜杠命令不认")
        XCTAssertEqual(links("go.mod 和 state.json"), [], "正文里光文件名不认")
        XCTAssertEqual(links("internal/cert/issue.go", paths: false), [], "没打开路径时只认网址")
    }

    func testInlineCodeIsALinkOnlyAsAWhole() {
        XCTAssertEqual(MarkdownAutolink.inlineCode("go.mod", paths: true), .path("go.mod"), "行内代码里的文件名认")
        XCTAssertEqual(MarkdownAutolink.inlineCode("./scripts/run.sh", paths: true), .path("./scripts/run.sh"))
        XCTAssertNil(MarkdownAutolink.inlineCode("gh pr merge 2155 --squash", paths: true), "带空格的命令不认")
        XCTAssertNil(MarkdownAutolink.inlineCode("ErrSettingsInvalid", paths: true))
        XCTAssertNil(MarkdownAutolink.inlineCode("29a2fd2d", paths: true))
        XCTAssertNil(MarkdownAutolink.inlineCode("go.mod", paths: false))
    }

    func testPathURLRoundTripsAndOpensResolvedAgainstTheConsoleDirectory() throws {
        let raw = "internal/cert/issue.go:120"
        let url = try XCTUnwrap(MarkdownAutolink.path(raw).url)
        XCTAssertEqual(url.scheme, MarkdownAutolink.pathScheme)
        XCTAssertEqual(MarkdownAutolink.path(from: url), raw)
        XCTAssertNil(MarkdownAutolink.path(from: try XCTUnwrap(URL(string: "https://example.com"))))

        XCTAssertEqual(ConsoleLinkOpener.outcome(for: url, directory: "/srv/nginx-ui"),
                       .open("/srv/nginx-ui/internal/cert/issue.go"), "按控制台的目录解析，去掉 :行号")
        XCTAssertEqual(ConsoleLinkOpener.outcome(for: try XCTUnwrap(MarkdownAutolink.path("/etc/hosts").url), directory: nil),
                       .open("/etc/hosts"))
        XCTAssertEqual(ConsoleLinkOpener.outcome(for: try XCTUnwrap(URL(string: "https://github.com/x")), directory: nil),
                       .system, "网址交给系统")
        XCTAssertEqual(ConsoleLinkOpener.outcome(for: try XCTUnwrap(MarkdownAutolink.path("a/b.go").url), directory: nil),
                       .ignored, "相对路径没有目录可依：不做什么")
    }

    /// 2026-11-29 用户报：Claude 发来的 Markdown 附件（`ghsa-7r99-plan.md`）点开交给了别的 App，应该在 uTerm 里打开。
    /// 窗口接了「开在旁边」（本机终端窗口的 Code 标签页）时 Markdown 开在 uTerm 里；别的文件、没有窗口可开时照旧交给系统。
    func testMarkdownOpensInsideUTermWhenTheWindowCanShowIt() throws {
        let plan = URL(fileURLWithPath: "/tmp/console/files/ghsa-7r99-plan.md")
        XCTAssertEqual(ConsoleFileOpening.target(for: plan, opensInApp: true), .inApp(plan.path))
        XCTAssertEqual(ConsoleFileOpening.target(for: plan, opensInApp: false), .system(plan), "没有窗口可开：交给系统")
        let log = URL(fileURLWithPath: "/tmp/console/files/server.log")
        XCTAssertEqual(ConsoleFileOpening.target(for: log, opensInApp: true), .system(log), "不是 Markdown：交给系统")
        let upper = URL(fileURLWithPath: "/tmp/console/files/README.MD")
        XCTAssertEqual(ConsoleFileOpening.target(for: upper, opensInApp: true), .inApp(upper.path), "扩展名不分大小写")

        // 消息里的路径链接同一条规矩。
        let link = try XCTUnwrap(MarkdownAutolink.path("docs/plan.md").url)
        XCTAssertEqual(ConsoleLinkOpener.outcome(for: link, directory: "/srv/nginx-ui", opensInApp: true),
                       .inApp("/srv/nginx-ui/docs/plan.md"))
        XCTAssertEqual(ConsoleLinkOpener.outcome(for: link, directory: "/srv/nginx-ui", opensInApp: false),
                       .open("/srv/nginx-ui/docs/plan.md"))
        let code = try XCTUnwrap(MarkdownAutolink.path("internal/cert/issue.go").url)
        XCTAssertEqual(ConsoleLinkOpener.outcome(for: code, directory: "/srv/nginx-ui", opensInApp: true),
                       .open("/srv/nginx-ui/internal/cert/issue.go"))
    }

    /// 2026-12-04 用户报：控制台里的图片点开交给了系统的「预览」，应该用 uTerm 自己的图片预览（开在旁边，同 Markdown）。
    func testImagesOpenInsideUTermWhenTheWindowCanShowThem() throws {
        let shot = URL(fileURLWithPath: "/tmp/console/files/0a1b2c3d4e5f-settings-dark.png")
        XCTAssertEqual(ConsoleFileOpening.target(for: shot, opensInApp: true), .inApp(shot.path))
        XCTAssertEqual(ConsoleFileOpening.target(for: shot, opensInApp: false), .system(shot), "没有窗口可开：交给系统")
        // 聊天里当图片画缩略图的几种（`ConsoleWire.attachmentKind`）都要能开在 uTerm 里。
        for name in ["a.png", "a.jpg", "a.JPEG", "a.gif", "a.webp", "a.heic"] {
            XCTAssertEqual(ConsoleWire.attachmentKind(forMime: ConsoleWire.mimeType(forName: name)),
                           ConsoleWire.AttachmentKind.image, name)
            let url = URL(fileURLWithPath: "/tmp/console/files/\(name)")
            XCTAssertEqual(ConsoleFileOpening.target(for: url, opensInApp: true), .inApp(url.path), name)
            // 开在旁边的预览区按图片解码，不当文本读。
            XCTAssertEqual(LanguageDetector.kind(forPath: url.path), .image, name)
        }
        let pdf = URL(fileURLWithPath: "/tmp/console/files/report.pdf")
        XCTAssertEqual(ConsoleFileOpening.target(for: pdf, opensInApp: true), .system(pdf), "预览区开不了的照旧交给系统")

        // 消息里的路径链接同一条规矩。
        let link = try XCTUnwrap(MarkdownAutolink.path("docs/shots/dns.png").url)
        XCTAssertEqual(ConsoleLinkOpener.outcome(for: link, directory: "/srv/nginx-ui", opensInApp: true),
                       .inApp("/srv/nginx-ui/docs/shots/dns.png"))
        XCTAssertEqual(ConsoleLinkOpener.outcome(for: link, directory: "/srv/nginx-ui", opensInApp: false),
                       .open("/srv/nginx-ui/docs/shots/dns.png"))
    }
}
