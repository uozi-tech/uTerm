import AppKit
import SwiftData
import SwiftUI
import UAppKitBridge
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// 分组管理窗口里拖动分组排序：落点是 AppKit 的落点层，不是 SwiftUI 的 `.onDrop`（松手后要多等约 300ms
/// 才结束拖动，被拖的那一行停在原地）。套路见 `DropLayerTesting`。
@MainActor
final class GroupReorderDropLayerTests: XCTestCase {
    private typealias T = DropLayerTesting

    private func groups(in session: UICatalogStage.Session, _ names: [String]) throws -> [ServerGroup] {
        let groups = names.enumerated().map { index, name in
            ServerGroup(name: name, colorHex: ServerGroup.palette[index % ServerGroup.palette.count], sortOrder: index)
        }
        groups.forEach(session.context.insert)
        try session.context.save()
        return groups
    }

    func testGroupsManagerHasNoSwiftUIDropTargets() throws {
        let session = try UICatalogStage().session(hosts: false)
        _ = try groups(in: session, ["alpha", "beta", "gamma"])
        let (window, host) = T.host(session.wrap(GroupsManagerView()), size: NSSize(width: 760, height: 520))
        defer { T.close(window) }
        T.assertNoSwiftUIDropTargets(in: host)
        XCTAssertEqual(T.layers(accepting: [.text], in: host).count, 3, "每个分组一个落点")
    }

    func testDraggingAGroupOntoAnotherRowMovesIt() throws {
        let session = try UICatalogStage().session(hosts: false)
        let groups = try groups(in: session, ["alpha", "beta", "gamma"])
        final class Box { var dragging: PersistentIdentifier?; var moves: [(PersistentIdentifier, PersistentIdentifier)] = [] }
        let box = Box()
        let binding = Binding(get: { box.dragging }, set: { box.dragging = $0 })
        let rows = VStack(spacing: 0) {
            ForEach(groups, id: \.persistentModelID) { group in
                Text(group.name)
                    .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30)
                    .modifier(GroupRowDragModifier(enabled: true, groupID: group.persistentModelID,
                                                   draggingID: binding,
                                                   onMove: { box.moves.append(($0, $1)) }))
            }
            Spacer()
        }
        let (window, host) = T.host(rows, size: NSSize(width: 300, height: 200))
        defer { T.close(window) }

        T.assertNoSwiftUIDropTargets(in: host)
        let layers = T.layers(accepting: [.text], in: host)
            .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        XCTAssertEqual(layers.count, 3)

        // 拖着 alpha（拖拽源写的是一段文字）进 gamma 那一行：进入就挪，松手清掉在拖的那个。
        box.dragging = groups[0].persistentModelID
        let pasteboard = T.pasteboard(self, objects: ["group" as NSString])
        XCTAssertEqual(T.drop(in: window, at: T.point(in: layers[2]), pasteboard: pasteboard,
                                            expecting: layers[2]),
                       .init(operation: .move, accepted: true))
        XCTAssertEqual(box.moves.map(\.0), [groups[0].persistentModelID])
        XCTAssertEqual(box.moves.map(\.1), [groups[2].persistentModelID])
        XCTAssertNil(box.dragging)

        // 拖到自己那一行上：不挪。
        box.dragging = groups[1].persistentModelID
        _ = T.drop(in: window, at: T.point(in: layers[1]), pasteboard: pasteboard, expecting: layers[1])
        XCTAssertEqual(box.moves.count, 1)
    }
}
