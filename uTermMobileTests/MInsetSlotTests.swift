import SwiftUI
import XCTest
@testable import uTermMobile

/// `MInsetRow` / `MInsetGroup` 的行尾、标题尾槽改成泛型之后，旧写法（`trailing: AnyView(…)`、`AnyView?`）
/// 与新写法（直接传视图、不传）都要能编、能放进视图树。编不过这个文件就说明调用处不再源码兼容。
@MainActor
final class MInsetSlotTests: XCTestCase {
    func testRowAcceptsNoTrailingAnyViewOptionalAndPlainView() {
        let none = MInsetRow(label: "a", chevron: true) {}
        XCTAssertNil(none.trailing)

        let erased = MInsetRow(label: "b", trailing: AnyView(Text(verbatim: "x")))
        XCTAssertNotNil(erased.trailing)

        let optional: AnyView? = nil
        let maybe = MInsetRow(icon: "key", label: "c", last: true, trailing: optional, onTap: {})
        XCTAssertNil(maybe.trailing)
        XCTAssertNotNil(maybe.onTap)

        let plain = MInsetRow(label: "d", trailing: Text(verbatim: "y"))
        XCTAssertNotNil(plain.trailing)
    }

    func testGroupAcceptsHeaderTrailingOrNone() {
        let plain = MInsetGroup(header: "h", footer: "f", lazy: true) { MInsetRow(label: "a") }
        XCTAssertNil(plain.headerTrailing)
        XCTAssertTrue(plain.lazy)

        let withAction = MInsetGroup(header: "h", headerTrailing: Text(verbatim: "t")) { EmptyView() }
        XCTAssertNotNil(withAction.headerTrailing)
        XCTAssertFalse(withAction.lazy)

        let erased = MInsetGroup(header: "h", headerTrailing: AnyView(Text(verbatim: "t"))) { EmptyView() }
        XCTAssertNotNil(erased.headerTrailing)
    }

    func testRowsRenderInsideAGroup() {
        let host = UIHostingController(rootView: MInsetGroup(header: "h") {
            MInsetRow(label: "a")
            MInsetRow(label: "b", trailing: MSwitch("b", on: .constant(true)))
        })
        host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
        host.view.layoutIfNeeded()
        XCTAssertGreaterThan(host.sizeThatFits(in: CGSize(width: 390, height: 1000)).height, 100)
    }
}
