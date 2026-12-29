import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 浮动胶囊展开后停在哪：按这台设备真实的安全区和摄像头开孔，竖握、两种横握、左右两侧、几种高度各展开收起一遍，
/// 核对它还贴着原来那一侧、没压到开孔，并各存一张图。
///
/// 跑法：`TEST_RUNNER_UTERM_ASSIST_SHOTS_DIR=/tmp/assist xcodebuild test … -only-testing:uTermMobileTests/RemoteDesktopFloatingControlsProbe`。
@MainActor
final class RemoteDesktopFloatingControlsProbe: XCTestCase {
    @Observable final class Model {
        var shown = false
        var insets = RemoteDesktopTopInsets.default
        var frame = CGRect.zero
        var bottom: CGFloat?
    }

    /// 和 `RemoteDesktopScreen` 里同样的摆法。
    private struct Host: View {
        @Bindable var model: Model

        var body: some View {
            LinearGradient(colors: [.white, .cyan], startPoint: .top, endPoint: .bottom)
                .overlay(alignment: .top) {
                    RemoteDesktopFloatingControls(
                        keyboardShown: false,
                        tools: ["xmark", "macwindow", "hand.tap", "speaker.slash"].map { .init(id: $0, symbol: $0, title: "关闭") {} },
                        menu: { AnyView(EmptyView()) },
                        cutouts: model.insets.cutouts,
                        toolsShown: $model.shown, onFrame: { model.frame = $0 }, toggleKeyboard: {})
                        .padding(.top, model.insets.bar.top)
                        .padding(.bottom, model.bottom ?? model.insets.bar.top)
                }
                .ignoresSafeArea()
                .background {
                    ScreenCornerInsetsReader(insets: $model.insets, screen: .constant(nil), window: .constant(.zero))
                        .ignoresSafeArea()
                }
                .statusBarHidden(true)
        }
    }

    private static func regions(in window: UIWindow) -> [CGRect] {
        guard #available(iOS 27.1, *) else { return [] }
        return window.reservedRegions(kind: .occlusion, options: .includeInactive).map(\.frame)
    }

    func testExpandedColumnStaysOnItsSide() async throws {
        guard let path = ProcessInfo.processInfo.environment["UTERM_ASSIST_SHOTS_DIR"] else { throw XCTSkip("只在手动截图时跑") }
        let dir = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController
        defer { window.rootViewController = original }
        let suite = "assist-probe-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        for (orientation, name) in [(UIInterfaceOrientationMask.portrait, "portrait"), (.landscapeRight, "landscapeRight"),
                                    (.landscapeLeft, "landscapeLeft")] {
            for x in [0.0, 1.0] {
                for y in [0.0, 0.5, 0.9] {
                    // 最后一种高度再试一次底下被键盘占掉一大截。
                    for keyboard in y == 0.9 ? [false, true] : [false] {
                        defaults.set(RemoteDesktopHUDPosition(x: x, y: y).rawValue, forKey: DefaultsKey.remoteDesktopAssistPosition)
                        let model = Model()
                        window.rootViewController = UIHostingController(rootView: Host(model: model).defaultAppStorage(defaults))
                        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation))
                        try await Task.sleep(for: .milliseconds(1800))
                        if keyboard { model.bottom = window.bounds.height * 0.5 }
                        try await Task.sleep(for: .milliseconds(200))
                        let collapsed = model.frame
                        var expanded = CGRect.zero
                        for round in 0..<3 {
                            model.shown = true
                            try await Task.sleep(for: .milliseconds(200))
                            if round > 0 { XCTAssertEqual(model.frame, expanded, "反复展开位置不变") }
                            expanded = model.frame
                            guard round < 2 else { break }
                            model.shown = false
                            try await Task.sleep(for: .milliseconds(200))
                            XCTAssertEqual(model.frame, collapsed, "收起回到原位")
                        }
                        let label = "\(name)-\(x == 0 ? "left" : "right")-\(y)\(keyboard ? "-keyboard" : "")"
                        let raw = Self.regions(in: window)
                        print("ASSIST \(label) 屏幕 \(window.bounds.size) 安全区 \(window.safeAreaInsets) 系统报 \(raw) 开孔 \(model.insets.cutouts) 收着 \(collapsed) 展开 \(expanded)")
                        XCTAssertTrue(window.bounds.contains(expanded), label)
                        XCTAssertFalse(model.insets.cutouts.contains { $0.intersects(expanded.insetBy(dx: 0.5, dy: 0.5)) }, "\(label) 压到开孔")
                        XCTAssertFalse(model.insets.cutouts.contains { $0.intersects(collapsed.insetBy(dx: 0.5, dy: 0.5)) }, "\(label) 收着压到开孔")
                        XCTAssertEqual(expanded.minX, collapsed.minX, accuracy: 0.5, "\(label) 展开时横向动了")
                        let gap = x == 0 ? expanded.minX : window.bounds.width - expanded.maxX
                        // 只有横握、开孔就在这一侧，而且上下都放不下整列时才往里让。
                        let beside = model.insets.cutouts.contains { x == 0 ? $0.midX < window.bounds.midX : $0.midX > window.bounds.midX }
                        XCTAssertLessThanOrEqual(gap, beside && window.bounds.width > window.bounds.height ? 71 : 6.5, "\(label) 没贴着边")
                        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                            UIColor.red.setStroke()
                            model.insets.cutouts.forEach { UIBezierPath(rect: $0).stroke() }
                        }
                        try XCTUnwrap(image.pngData()).write(to: dir.appendingPathComponent("\(label).png"))
                    }
                }
            }
        }
    }
}
