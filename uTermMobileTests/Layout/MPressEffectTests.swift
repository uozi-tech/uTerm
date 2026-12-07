import SwiftUI
import XCTest
@testable import uTermMobile

/// 按压反馈（`MPressStyle` 的画面部分）只管缩放和变淡，不接手同一拍里这枚键的位置变化。
@MainActor
final class MPressEffectTests: XCTestCase {
    private struct Harness: View {
        static let color = Color(red: 1, green: 0, blue: 1)
        static let side: CGFloat = 40
        static let drop: CGFloat = 300
        var pressed: Bool
        var moved: Bool

        var body: some View {
            Self.color
                .frame(width: Self.side, height: Self.side)
                .modifier(MPressEffect(pressed: pressed))
                .padding(.top, moved ? Self.drop : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    /// 松手和挪位置落在同一次更新里：位置不带动画，一步到位。
    /// 用户实测（Duo，2026-12-07）：点键盘钮收键盘，键盘钮比别的键降得慢。按压反馈用 `.animation(_:value:)` 时，
    /// 松手那一拍里这枚键的位置变化也按按压的弹簧走，而别的键按键盘那段动画走。
    func testReleasingDoesNotAnimateTheKeysOwnMove() async throws {
        defer { MobileProbeWindow.closeAll() }
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 200, height: 400),
                                                    rootView: Harness(pressed: true, moved: false))
        try await Task.sleep(for: .milliseconds(500))
        func allLayers(_ layer: CALayer) -> [CALayer] { [layer] + (layer.sublayers ?? []).flatMap(allLayers) }
        let key = try XCTUnwrap(allLayers(host.view.layer).first { layer in
            guard abs(layer.bounds.width - Harness.side) < 1, let c = layer.backgroundColor?.components, c.count >= 3
            else { return false }
            return abs(c[0] - 1) < 0.05 && abs(c[1]) < 0.05 && abs(c[2] - 1) < 0.05
        }, "没找到那枚键")
        func centerY() -> CGFloat {
            let from = key.presentation() ?? key
            return from.convert(CGPoint(x: from.bounds.midX, y: from.bounds.midY),
                                to: window.layer.presentation() ?? window.layer).y
        }
        let start = centerY()

        host.rootView = Harness(pressed: false, moved: true)
        var path: [CGFloat] = []
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(8))
            path.append(centerY())
        }
        let end = centerY()
        // 60ms 之后还在半路上的拍数（按压的弹簧要走 0.3 秒以上）。
        let midway = path.dropFirst(7).filter { abs($0 - end) > 4 && abs($0 - start) > 4 }
        print("PRESS-EFFECT start=\(start) end=\(end) midway=\(midway.count) "
              + "path=\(path.prefix(24).map { String(format: "%.0f", $0) }.joined(separator: " "))")
        XCTAssertEqual(end - start, Harness.drop, accuracy: 3, "没挪到位")
        XCTAssertTrue(midway.isEmpty, "位置跟着按压的弹簧动了 \(midway.count) 拍")
    }
}
