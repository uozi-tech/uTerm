import AppKit
import SwiftData
import SwiftUI
import UAppKitBridge
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// 欢迎窗口的落点（主机列表拖动排序、侧栏把主机拖进分组 / 分组排序、拖 SSH 配置进来导入）都是 AppKit 的落点层，
/// 不是 SwiftUI 的 `.onDrop`：后者收下之后要再过约 300ms 才结束拖动会话，松手后跟着光标的那一行停在原地。
/// 套路见 `DropLayerTesting`。
@MainActor
final class WelcomeDropLayerTests: XCTestCase {
    private typealias T = DropLayerTesting

    private final class Box {
        var dragging: UUID?
        var selected: UUID?
        var moves: [(UUID, UUID)] = []
        var groupDrops: [(UUID, String?)] = []
    }

    private func hostPayload(_ id: UUID) -> NSPasteboardItem {
        T.item(.utermWelcomeHost, Data(id.uuidString.utf8))
    }

    // MARK: 主机列表

    func testServerListReorderDropsThroughAppKitLayers() throws {
        let profiles = WelcomeServerListCostTests.makeProfiles(count: 4, groups: 0)
        let box = Box()
        let list = ServerList(profiles: profiles,
                              query: "",
                              selectedID: Binding(get: { box.selected }, set: { box.selected = $0 }),
                              draggingProfileID: Binding(get: { box.dragging }, set: { box.dragging = $0 }),
                              onOpen: { _ in },
                              onContextAction: { _, _ in },
                              existingGroups: [],
                              groupColors: [:],
                              rowDragEnabled: true,
                              reorderEnabled: true,
                              onMove: { box.moves.append(($0, $1)) })
        let (window, host) = T.host(list, size: NSSize(width: 520, height: 400))
        defer { T.close(window) }

        T.assertNoSwiftUIDropTargets(in: host)
        let rows = T.layers(accepting: [.utermWelcomeHost], in: host)
            .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        XCTAssertEqual(rows.count, 4, "每行一个落点")
        XCTAssertNil(rows[0].hitTest(NSPoint(x: 10, y: 10)), "点击穿过落点")

        // 拖着第一台进第三行：进入就挪（跟着光标实时让位），松手清掉在拖的那台。
        box.dragging = profiles[0].id
        let pasteboard = T.pasteboard(self, items: [hostPayload(profiles[0].id)])
        let outcome = T.drop(in: window, at: T.point(in: rows[2]), pasteboard: pasteboard,
                                           expecting: rows[2])
        XCTAssertEqual(outcome, .init(operation: .move, accepted: true), "悬在那一行上由那一行的落点接")
        XCTAssertEqual(box.moves.map(\.0), [profiles[0].id])
        XCTAssertEqual(box.moves.map(\.1), [profiles[2].id])
        XCTAssertNil(box.dragging, "松手清掉在拖的那台")

        // 不是这个列表起的拖动（没有在拖的那台，例如上一次被取消的）：不接、不挪。
        let stray = T.drop(in: window, at: T.point(in: rows[1]), pasteboard: pasteboard,
                                         expecting: rows[1])
        XCTAssertEqual(stray, .init(operation: [], accepted: false))
        XCTAssertEqual(box.moves.count, 1)
    }

    // MARK: 侧栏

