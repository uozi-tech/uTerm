import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 控制台输入框离屏幕底边的位置（2026-11-29 用户报：横屏时输入框太靠上）。和 iOS 26 浮在底部的标签栏一样压进
/// Home 指示条那一截：底边离屏幕底 `max(安全区 − 13, 8)`。
final class MobileConsoleLayoutTests: XCTestCase {
    private func distanceFromScreenBottom(safeArea: CGFloat) -> CGFloat {
        safeArea + MobileConsoleView.composerBottomPadding(safeArea: safeArea)
    }

    func testComposerSitsLikeTheSystemFloatingBars() {
        XCTAssertEqual(distanceFromScreenBottom(safeArea: 34), 21, "竖屏 iPhone：同标签栏")
        XCTAssertEqual(distanceFromScreenBottom(safeArea: 38), 25, "横屏 Duo（原来是 46）")
        XCTAssertEqual(distanceFromScreenBottom(safeArea: 21), 8, "横屏 iPhone：离底边至少 8")
        XCTAssertEqual(distanceFromScreenBottom(safeArea: 0), 8, "没有 Home 指示条：照旧 8")
        XCTAssertEqual(distanceFromScreenBottom(safeArea: 5), 8)
    }
}

/// 输入区里待发的附件画成方的缩略图（2026-11-29 用户要「看看别家怎么做的」：Claude / Codex 都是图片缩略图，不是文件条）。
@MainActor
final class MobileConsolePendingTileTests: XCTestCase {
    private func png(width: CGFloat, height: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    func testImagesGetASmallThumbnailOtherFilesDoNot() async throws {
        let photo = MobileConsolePendingFile(file: RemoteConsoleRequest.File(name: "IMG-1.jpg", data: png(width: 2000, height: 1200)))
        let notes = MobileConsolePendingFile(file: RemoteConsoleRequest.File(name: "notes.md", data: Data("# x".utf8)))
        XCTAssertTrue(photo.isImage)
        XCTAssertFalse(notes.isImage)

        let decoded = await MobileConsolePendingFile.thumbnail(photo.file.data)
        let thumbnail = try XCTUnwrap(decoded)
        XCTAssertLessThanOrEqual(max(thumbnail.size.width, thumbnail.size.height) * thumbnail.scale, 240,
                                 "缩略图只解到 72pt 方块够用的大小，不把整张原图解进内存")
        let none = await MobileConsolePendingFile.thumbnail(notes.file.data)
        XCTAssertNil(none, "不是图片的不解")
    }

    /// 缩略图是正方形、宽高不随图片比例变（一排高度一致）。
    func testTileIsSquareForWideImagesAndFiles() async throws {
        var photo = MobileConsolePendingFile(file: RemoteConsoleRequest.File(name: "wide.png", data: png(width: 900, height: 200)))
        photo.thumbnail = await MobileConsolePendingFile.thumbnail(photo.file.data)
        let notes = MobileConsolePendingFile(file: RemoteConsoleRequest.File(name: "a-very-long-release-notes-name.md",
                                                                             data: Data("# x".utf8)))
        for pending in [photo, notes] {
            let host = UIHostingController(rootView: MobileConsolePendingTile(pending: pending, onRemove: {}))
            let size = host.sizeThatFits(in: CGSize(width: 400, height: 400))
            XCTAssertEqual(size.width, MobileConsolePendingTile.side, accuracy: 0.5, pending.file.name)
            XCTAssertEqual(size.height, MobileConsolePendingTile.side, accuracy: 0.5, pending.file.name)
        }
    }
}
