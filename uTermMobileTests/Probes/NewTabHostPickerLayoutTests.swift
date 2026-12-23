import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 新建终端 / 浏览文件选择框的排版：和主机页同一套卡片网格，Duo 展开时（抽屉 636pt 宽、内容 604pt，
/// 2026-12-09 真机截图量的）一行两张，窄屏（Duo 外屏、普通 iPhone 竖屏）一行一张。卡片位置按主机名那几个字的墨迹量。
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

    /// 每张卡片里主机名那几个字的位置（SwiftUI 的卡片没有自己的 UIView，无障碍树在测试宿主里是空的）。
    /// OCR 只用来找是哪一行，它给的框左右能偏十几点；位置按那一带的墨迹量。
    private func cardFrames(sheetWidth: CGFloat) async throws -> [CGRect] {
        let window = try await mount(sheetWidth: sheetWidth)
        let view = try XCTUnwrap(window.rootViewController?.view)
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let png = try XCTUnwrap(image.pngData())
        _ = attachProbePNG(png, name: "new-tab-picker-\(Int(sheetWidth))")
        let recognized = await VisionTextProbe.lines(png, languageCorrection: false)
        let lines = try XCTUnwrap(recognized, "OCR 超时")
        let size = view.bounds.size
        return try names.compactMap { name in
            guard let line = lines.first(where: { $0.text.contains(name) }) else { return nil }
            let box = CGRect(x: line.box.minX * size.width, y: (1 - line.box.maxY) * size.height,
                             width: line.box.width * size.width, height: line.box.height * size.height)
            return try XCTUnwrap(inkBounds(in: image, near: box.insetBy(dx: -12, dy: -2)), "\(name) 那一带没有字")
        }
    }

    /// `rect`（点）里主机名的墨迹范围。只数接近黑的像素：头像里的灰字、状态点、用户名那一行都比它浅。
    private func inkBounds(in image: UIImage, near rect: CGRect) -> CGRect? {
        let scale = image.scale
        let area = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
            .integral
        guard let crop = image.cgImage?.cropping(to: area) else { return nil }
        let width = crop.width, height = crop.height
        var gray = [UInt8](repeating: 255, count: width * height)
        guard let context = CGContext(data: &gray, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        let ink = gray.indices.filter { gray[$0] < 90 }
        guard let left = ink.map({ $0 % width }).min(), let right = ink.map({ $0 % width }).max(),
              let top = ink.first.map({ $0 / width }), let bottom = ink.last.map({ $0 / width }) else { return nil }
        let origin = CGPoint(x: max(area.minX, 0), y: max(area.minY, 0))
        return CGRect(x: (origin.x + CGFloat(left)) / scale, y: (origin.y + CGFloat(top)) / scale,
                      width: CGFloat(right - left + 1) / scale, height: CGFloat(bottom - top + 1) / scale)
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