    func testSidebarDropsAHostIntoAGroupOrUngrouped() async throws {
        let session = try UICatalogStage().session(hosts: false)
        for (index, name) in ["alpha", "beta"].enumerated() {
            session.context.insert(ServerGroup(name: name, colorHex: ServerGroup.palette[index], sortOrder: index))
        }
        try session.context.save()
        let profiles = WelcomeServerListCostTests.makeProfiles(count: 3, groups: 0)
        profiles[0].group = "alpha"
        profiles[1].group = "beta"
        let box = Box()
        let filter = WelcomeSidebarCostTests.FilterBox()
        let sidebar = session.wrap(WelcomeSidebar(
            profiles: profiles,
            filter: Binding(get: { filter.filter }, set: { filter.filter = $0 }),
            pane: .constant(.hosts),
            draggingProfileID: Binding(get: { box.dragging }, set: { box.dragging = $0 }),
            onDropProfileToGroup: { box.groupDrops.append(($0, $1)) }))
        let (window, host) = T.host(sidebar, size: NSSize(width: 224, height: 620))
        defer { T.close(window) }

        T.assertNoSwiftUIDropTargets(in: host)
        let groupRows = T.layers(accepting: [.utermWelcomeHost, .utermWelcomeGroup], in: host)
            .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        XCTAssertEqual(groupRows.count, 2, "每个分组一个落点")
        let ungrouped = try XCTUnwrap(T.layers(accepting: [.utermWelcomeHost], in: host).first, "「未分组」一个落点")

        // 把第三台（未分组）拖进 beta。
        let moving = profiles[2].id
        box.dragging = moving
        let pasteboard = T.pasteboard(self, items: [hostPayload(moving)])
        XCTAssertEqual(T.drop(in: window, at: T.point(in: groupRows[1]), pasteboard: pasteboard,
                                            expecting: groupRows[1]),
                       .init(operation: .move, accepted: true))
        XCTAssertNil(box.dragging)
        let movedIntoBeta = await T.wait { box.groupDrops.count == 1 }
        XCTAssertTrue(movedIntoBeta, "载荷里的主机对上了在拖的那台：移进分组")
        XCTAssertEqual(box.groupDrops.first?.0, moving)
        XCTAssertEqual(box.groupDrops.first?.1, "beta")

        // 第一台拖到「未分组」上。
        box.dragging = profiles[0].id
        let back = T.pasteboard(self, items: [hostPayload(profiles[0].id)])
        XCTAssertEqual(T.drop(in: window, at: T.point(in: ungrouped), pasteboard: back,
                                            expecting: ungrouped)?.accepted, true)
        let movedOut = await T.wait { box.groupDrops.count == 2 }
        XCTAssertTrue(movedOut)
        XCTAssertEqual(box.groupDrops.last?.0, profiles[0].id)
        XCTAssertEqual(box.groupDrops.last.map { $0.1 == nil }, true, "拖到「未分组」= 移出分组")

        // 载荷里的主机和在拖的那台对不上（上一次取消的拖动留下的 ID）：接下了也不移。
        box.dragging = profiles[1].id
        _ = T.drop(in: window, at: T.point(in: groupRows[0]), pasteboard: pasteboard,
                                 expecting: groupRows[0])
        T.settle(window)
        XCTAssertEqual(box.groupDrops.count, 2)

        // 拖分组，但不是这个侧栏起的（没有在拖的分组）：不接。
        let group = T.pasteboard(self, items: [T.item(.utermWelcomeGroup, Data())])
        XCTAssertEqual(T.drop(in: window, at: T.point(in: groupRows[0]), pasteboard: group,
                                            expecting: groupRows[0]),
                       .init(operation: [], accepted: false))
    }

    // MARK: 整个窗口

    func testWelcomeWindowHasNoSwiftUIDropTargetsAndTakesSSHConfigFiles() throws {
        let session = try UICatalogStage().session()
        let welcome = session.wrap(WelcomeView(startupBehaviorGate: StartupBehaviorGate()))
        let (window, host) = T.host(welcome, size: NSSize(width: 1120, height: 720))
        defer { T.close(window) }

        T.assertNoSwiftUIDropTargets(in: host)
        let config = try XCTUnwrap(T.layers(accepting: [.fileURL], in: host).first, "整个窗口一个收文件的落点")
        XCTAssertEqual(config.convert(config.bounds, to: nil).size, host.bounds.size, "落点铺满整个窗口")

        // 拖进一份 SSH 配置：落在没有别的落点的地方（侧栏底部）由它接。配置里不写 Host，
        // 收下之后解析不出主机、不打开导入向导（测试宿主里不开窗口），只看落点接没接。
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("config")
        try Data("# 没有主机\n".utf8).write(to: file)
        let pasteboard = T.pasteboard(self, objects: [file as NSURL])
        let corner = config.convert(NSPoint(x: 20, y: config.bounds.height - 12), to: nil)
        XCTAssertTrue(AppKitDropProbe.destination(in: window, at: corner, pasteboard: pasteboard) === config)
        XCTAssertEqual(T.drop(in: window, at: corner, pasteboard: pasteboard),
                       .init(operation: .copy, accepted: true), "和 `.onDrop(of:isTargeted:perform:)` 一样：.copy、收下")
    }
}
