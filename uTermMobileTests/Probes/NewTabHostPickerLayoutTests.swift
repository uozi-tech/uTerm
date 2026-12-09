import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 新建终端 / 浏览文件选择框的排版：和主机页同一套卡片网格，Duo 展开时（抽屉 636pt 宽、内容 604pt，
/// 2026-12-09 真机截图量的）一行两张，窄屏（Duo 外屏、普通 iPhone 竖屏）一行一张。卡片位置用 OCR 认主机名读出。
@MainActor
final class NewTabHostPickerLayoutTests: XCTestCase {
    private let names = ["alpha-host", "bravo-host", "charlie-host", "delta-host"]

    func testWideSheetPutsTwoCardsPerRow() async throws {
        defer { MobileProbeWindow.closeAll() }
        let frames = try await cardFrames(sheetWidth: 636)
        let columns = mCardColumns(for: 636 - 32, minColumnWidth: NewTabHostPicker.minColumnWidth)
        XCTAssertEqual(columns, 2, "Duo 展开时的抽屉要一行两张")
        assertGrid(frames, columns: columns)
    }

    func testNarrowSheetStacksCards() async throws {
        defer { MobileProbeWindow.closeAll() }
        let frames = try await cardFrames(sheetWidth: 440)
        XCTAssertEqual(mCardColumns(for: 440 - 32, minColumnWidth: NewTabHostPicker.minColumnWidth), 1)
        assertGrid(frames, columns: 1)
    }

    /// 选择框里的卡片不带菜单（主机页才有）；有没有菜单算进判等，两种卡片不会被当成同一张复用。
    func testCardWithoutActionsDiffersFromHostsPageCard() {
        let host = ServerProfile()
        host.name = "alpha-host"
        let info = HostCardInfo(host)
        let picker = HostCard(info: info, onOpen: {})
        let page = HostCard(info: info, onOpen: {},
                            actions: HostCard.Actions(onConnect: {}, onSFTP: {}, onEdit: {}, onDelete: {}))
        XCTAssertNil(picker.actions)
        XCTAssertNotEqual(picker, page)
        XCTAssertEqual(picker, HostCard(info: info, onOpen: {}))
    }

    // MARK: -

    /// 第 i 张卡片应在第 i / columns 行、第 i % columns 列：同一行顶边对齐，同一列左边对齐。
    private func assertGrid(_ frames: [CGRect], columns: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(frames.count, names.count, "没全找到卡片：\(frames)", file: file, line: line)
        guard frames.count == names.count else { return }
        for (i, frame) in frames.enumerated() {
            let rowStart = frames[i - i % columns]
            let columnTop = frames[i % columns]
            XCTAssertEqual(frame.minY, rowStart.minY, accuracy: 4, "第 \(i) 张不在第 \(i / columns) 行：\(frames)",
                           file: file, line: line)
            XCTAssertEqual(frame.minX, columnTop.minX, accuracy: 4, "第 \(i) 张不在第 \(i % columns) 列：\(frames)",
                           file: file, line: line)
            if i >= columns {
                XCTAssertGreaterThan(frame.minY, frames[i - columns].maxY, "第 \(i) 张没排到下一行", file: file, line: line)
            }
            if i % columns > 0 {
                XCTAssertGreaterThan(frame.minX, frames[i - 1].maxX, "同一行的卡片重叠了", file: file, line: line)
            }
        }
    }

    /// 每张卡片里主机名那一行的位置（OCR 认字；SwiftUI 的卡片没有自己的 UIView，无障碍树在测试宿主里是空的）。
    private func cardFrames(sheetWidth: CGFloat) async throws -> [CGRect] {
        let window = try await mount(sheetWidth: sheetWidth)
        let view = try XCTUnwrap(window.rootViewController?.view)
        let png = UIGraphicsImageRenderer(bounds: view.bounds).pngData { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        _ = attachProbePNG(png, name: "new-tab-picker-\(Int(sheetWidth))")
        let recognized = await VisionTextProbe.lines(png, languageCorrection: false)
        let lines = try XCTUnwrap(recognized, "OCR 超时")
        let size = view.bounds.size
        return names.compactMap { name in
            lines.first { $0.text.contains(name) }.map { line in
                CGRect(x: line.box.minX * size.width, y: (1 - line.box.maxY) * size.height,
                       width: line.box.width * size.width, height: line.box.height * size.height)
            }
        }
    }

    private func mount(sheetWidth: CGFloat) async throws -> UIWindow {
        let container = try MobileFixtures.emptyContainer()
        let context = container.mainContext
        for (i, name) in names.enumerated() {
            let host = ServerProfile()
            host.name = name
            host.host = "10.0.0.\(i + 1)"
            host.username = "root"
            host.group = "阿里"
            host.sortOrder = i
            context.insert(host)
        }
        try context.save()
        let hosts = try context.fetch(FetchDescriptor<ServerProfile>(sortBy: [SortDescriptor(\.sortOrder)]))

        let root = ScrollView {
            NewTabHostPicker(hosts: hosts, kind: .sftp, onOpenMac: { _, _ in }, onOpenHost: { _ in })
                .padding(16)
        }
        .modelContainer(container)
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: sheetWidth, height: 900),
                                                 placement: .visibleOnScreen, rootView: root)
        try await Task.sleep(for: .seconds(1))
        return window
    }
}
