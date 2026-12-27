import AppKit
import XCTest
@testable import uTerm

/// 探针共用的规模与造数。
///
/// 规模来源：`FileBrowserModel.swift:374` 的 `entries = try await provider.list(path:)`
/// 是**全量发布、无截断**，所以列表长度就是远端目录的真实条目数。
/// - 真实档 500：一个普通项目目录（源码 + 资源 + 锁文件）。
/// - 极端档 20000：`node_modules` / `/usr/bin` 量级。
@MainActor
enum FileBrowserProbeFixture {

    static let realistic = 500
    static let extreme = 20_000

    static let directoryPath = "/home/deploy/project"

    /// 造一个目录列表。名字里带零填充序号，供筛选探针按数字挑子集。
    ///
    /// `uid` / `gid` 一律 nil、`ownerName` / `groupName` 直接给好 —— 让
    /// `FileBrowserModel.resolveOwnerNames` 早退，探针不去量 exec 补全那条路
    /// （那是网络往返，不是渲染成本）。
    static func entries(_ count: Int) -> [RemoteEntry] {
        let extensions = ["swift", "ts", "tsx", "js", "json", "md", "png",
                          "yml", "lock", "txt", "go", "py", "css", "html", "sh"]
        return (0..<count).map { index in
            let isDirectory = index % 7 == 0
            let name = isDirectory
                ? String(format: "package-%05d", index)
                : String(format: "module-%05d.%@", index, extensions[index % extensions.count])
            return RemoteEntry(
                name: name,
                posixPermissions: isDirectory ? 0o040755 : 0o100644,
                size: isDirectory ? nil : UInt64(1024 + index * 37),
                modifiedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 613),
                uid: nil, gid: nil,
                ownerName: index % 3 == 0 ? "root" : "deploy",
                groupName: index % 3 == 0 ? "wheel" : "staff")
        }
    }

    /// 建一个已经处于 `.browsing`、列表已就位的 model。
    static func model(_ count: Int) async -> FileBrowserModel {
        let provider = MockSFTP(tree: [directoryPath: entries(count)])
        let model = FileBrowserModel(testProvider: provider, startPath: directoryPath)
        await model.refresh()
        return model
    }
}

/// 文件列表的渲染成本：条目数就是目录里的文件数，两万个也只建看得见的几行。
@MainActor
final class FileBrowserScrollCostTests: XCTestCase {
    private func measure(_ label: String, rows: Int, size: NSSize, _ make: (FileBrowserModel) -> FileBrowserPage) async -> (rows: Int, views: Int, height: CGFloat) {
        let page = make(await FileBrowserProbeFixture.model(rows))
        let start = CFAbsoluteTimeGetCurrent()
        let window = WelcomeFixture.mount(page, size: size, self)
        let mounted = (CFAbsoluteTimeGetCurrent() - start) * 1000
        let scroll = page.list.table!, height = scroll.documentView!.frame.height
        var frames: [Double] = []
        for step in 0..<150 {
            let begin = CFAbsoluteTimeGetCurrent()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(CGFloat(step) * 60, height - scroll.contentView.bounds.height)))
            scroll.reflectScrolledClipView(scroll.contentView)
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            frames.append((CFAbsoluteTimeGetCurrent() - begin) * 1000)
        }
        let built = WelcomeFixture.views(FileRowView.self, in: page).count, views = WelcomeServerListCostTests.viewCount(in: page)
        print(String(format: "[file-list] %@ rows=%d mount=%.1fms scroll-p50=%.2fms p95=%.2fms built=%d views=%d", label, rows, mounted,
                     ProbeMetrics.percentile(frames, 0.5), ProbeMetrics.percentile(frames, 0.95), built, views))
        return (built, views, height)
    }

    func testOnlyVisibleRowsAreBuilt() async {
        for (label, size, make) in [
            ("sftp", NSSize(width: 1200, height: 780), { SFTPBrowserPage(model: $0, externalOpen: nil, openWorkspace: {}, openTerminal: nil) }),
            ("sidebar", NSSize(width: 280, height: 780), { FileSidebarPage(model: $0) }),
        ] as [(String, NSSize, (FileBrowserModel) -> FileBrowserPage)] {
            let real = await measure(label, rows: FileBrowserProbeFixture.realistic, size: size, make)
            let huge = await measure(label, rows: FileBrowserProbeFixture.extreme, size: size, make)
            XCTAssertGreaterThan(huge.height, real.height * 10, "两档都真的能滚")
            XCTAssertLessThan(huge.rows, 120, label)
            XCTAssertLessThanOrEqual(huge.views, real.views + 40, "\(label)：视图数不随条目数涨")
        }
    }
}
