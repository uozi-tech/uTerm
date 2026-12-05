import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 连得快的连接看不到连接中页：露面（`revealDelay`）之前整页透明，底色也不先上。
///
/// 起因（2026-12 实机）：「连接成功的时候还是有一闪而过的页面」。旧写法只把内容推迟露面，不透明底色在发起连接的
/// 那一刻就淡入——复用连接（约 60ms）或点了已经连着的会话时，就是一层底色淡入又马上淡出。
///
/// 量法：把产品的 `ConnectingCoverView` 叠在纯红底上，读页面中心的像素是不是还是红的。
@MainActor
final class ConnectingCoverRevealTests: XCTestCase {
    private static let size = CGSize(width: 393, height: 852)

    private func mount(state: TerminalConnectionState, onFinish: @escaping () -> Void = {}) -> UIView {
        let host = ServerProfile()
        host.name = "REVEALPROBE"
        host.host = "10.31.0.102"
        host.username = "dev"
        let request = MConnectRequest(host: host, kind: .terminal, origin: .hosts)
        let controller = MobileTerminalController()
        controller.state = state
        request.terminal = controller
        let root = ZStack {
            Color(red: 1, green: 0, blue: 0)
            ConnectingCoverView(request: request, onFinish: onFinish, onCancel: {}, onRetry: {})
        }
        .environment(\.mAccent, M.accent)
        .frame(width: Self.size.width, height: Self.size.height)
        let (_, hosting) = MobileProbeWindow.make(size: Self.size, placement: .visibleOnScreen, rootView: root)
        hosting.view.layoutIfNeeded()
        return hosting.view
    }

    /// 页面中心那一点是不是底下的红色。
    private func centerIsBackdrop(_ view: UIView, name: String) -> Bool {
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        if let png = image.pngData() { _ = attachProbePNG(png, name: name) }
        guard let cg = image.cgImage else { return false }
        var pixel = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        let mid = CGPoint(x: CGFloat(cg.width) / 2, y: CGFloat(cg.height) / 2)
        // 从中心偏下一点取，避开进度环 / 主机名（露面后读到的应是底色，不是红）。
        ctx.draw(cg, in: CGRect(x: -mid.x, y: -mid.y + CGFloat(cg.height) / 4,
                                width: CGFloat(cg.width), height: CGFloat(cg.height)))
        return pixel[0] > 230 && pixel[1] < 30 && pixel[2] < 30
    }

    /// 连接中、还没到露面时间：下层透出来，看不到底色；过了露面时间才盖上。
    func testNothingShowsBeforeReveal() async throws {
        defer { MobileProbeWindow.closeAll() }
        let view = mount(state: .connecting)
        XCTAssertTrue(centerIsBackdrop(view, name: "cover-before-reveal"),
                      "露面之前连接中页就盖住了下层（连得快时这就是一闪而过的底色）")
        try await Task.sleep(for: .milliseconds(600))   // 过了露面延时（150ms）与淡入
        XCTAssertFalse(centerIsBackdrop(view, name: "cover-after-reveal"), "露面之后连接中页没盖住下层")
    }

    /// 点的是已经连着的会话：立即收尾，整页从头到尾都不可见。
    func testAlreadyConnectedFinishesWithoutShowing() async throws {
        defer { MobileProbeWindow.closeAll() }
        var finished = 0
        let view = mount(state: .connected) { finished += 1 }
        XCTAssertTrue(centerIsBackdrop(view, name: "cover-already-connected"), "已连着的会话也闪出了连接中页")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(finished, 1, "已连着的会话没有直接收尾")
        XCTAssertTrue(centerIsBackdrop(view, name: "cover-already-connected-later"),
                      "已连着的会话在收尾之后又露出了连接中页")
    }
}
