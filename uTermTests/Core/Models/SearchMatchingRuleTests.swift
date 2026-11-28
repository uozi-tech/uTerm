import XCTest
import SwiftUI
@testable import uTerm

/// 搜索的匹配规则：筛选（localizedStandardContains）与高亮（HighlightedText）忽略大小写与变音，
/// 且高亮的下标落在原文上——先 lowercased() 再找会因「İ」这类字符变长而错位。
@MainActor
final class SearchMatchingRuleTests: XCTestCase {

    private func highlighted(_ a: AttributedString) -> [String] {
        a.runs.filter { $0.backgroundColor != nil }.map { String(a[$0.range].characters) }
    }

    // MARK: HighlightedText

    func testHighlightAfterDottedCapitalIStaysAligned() {
        // 「İ」小写后是两个标量，旧实现把小写串里的下标套回原文，命中段错一位。
        let a = HighlightedText.attributed("İstanbul Café", highlighting: "Café")
        XCTAssertEqual(String(a.characters), "İstanbul Café")
        XCTAssertEqual(highlighted(a), ["Café"])
    }

    func testHighlightIgnoresDiacritics() {
        let a = HighlightedText.attributed("Café crème", highlighting: "cafe")
        XCTAssertEqual(highlighted(a), ["Café"])
    }

    func testHighlightAllMatchesAfterLengthChangingCharacters() {
        let a = HighlightedText.attributed("İİ bul bul", highlighting: "BUL")
        XCTAssertEqual(highlighted(a), ["bul", "bul"])
    }

    // MARK: 筛选与高亮同一套规则

    func testCommandPaletteFilterIgnoresDiacriticsLikeHighlight() {
        let item = CommandPaletteItem(id: "h", kind: .host, title: "Café-Server", detail: "",
                                      hint: "", run: {})
        let hits = filterCommandPalette([item], query: "cafe")
        XCTAssertEqual(hits.map(\.id), ["h"])
        XCTAssertFalse(highlighted(HighlightedText.attributed(item.title, highlighting: "cafe")).isEmpty)
    }

    func testCommandPaletteFilterTrimsAndIgnoresCase() {
        let item = CommandPaletteItem(id: "h", kind: .host, title: "Main", detail: "", hint: "", run: {})
        XCTAssertEqual(filterCommandPalette([item], query: "  MAIN ").map(\.id), ["h"])
        XCTAssertTrue(filterCommandPalette([item], query: "xyz").isEmpty)
    }

    func testRemoteEntryFilterIgnoresDiacritics() {
        let filter = RemoteEntryFilter()
        let source = ["résumé.pdf", "Resume-old.txt", "notes"].map {
            RemoteEntry(name: $0, posixPermissions: 0o100644, size: 1, modifiedAt: nil)
        }
        XCTAssertEqual(filter.apply(source, query: "resume").map(\.name), ["résumé.pdf", "Resume-old.txt"])
    }
}
