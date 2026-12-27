import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// 欢迎窗口拖主机、拖分组的载荷（`WelcomeDragPayload`）。
///
/// 要钉住的失效：从别的 App 拖一段文字进来被当成拖主机；主机拖到终端、文本框里被当成粘贴。
@MainActor
final class WelcomeDragPayloadTests: XCTestCase {
    private func pasteboard(_ items: [any NSPasteboardWriting]) -> NSPasteboard {
        DropLayerTesting.pasteboard(self, objects: items)
    }

    func testPayloadsCarryOnlyTheirOwnType() {
        XCTAssertEqual(WelcomeDragPayload.hostItem(UUID()).types, [.welcomeHost])
        XCTAssertEqual(WelcomeDragPayload.groupItem().types, [.welcomeGroup])
    }

    func testHostIDRoundTrip() {
        let id = UUID()
        XCTAssertEqual(WelcomeDragPayload.hostID(in: pasteboard([WelcomeDragPayload.hostItem(id)])), id)
    }

    func testTextAndGroupsAreNotHosts() {
        XCTAssertNil(WelcomeDragPayload.hostID(in: pasteboard([UUID().uuidString as NSString])), "文字里碰巧是一个 UUID 也不算")
        XCTAssertNil(WelcomeDragPayload.hostID(in: pasteboard([WelcomeDragPayload.groupItem()])))
    }

    /// 专属类型必须在 Info.plist 里登记（`exportedAs:` 的要求），否则 LaunchServices 运行时报警告、类型也不可靠。
    func testTypesAreDeclaredInInfoPlist() throws {
        let root = testRepoRoot()
        let plist = try String(contentsOf: root.appendingPathComponent("Info.plist"), encoding: .utf8)
        XCTAssertTrue(plist.contains("<string>\(UTType.utermWelcomeHost.identifier)</string>"))
        XCTAssertTrue(plist.contains("<string>\(UTType.utermWelcomeGroup.identifier)</string>"))
    }
}
