import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 只看一个窗口时画布怎么摆：四周让开圆角和开孔，空处补窗口边缘的颜色，画面切成圆角；换回整块屏时全部撤掉。
@MainActor
final class RemoteDesktopWindowRoomCanvasTests: XCTestCase {
    private let screen = CGSize(width: 402, height: 874)
    private let insets = RemoteDesktopEdgeInsets(left: 0, top: 62, right: 0, bottom: 49)

    private func canvas(content: CGSize) -> RemoteDesktopCanvasView {
        let client = RemoteMacClient(macName: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let canvas = RemoteDesktopCanvasView(session: RemoteDesktopSession(client: client, maxWidth: 1206, maxHeight: 2622),
                                             keys: RemoteDesktopKeyState())
        canvas.frame = CGRect(origin: .zero, size: screen)
        canvas.updateContentSize(content)
        canvas.layoutIfNeeded()
        return canvas
    }

    func testWindowLeavesRoomAtBothEndsAndFillsThem() throws {
        let canvas = canvas(content: CGSize(width: 603, height: 1144))
        defer { canvas.teardown() }
        XCTAssertNil(canvas.windowEdgeFill)
        canvas.updateWindowInsets(insets)
        XCTAssertEqual(canvas.pictureFrame.minY, 62, accuracy: 0.7)
        XCTAssertEqual(screen.height - canvas.pictureFrame.maxY, 49, accuracy: 0.7)
        XCTAssertEqual(canvas.pictureFrame.width, 402, accuracy: 0.7, "短边铺满")
        let fill = try XCTUnwrap(canvas.windowEdgeFill)
        XCTAssertGreaterThan(fill.visible.minY, canvas.pictureFrame.minY, "描边收掉")
        XCTAssertLessThan(fill.visible.maxY, canvas.pictureFrame.maxY)
    }

    func testBackToTheWholeScreenRemovesEverything() {
        let canvas = canvas(content: CGSize(width: 603, height: 1311))
        defer { canvas.teardown() }
        let whole = canvas.pictureFrame
        canvas.updateWindowInsets(insets)
        XCTAssertNotEqual(canvas.pictureFrame, whole)
        canvas.updateWindowInsets(.zero)
        XCTAssertEqual(canvas.pictureFrame, whole)
        XCTAssertNil(canvas.windowEdgeFill)
    }

    /// 横握转 180°，屏幕大小和安全区都没变：岛换到了另一头，让得多的那边也要跟着换，两头加起来不变（窗口不用重调）。
    func testTurningUpsideDownInLandscapeMovesTheIslandSide() async throws {
        guard #available(iOS 27.1, *) else { throw XCTSkip("更早的系统不报开孔位置，两头都让") }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController
        var measured = RemoteDesktopEdgeInsets.zero
        window.rootViewController = UIHostingController(rootView: ScreenCornerInsetsReader(
            insets: .constant(.default), screen: .constant(nil),
            window: Binding(get: { measured }, set: { measured = $0 })).ignoresSafeArea())
        func turn(_ orientation: UIInterfaceOrientationMask) async throws -> RemoteDesktopEdgeInsets {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation))
            try await Task.sleep(for: .seconds(2.5))
            return measured
        }
        let first = try await turn(.landscapeRight)
        let second = try await turn(.landscapeLeft)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        window.rootViewController = original
        guard first.left != first.right else { throw XCTSkip("这台设备横握两头让得一样多：\(first)") }
        XCTAssertGreaterThan(first.left, first.right, "岛在左边")
        XCTAssertEqual(second, RemoteDesktopEdgeInsets(left: first.right, top: first.top, right: first.left, bottom: first.bottom))
    }
}
