import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// 欢迎窗口拖主机 / 拖分组的载荷与落点判定（`WelcomeDragPayload`）。
///
/// 要钉住的失效：拖一台主机到别处或按 Esc 取消（`.onDrag` 没有结束回调，`draggingProfileID` 还留着），之后从别的 App
/// 拖一段文字进来，列表把它当成拖主机重排一次、侧栏把那台主机移进分组。
@MainActor
final class WelcomeDragPayloadTests: XCTestCase {

    private final class Log { var items: [String] = [] }

    private func conforms(_ types: Set<UTType>) -> ([UTType]) -> Bool {
        { wanted in wanted.contains { want in types.contains { $0.conforms(to: want) } } }
    }

    // MARK: - 落点判定

    func testTextFromAnotherAppIsRejectedEvenWithStaleHostID() {
        // 别的 App 拖进来的文字：只有 .plainText / .utf8PlainText，没有我们的专属类型。
        let text = conforms([.plainText, .utf8PlainText])
        XCTAssertNil(WelcomeDragPayload.kind(conforms: text, draggingHost: true, draggingGroup: false))
        XCTAssertNil(WelcomeDragPayload.kind(conforms: text, draggingHost: false, draggingGroup: true))
        XCTAssertNil(WelcomeDragPayload.kind(conforms: text, draggingHost: true, draggingGroup: true))
    }

    func testHostPayloadNeedsAnInProgressHostDrag() {
        let host = conforms([.utermWelcomeHost])
        XCTAssertEqual(WelcomeDragPayload.kind(conforms: host, draggingHost: true, draggingGroup: false), .host)
        // 只剩上一次拖分组留下的 ID：主机载荷不能拿它当分组拖动。
        XCTAssertNil(WelcomeDragPayload.kind(conforms: host, draggingHost: false, draggingGroup: true))
        XCTAssertNil(WelcomeDragPayload.kind(conforms: host, draggingHost: false, draggingGroup: false))
    }

    func testGroupPayloadNeedsAnInProgressGroupDrag() {
        let group = conforms([.utermWelcomeGroup])
        XCTAssertEqual(WelcomeDragPayload.kind(conforms: group, draggingHost: false, draggingGroup: true), .group)
        // 上一次拖主机取消留下的 ID：分组载荷不能被当成拖主机移进分组。
        XCTAssertNil(WelcomeDragPayload.kind(conforms: group, draggingHost: true, draggingGroup: false))
    }

    func testProvidersAdvertiseOnlyTheirOwnType() {
        let host = WelcomeDragPayload.hostProvider(UUID())
        XCTAssertTrue(host.hasItemConformingToTypeIdentifier(UTType.utermWelcomeHost.identifier))
        XCTAssertFalse(host.hasItemConformingToTypeIdentifier(UTType.utermWelcomeGroup.identifier))
        XCTAssertFalse(host.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                       "主机载荷别再带文字：拖到终端、文本框里会被当成粘贴")
        let group = WelcomeDragPayload.groupProvider()
        XCTAssertTrue(group.hasItemConformingToTypeIdentifier(UTType.utermWelcomeGroup.identifier))
        XCTAssertFalse(group.hasItemConformingToTypeIdentifier(UTType.utermWelcomeHost.identifier))
    }

    // MARK: - 载荷里的主机 ID

    func testHostIDRoundTrip() {
        let id = UUID()
        let exp = expectation(description: "load")
        WelcomeDragPayload.loadHostID(from: WelcomeDragPayload.hostProvider(id)) { loaded in
            XCTAssertEqual(loaded, id)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2)
    }

    func testLoadHostIDFromTextOrGroupPayloadIsNil() {
        let text = expectation(description: "text")
        WelcomeDragPayload.loadHostID(from: NSItemProvider(object: UUID().uuidString as NSString)) { loaded in
            XCTAssertNil(loaded, "文字里碰巧是一个 UUID 也不算主机载荷")
            text.fulfill()
        }
        let group = expectation(description: "group")
        WelcomeDragPayload.loadHostID(from: WelcomeDragPayload.groupProvider()) { loaded in
            XCTAssertNil(loaded)
            group.fulfill()
        }
        wait(for: [text, group], timeout: 2)
    }

    func testConfirmHostRunsOnlyForTheDraggedHost() async {
        let dragged = UUID()
        let log = Log()

        WelcomeDragPayload.confirmHost(dragged, in: [WelcomeDragPayload.hostProvider(dragged)]) {
            log.items.append("match")
        }
        // 留着的 ID 是上一次的那台，这次载荷里是另一台：不移。
        WelcomeDragPayload.confirmHost(dragged, in: [WelcomeDragPayload.hostProvider(UUID())]) {
            log.items.append("other")
        }
        WelcomeDragPayload.confirmHost(dragged, in: [NSItemProvider(object: dragged.uuidString as NSString)]) {
            log.items.append("text")
        }
        WelcomeDragPayload.confirmHost(dragged, in: []) { log.items.append("empty") }

        let deadline = Date().addingTimeInterval(2)
        while log.items.isEmpty, Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        // 再等一会儿，确认对不上的几个确实没来。
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(log.items, ["match"])
    }

    /// 专属类型必须在 Info.plist 里登记（`exportedAs:` 的要求），否则 LaunchServices 运行时报警告、类型也不可靠。
    func testTypesAreDeclaredInInfoPlist() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let plist = try String(contentsOf: root.appendingPathComponent("Info.plist"), encoding: .utf8)
        XCTAssertTrue(plist.contains("<string>\(UTType.utermWelcomeHost.identifier)</string>"))
        XCTAssertTrue(plist.contains("<string>\(UTType.utermWelcomeGroup.identifier)</string>"))
    }
}
