import AppKit
import UDesignKit
import XCTest
@testable import uTerm

@MainActor
final class WelcomeEqualPaddingLayoutTests: XCTestCase {
    func testServerListRowsDoNotAddOuterGutterOrGap() {
        XCTAssertEqual(ServerListLayout.contentPadding, 0)
        XCTAssertEqual(ServerListLayout.rowSpacing, 0)
    }

    /// 行首的头像离左边、上边、下边一样远。
    func testServerRowUsesEqualEdgePadding() throws {
        XCTAssertEqual(ServerRowLayout.contentPadding, UD.Space.xl)
        let row = ServerRow()
        row.show(.init(profile: WelcomeServerListCostTests.makeProfiles(count: 1, groups: 0)[0]))
        _ = WelcomeFixture.mount(row, size: NSSize(width: 460, height: ServerRowLayout.height), self)
        let avatar = try XCTUnwrap(WelcomeFixture.views(HostAvatarView.self, in: row).first)
        XCTAssertEqual(avatar.convert(avatar.bounds, to: row).minX, ServerRowLayout.contentPadding, accuracy: 0.5)
    }

    /// 分组标签用分组自己的颜色，没有分组时是中性的。
    func testRowsTakeTheirGroupColor() throws {
        let model = try WelcomeFixture.model(hosts: 2, groups: 1)
        XCTAssertNotNil(model.groupColors["group-0"])
        XCTAssertNil(model.groupColors["没有这组"])
    }

    func testServerFormInfoCardUsesEqualEdgePadding() {
        XCTAssertEqual(ServerFormLayout.infoCardPadding, UD.Space.lg)
    }
}
