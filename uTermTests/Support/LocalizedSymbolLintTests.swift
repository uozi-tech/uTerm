import Foundation
import XCTest

/// 全仓源码 lint：跟着界面语言换字形的 SF Symbol。
///
/// SF Symbols 里有四族图标是「画着字」的，系统按界面语言换一套字形：`textformat*`、`character*`、
/// `richtext.page*`、`signature`。英文下 `textformat` 是「Aa」，中文下是「格式」两个字、日文是「あ」、
/// 韩文是「가」——放进菜单里就不像图标，像一个多出来的词，意思也对不上（「格式」配「拷贝会话名」）。
///
/// 2026-12-04 Code 标签页侧栏的长按菜单里「拷贝会话名」用了 `textformat`，中文界面下图标那一格是「格式」。
/// 清单是从系统符号库（`CoreGlyphs.bundle` 的 `Assets.car`）里数出来的：有 `.zh` / `.ja` / `.ko` 变体的只有这四族。
/// 换语言后字形仍然说得通的（例如「字 + 光标」）加进 `allowed` 并写清原因。
///
/// 纯文本扫描，不建窗、不 import uTerm。源码枚举复用 `GestureChainLintTests.swiftFiles()`
///（`uTerm/` + `uTermMobile/`）。
final class LocalizedSymbolLintTests: XCTestCase {

    /// 允许的整个符号名。
    /// - `character.cursor.ibeam`：远程桌面「键盘触控板 › 移动文字光标」。各语言都是「一个字 + 工字光标」，
    ///   意思没变，而且要和旁边的 `cursorarrow`（移动鼠标指针）对得上。
    private static let allowed: Set<String> = ["character.cursor.ibeam"]

    /// 字符串字面量整个就是这四族里的名字。
    private static let pattern = try! NSRegularExpression(
        pattern: #""((?:textformat|character|richtext\.page)(?:\.[a-z0-9.]+)?|signature)""#)

    private static func symbols(in line: String) -> [String] {
        let range = NSRange(line.startIndex..., in: line)
        return pattern.matches(in: line, range: range).compactMap { match in
            Range(match.range(at: 1), in: line).map { String(line[$0]) }
        }
    }

    func testNoLanguageDependentSymbols() throws {
        var offenders: [String] = []
        for file in try GestureChainLintTests.swiftFiles() {
            let source = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in source.components(separatedBy: "\n").enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                for name in Self.symbols(in: line) where !Self.allowed.contains(name) {
                    offenders.append("\(file.lastPathComponent):\(index + 1)  \(name)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty, """
            这些 SF Symbol 跟着界面语言换字形，中文 / 日文 / 韩文下画出来是字不是图标（\(offenders.count) 处）：
            \(offenders.joined(separator: "\n"))
            换成不带字的图标（拷贝用 doc.on.doc、编号用 number、改名用 pencil……）；
            换了语言意思仍然对的，加进 LocalizedSymbolLintTests.allowed 并写清原因。
            """)
    }

    /// 自证：四族都认得出，放过不带字的图标和名字里只是含有这些词的。
    func testPatternMatchesOnlyLanguageDependentFamilies() {
        XCTAssertEqual(Self.symbols(in: #"Label(title, systemImage: "textformat")"#), ["textformat"])
        XCTAssertEqual(Self.symbols(in: #"Image(systemName: "textformat.size.larger")"#), ["textformat.size.larger"])
        XCTAssertEqual(Self.symbols(in: #"x ? "character.bubble" : "doc""#), ["character.bubble"])
        XCTAssertEqual(Self.symbols(in: #"icon: "richtext.page.fill""#), ["richtext.page.fill"])
        XCTAssertEqual(Self.symbols(in: #"Image(systemName: "signature")"#), ["signature"])
        XCTAssertEqual(Self.symbols(in: #"Label("拷贝", systemImage: "doc.on.doc")"#), [])
        XCTAssertEqual(Self.symbols(in: #"Label("编号", systemImage: "number")"#), [])
        XCTAssertEqual(Self.symbols(in: #"Image(systemName: "text.cursor")"#), [])
        XCTAssertEqual(Self.symbols(in: #"case characters = "characters""#), [])
        XCTAssertEqual(Self.symbols(in: #"key: "signatureKey""#), [])
    }
}
