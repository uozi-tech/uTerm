import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 远程桌面顶栏与窗口模式顶部的让位：灵动岛活动抬高 `safeAreaInsets.top` 时不把画布压矮，
/// 同时两端按钮仍避开屏幕圆角、普通 iPhone 竖握仍避开常驻顶边物理开孔。
@MainActor
final class RemoteDesktopTopInsetsTests: XCTestCase {

    // MARK: - iPhone Duo 各姿态（灵动岛活动不影响高度）

    func testDuoUnfoldedLandscapeIgnoresDynamicTopSafeArea() {
        let screen = CGSize(width: 951, height: 669)
        let idle = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: screen,
            safe: UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 0),
            topCorners: (55, 55), hasVerticalBar: false
        )
        let liveActivity = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: screen,
            safe: UIEdgeInsets(top: 61, left: 0, bottom: 0, right: 0),
            topCorners: (55, 55), hasVerticalBar: false
        )
        let expanded = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: screen,
            safe: UIEdgeInsets(top: 82, left: 0, bottom: 0, right: 0),
            topCorners: (55, 55), hasVerticalBar: false
        )
        XCTAssertEqual(idle.bar, EdgeInsets(top: 16, leading: 24, bottom: 0, trailing: 24))
        XCTAssertEqual(idle.windowTop, 0)
        XCTAssertEqual(liveActivity, idle, "灵动岛活动时顶栏和窗口模式高度都不应改变")
        XCTAssertEqual(expanded, idle)
    }

    func testDuoUnfoldedPortraitIgnoresDynamicTopSafeArea() {
        let screen = CGSize(width: 669, height: 951)
        let idle = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: screen,
            safe: UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 0),
            topCorners: (55, 55), hasVerticalBar: false
        )
        let liveActivity = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: screen,
            safe: UIEdgeInsets(top: 82, left: 0, bottom: 20, right: 0),
            topCorners: (55, 55), hasVerticalBar: false
        )
        XCTAssertEqual(idle.bar.top, 16)
        XCTAssertEqual(idle.windowTop, 0)
        XCTAssertEqual(liveActivity, idle)
    }

    func testDuoFoldedPosturesIgnoreTopSafeAreaAndKeepSideClearance() {
        let portrait = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: CGSize(width: 466, height: 678),
            safe: UIEdgeInsets(top: 61, left: 0, bottom: 34, right: 84),
            topCorners: (55, 55), hasVerticalBar: true
        )
        XCTAssertEqual(portrait.bar, EdgeInsets(top: 16, leading: 24, bottom: 0, trailing: 84))
        XCTAssertEqual(portrait.windowTop, 0)

        let landscape = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: CGSize(width: 678, height: 466),
            safe: UIEdgeInsets(top: 61, left: 84, bottom: 21, right: 0),
            topCorners: (55, 55), hasVerticalBar: true
        )
        XCTAssertEqual(landscape.bar, EdgeInsets(top: 16, leading: 84, bottom: 0, trailing: 24))
        XCTAssertEqual(landscape.windowTop, 0)
    }

    func testDuoSplitViewUsesPhysicalScreenAndAsymmetricCorners() {
        // Duo 内屏分屏左格：物理屏幕仍是 951×669，左上角有圆角 55、右上角贴分屏线为 0。
        let splitLeft = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: CGSize(width: 951, height: 669),
            safe: UIEdgeInsets(top: 82, left: 0, bottom: 20, right: 0),
            topCorners: (55, 0), hasVerticalBar: false
        )
        XCTAssertEqual(splitLeft.bar, EdgeInsets(top: 16, leading: 24, bottom: 0, trailing: 14))
        XCTAssertEqual(splitLeft.windowTop, 0)
    }

    // MARK: - 普通 iPhone 与 iPad

    func testStandardIPhoneLandscapeIgnoresDynamicTopSafeArea() {
        let idle = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: CGSize(width: 874, height: 402),
            safe: UIEdgeInsets(top: 0, left: 62, bottom: 21, right: 62),
            topCorners: (62, 62), hasVerticalBar: false
        )
        let active = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: CGSize(width: 874, height: 402),
            safe: UIEdgeInsets(top: 62, left: 62, bottom: 21, right: 62),
            topCorners: (62, 62), hasVerticalBar: false
        )
        XCTAssertEqual(idle.bar, EdgeInsets(top: 18, leading: 62, bottom: 0, trailing: 62))
        XCTAssertEqual(idle.windowTop, 0)
        XCTAssertEqual(active, idle)
    }

    func testStandardIPhonePortraitKeepsPhysicalCutoutAndCapsExpansion() {
        let portrait18Pro = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: CGSize(width: 402, height: 874),
            safe: UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0),
            topCorners: (62, 62), hasVerticalBar: false
        )
        XCTAssertEqual(portrait18Pro.bar, EdgeInsets(top: 62, leading: 26, bottom: 0, trailing: 26))
        XCTAssertEqual(portrait18Pro.windowTop, 62)

        // 若灵动岛活动在竖握下把 safe.top 抬得超过物理开孔上限，也不继续压矮画布。
        let expanded = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: CGSize(width: 402, height: 874),
            safe: UIEdgeInsets(top: 88, left: 0, bottom: 34, right: 0),
            topCorners: (62, 62), hasVerticalBar: false
        )
        XCTAssertEqual(expanded, portrait18Pro)

        let notch = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: CGSize(width: 390, height: 844),
            safe: UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0),
            topCorners: (47.33, 47.33), hasVerticalBar: false
        )
        XCTAssertEqual(notch.bar.top, 47)
        XCTAssertEqual(notch.windowTop, 47)
    }

    func testSquarePhoneAndIPadIgnoreTopSafeArea() {
        let se = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: CGSize(width: 375, height: 667),
            safe: UIEdgeInsets(top: 20, left: 0, bottom: 0, right: 0),
            topCorners: (0, 0), hasVerticalBar: false
        )
        XCTAssertEqual(se.bar, EdgeInsets(top: 6, leading: 14, bottom: 0, trailing: 14))
        XCTAssertEqual(se.windowTop, 0)

        let ipad = RemoteDesktopTopInsets.compute(
            idiom: .pad, screen: CGSize(width: 1032, height: 1376),
            safe: UIEdgeInsets(top: 32, left: 0, bottom: 20, right: 0),
            topCorners: (18, 18), hasVerticalBar: false
        )
        XCTAssertEqual(ipad.bar, EdgeInsets(top: 6, leading: 14, bottom: 0, trailing: 14))
        XCTAssertEqual(ipad.windowTop, 0)
    }

    func testPreIOS26Fallback() {
        let landscape = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: CGSize(width: 852, height: 393),
            safe: UIEdgeInsets(top: 59, left: 59, bottom: 21, right: 59),
            topCorners: nil, hasVerticalBar: false
        )
        XCTAssertEqual(landscape.bar, EdgeInsets(top: 14, leading: 59, bottom: 0, trailing: 59))
        XCTAssertEqual(landscape.windowTop, 0)

        let portrait = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: CGSize(width: 393, height: 852),
            safe: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0),
            topCorners: nil, hasVerticalBar: false
        )
        XCTAssertEqual(portrait.bar, EdgeInsets(top: 59, leading: 24, bottom: 0, trailing: 24))
        XCTAssertEqual(portrait.windowTop, 59)

        // 直角屏（无底部 Home 条安全区）在旧系统也不当作顶边物理开孔。
        let se = RemoteDesktopTopInsets.compute(
            idiom: .phone, screen: CGSize(width: 375, height: 667),
            safe: UIEdgeInsets(top: 20, left: 0, bottom: 0, right: 0),
            topCorners: nil, hasVerticalBar: false
        )
        XCTAssertEqual(se.bar.top, 14)
        XCTAssertEqual(se.windowTop, 0)
    }

    // MARK: - 圆角几何校验

    /// 所有常见圆角半径下，顶栏两端按钮（圆角 8pt）的外顶角都完整落在屏幕圆弧之内。
    func testBarEndButtonsClearTopScreenCorners() {
        let r = RemoteDesktopTopInsets.buttonCorner
        for radius: CGFloat in [18, 39, 47.33, 55, 62] {
            let top = RemoteDesktopTopInsets.cornerTop(radius: radius)
            let side = RemoteDesktopTopInsets.cornerSide(radius: radius)
            let dx = max(0, radius - (side + r))
            let dy = max(0, radius - (top + r))
            let clearance = (radius - r) - hypot(dx, dy)
            XCTAssertGreaterThanOrEqual(clearance, 5.5,
                                        "R=\(radius) 时按钮外角离屏幕圆弧只剩 \(clearance)pt（top=\(top), side=\(side)）")
        }
    }

    // MARK: - 模拟器实机探针

    /// 在真实窗口里验证状态栏隐藏下的安全区与同心圆角读数。
    func testSimulatorConcentricAndSafeAreaProbe() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("iOS 26 才有 containerConcentric") }
        defer { MobileProbeWindow.closeAll() }
        let (window, host) = MobileProbeWindow.make(
            placement: .visibleOnScreen,
            rootView: Color.black.ignoresSafeArea().statusBarHidden(true)
        )
        host.safeAreaRegions = .all
        try await Task.sleep(for: .milliseconds(300))

        let concentric = UIView(frame: window.bounds)
        concentric.cornerConfiguration = .corners(radius: .containerConcentric())
        window.addSubview(concentric)
        defer { concentric.removeFromSuperview() }
        window.layoutIfNeeded()

        let topLeft = concentric.effectiveRadius(corner: .topLeft)
        let topRight = concentric.effectiveRadius(corner: .topRight)
        let safe = window.safeAreaInsets
        let screen = window.screen.bounds.size
        let result = RemoteDesktopTopInsets.compute(
            idiom: window.traitCollection.userInterfaceIdiom,
            screen: screen,
            safe: safe,
            topCorners: (topLeft, topRight),
            hasVerticalBar: false
        )
        print("REMOTE-TOP-INSETS screen=\(screen) safe=\(safe) topCorners=(\(topLeft),\(topRight)) result=\(result)")
        XCTAssertGreaterThan(result.bar.top, 0)
    }
}
