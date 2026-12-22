import XCTest
import SwiftUI
@testable import uTermMobile

/// iOS 的代码高亮：grammar 和查询在 iOS 包里真的加载得到、拼出来的文字不走样、代码块与文件预览接上了。
@MainActor
final class MobileSyntaxHighlightTests: XCTestCase {

    private func coloredPieces(_ text: AttributedString) -> [String] {
        text.runs.compactMap { run in
            run.foregroundColor == nil ? nil : String(text[run.range].characters)
        }
    }

    private func coloredPieces(_ text: NSAttributedString) -> [String] {
        var pieces: [String] = []
        text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { color, range, _ in
            if color != nil { pieces.append((text.string as NSString).substring(with: range)) }
        }
        return pieces
    }

    /// 查询文件在 grammar 包的资源 bundle 里：iOS 包里也得找得到，不然只剩内置的四色查询。
    func test_grammarsLoadInsideTheIOSBundle() {
        for language in ["swift", "go", "typescript", "json", "bash", "markdown",
                         "python", "javascript", "yaml", "toml", "ini"] {
            XCTAssertNotNil(GrammarRegistry.query(for: language), language)
        }
        let swift = MSyntaxHighlight.attributed("func greet() -> String { return \"hi\" }", language: "swift")
        let pieces = coloredPieces(swift)
        XCTAssertTrue(pieces.contains("func"), "\(pieces)")
        XCTAssertTrue(pieces.contains("greet"), "函数名上色说明用的是包里的完整查询，不是内置的四色查询：\(pieces)")
        // vendor 里的几套（python / javascript / yaml / toml / ini）的查询也在包里
        let python = coloredPieces(MSyntaxHighlight.attributed("def main():\n    pass\n", language: "python"))
        XCTAssertTrue(python.contains("main"), "\(python)")
    }

    func test_attributedKeepsTextIntact() {
        let code = "名字 = \"值\" # 注释 😀\nexport KEY=${HOME}/x\n"
        let highlighted = MSyntaxHighlight.attributed(code, language: "dotenv")
        XCTAssertEqual(String(highlighted.characters), code)
        XCTAssertTrue(coloredPieces(highlighted).contains("KEY"))
        XCTAssertEqual(String(MSyntaxHighlight.attributed(code, language: "").characters), code)
    }

    func test_colorsFollowAppearance() throws {
        let color = try XCTUnwrap(MSyntaxHighlight.color(for: .keyword))
        let ui = UIColor(color)
        let dark = ui.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        let light = ui.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        XCTAssertNotEqual(dark, light)
        XCTAssertNil(MSyntaxHighlight.color(for: .other), "归不了类的用正文色")
    }

    func test_codeBlocks() {
        XCTAssertNotNil(MCodeBlockHighlighter.attributed(code: "print(1)", fenceTag: "py"))
        XCTAssertNil(MCodeBlockHighlighter.attributed(code: "$ ls", fenceTag: "console"))
        XCTAssertNil(MCodeBlockHighlighter.attributed(code: "plain", fenceTag: nil))
    }

    func test_filePreviewHighlightsByPath() async {
        let env = Data("DATABASE_URL=postgres://h/db\n# c\n".utf8)
        guard case .loaded(.text(_, let highlighted?)) =
                await MobileFilePreviewController.phase(for: env, path: "/srv/app/.env") else {
            return XCTFail(".env 应当高亮")
        }
        XCTAssertTrue(coloredPieces(highlighted).contains("DATABASE_URL"))
        XCTAssertEqual(highlighted.string, String(decoding: env, as: UTF8.self))

        guard case .loaded(.text(_, nil)) =
                await MobileFilePreviewController.phase(for: Data("hello\n".utf8), path: "/tmp/notes.txt") else {
            return XCTFail("纯文本不高亮")
        }
        let big = String(repeating: "a", count: MobileFilePreviewController.maximumHighlightedLength + 1)
        XCTAssertNil(MobileFilePreviewController.highlighted(big, path: "/tmp/x.json"), "太长的不高亮")
    }
}
