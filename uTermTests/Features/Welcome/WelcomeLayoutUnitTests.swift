import AppKit
import UDesignKit
import XCTest
@testable import uTerm

final class WelcomeNewGroupPromptTests: XCTestCase {
    func testNewGroupPromptAvoidsBlockingAppKitModal() throws {
        let source = try String(contentsOf: repoRoot.appendingPathComponent(
            "uTerm/Features/Welcome/Views/WelcomeView.swift"
        ), encoding: .utf8)

        XCTAssertFalse(source.contains("runModal()"))
        XCTAssertTrue(source.contains("NewGroupPromptSheet"))
    }

    func testNewGroupPromptDoesNotAutofocusInput() throws {
        let source = try String(contentsOf: repoRoot.appendingPathComponent(
            "uTerm/Features/Welcome/Views/WelcomeView.swift"
        ), encoding: .utf8)

        XCTAssertFalse(source.contains("autoFocus: true"))
    }

    private var repoRoot: URL {
        testRepoRoot()
    }
}

/// 欢迎窗口的内容要装得进最小的窗口（720 × 480）。
@MainActor
final class WelcomeWindowLayoutTests: XCTestCase {
    /// 第一次打开、还没有主机时走空态，这是每个新用户看到的第一屏。
    func testEmptyStateFitsMinimumWindow() {
        let empty = EmptyServersState(onNewServer: {})
        _ = WelcomeFixture.mount(empty, size: NSSize(width: 720 - 224, height: 480 - WelcomeHeader.height), self)
        for view in WelcomeFixture.views(NSControl.self, in: empty) {
            XCTAssertTrue(empty.bounds.contains(view.convert(view.bounds, to: empty)), "\(view) 顶出了空态")
        }
    }

    /// 工具栏的控件等高、不出界，窄的时候让的是搜索框。
    func testToolbarFitsAndControlsShareAHeight() throws {
        let model = try WelcomeFixture.model()
        for width in [CGFloat(720), 1000, 1800] {
            let header = WelcomeHeader(model: model)
            _ = WelcomeFixture.mount(header, size: NSSize(width: width, height: WelcomeHeader.height), self)
            let buttons = WelcomeFixture.views(UDButtonView.self, in: header)
            XCTAssertEqual(buttons.count, 4)
            for button in buttons {
                let frame = button.convert(button.bounds, to: header)
                XCTAssertLessThanOrEqual(frame.maxX, width - 7.5)
                XCTAssertGreaterThanOrEqual(frame.width, button.intrinsicContentSize.width - 0.5, "\(button.title) 被压窄")
                XCTAssertEqual(frame.height, 32, accuracy: 0.5)
            }
        }
    }
}
