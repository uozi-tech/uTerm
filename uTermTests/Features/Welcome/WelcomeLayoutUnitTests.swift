import AppKit
import SwiftUI
import XCTest
@testable import uTerm

@MainActor
final class EmptyServersStateTests: XCTestCase {
    func test_promptCaretDoesNotUseBlinkingTimerState() {
        let view = EmptyServersState(onNewServer: {})
        let storedPropertyNames = Set(Mirror(reflecting: view).children.compactMap(\.label))

        XCTAssertFalse(storedPropertyNames.contains("_caretOn"))
        XCTAssertFalse(storedPropertyNames.contains("blink"))
    }
}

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

/// 欢迎窗口的内容要装得进窗口：SwiftUI 放不下时把内容上下对称地溢出，标题栏会被顶出窗口上沿，
/// 红绿灯却还在原位。
@MainActor
final class WelcomeWindowLayoutTests: XCTestCase {

    /// `WelcomeView` 的 `.frame(minHeight:)`。
    private let minimumWindowHeight: CGFloat = 480

    private func height<V: View>(of view: V) -> CGFloat {
        NSHostingView(rootView: view).fittingSize.height
    }

    /// 第一次打开、还没有主机时走空态，这是每个新用户看到的第一屏。
    func testEmptyStateFitsMinimumWindow() {
        let chrome = height(of: WelcomeTitleBar())
            + height(of: WelcomeToolbar(query: .constant(""), onOpenCode: {}, onNewLocalShell: {}, onNewServer: {}))
        let empty = height(of: EmptyServersState(onNewServer: {}))

        XCTAssertLessThanOrEqual(chrome + empty, minimumWindowHeight,
                                 "标题栏 + 工具栏 \(chrome)，空态 \(empty)")
    }
}
