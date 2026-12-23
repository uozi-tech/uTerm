import XCTest
@testable import uTerm

/// 影子终端里的 Kitty 图片：PNG 收得下，快照、回放带得回去，经网络发的那种快照不带。
final class ShadowTerminalImageTests: XCTestCase {
    private let magenta: [UInt8] = [255, 0, 255, 255]
    private let options = TerminalScrollbackLimits(lines: 10_000).shadowOptions

    private func makeTerminal(_ text: String = "") -> ShadowTerminal {
        let terminal = ShadowTerminal(cols: 40, rows: 12, options: options)
        terminal.feed(Data(text.utf8))
        return terminal
    }

    func testPNGIsStoredAsStraightRGBA() throws {
        let terminal = makeTerminal(KittyImageFixture.thumbnail(id: 0x6AA27F, row: 2, rgba: [200, 100, 50, 128], side: 20))
        let image = try XCTUnwrap(terminal.placeholderImages.first)
        XCTAssertEqual([image.id, image.width, image.height], [0x6AA27F, 20, 20])
        XCTAssertEqual(image.bytesPerPixel, 4)
        XCTAssertEqual(image.pixels.count, 20 * 20 * 4)
        for (got, want) in zip(image.pixels.prefix(4), [200, 100, 50, 128]) {
            XCTAssertEqual(Double(got), Double(want), accuracy: 2, "透明度不能预乘进颜色：\(Array(image.pixels.prefix(4)))")
        }
        XCTAssertEqual(image.placements, [.init(id: 1, columns: 12, rows: 4)])
    }

    /// 解开后超过上限的图、坏掉的 PNG 都不收，之后的照常。
    func testOversizedAndBrokenPNGsAreRefused() {
        let side = Int(Double(ShadowTerminal.imageStorageLimit / 4).squareRoot()) + 10
        let terminal = makeTerminal(KittyImageFixture.thumbnail(id: 5, row: 1, side: side))
        terminal.feed(Data(KittyImageFixture.transmit(png: Data("不是 PNG".utf8), id: 6).utf8))
        XCTAssertEqual(terminal.placeholderImages, [])
        terminal.feed(Data(KittyImageFixture.thumbnail(id: 7, row: 1).utf8))
        XCTAssertEqual(terminal.placeholderImages.map(\.id), [7])
    }

    func testReplayBringsImagesBack() throws {
        let terminal = makeTerminal("标题行\r\n" + KittyImageFixture.thumbnail(id: 0x6AA27F, row: 3) + "\u{1B}[9;5H后文")
        XCTAssertEqual(terminal.placeholderImages.count, 1)
        let replay = try terminal.makeReplay()
        XCTAssertTrue(replay.verified && replay.unwrapped)

        let copy = makeTerminal()
        copy.setRepliesEnabled(true)
        copy.setReplyHandler { XCTFail("重传图片不该引出应答：\($0 as NSData)") }
        copy.feed(replay.stream)
        XCTAssertEqual(copy.placeholderImages, terminal.placeholderImages)
        XCTAssertEqual(copy.viewportText(), terminal.viewportText())
        XCTAssertEqual(copy.cursor, terminal.cursor)
    }

    /// 图片按屏分开存：主屏和备用屏的各回各的。
    func testReplayKeepsImagesOnTheirOwnScreen() throws {
        let terminal = makeTerminal(KittyImageFixture.thumbnail(id: 11, row: 2) + "\u{1B}[?1049h"
            + KittyImageFixture.thumbnail(id: 22, row: 5, rgba: [0, 0, 255, 255]))
        let copy = makeTerminal()
        copy.feed(try terminal.makeReplay().stream)
        XCTAssertEqual(copy.placeholderImages.map(\.id), [22])
        XCTAssertEqual(copy.placeholderImages, terminal.placeholderImages)
        let leave = Data("\u{1B}[?1049l".utf8)
        terminal.feed(leave)
        copy.feed(leave)
        XCTAssertEqual(copy.placeholderImages.map(\.id), [11])
        XCTAssertEqual(copy.placeholderImages, terminal.placeholderImages)
    }

    /// 本机检查点（完整快照）带着图，重启后还原出来照样能回放。
    func testSnapshotCarriesImagesThroughARestart() throws {
        let terminal = makeTerminal(KittyImageFixture.thumbnail(id: 0x6AA27F, row: 3))
        let restored = try ShadowTerminal(snapshot: try terminal.snapshot(), options: options)
        XCTAssertEqual(restored.placeholderImages, terminal.placeholderImages)
        let copy = makeTerminal()
        copy.feed(try restored.makeReplay().stream)
        XCTAssertEqual(copy.placeholderImages, terminal.placeholderImages)
    }

    /// 远控镜像、存到主机上的检查点：图片是解开的像素，不带；画面其余部分照旧，对端之后照常收新图。
    func testTrimmedSnapshotDropsImages() throws {
        let terminal = makeTerminal(KittyImageFixture.thumbnail(id: 9, row: 3, side: 300) + "\u{1B}[9;5H后文")
        XCTAssertGreaterThan(try terminal.snapshot().count, 300_000)
        for snapshot in [try terminal.snapshot(scrollbackLines: 1000), try terminal.snapshotWithoutImages()] {
            XCTAssertLessThan(snapshot.count, 50_000)
            let restored = try ShadowTerminal(snapshot: snapshot, options: options)
            XCTAssertEqual(restored.placeholderImages, [])
            XCTAssertEqual(restored.viewportText(), terminal.viewportText())
            XCTAssertEqual(restored.cursor, terminal.cursor)
            restored.feed(Data(KittyImageFixture.thumbnail(id: 10, row: 3).utf8))
            XCTAssertEqual(restored.placeholderImages.map(\.id), [10])
        }
    }
}
