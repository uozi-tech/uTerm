import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 被盖住的层不跟着系统的 scene 变化重排（`mFreezesWhenCovered`）。
///
/// 实机（iPhone Duo，2026-12-04）：离开 App 时系统拍快照，把窗口转向、换深浅色，每一遍整棵界面重排约 1.5 秒，
/// 连着五到八遍，其间切回来界面完全不动。拆开量，大半花在看不见的层上。被盖住时保持原来的尺寸与环境，露出来再跟上。
/// 外观与尺寸类别在这里走系统那条路（UIKit 的 trait），不用 `.environment(\.colorScheme, …)` 明写——明写的钉不住，
/// 见 `MCoveredFreeze` 的说明。
@MainActor
final class MCoveredFreezeTests: XCTestCase {
    @Observable
    final class Stage {
        var size = CGSize(width: 400, height: 300)
        var chrome = MChromeGeometry()
        var covered = false
    }

    /// 里面那一层看到的：每次尺寸、外观、尺寸类别、几何变了记一笔。
    @Observable
    final class Witness {
        @ObservationIgnored var sizes: [CGSize] = []
        @ObservationIgnored var schemes: [ColorScheme] = []
        @ObservationIgnored var sizeClasses: [UserInterfaceSizeClass?] = []
        @ObservationIgnored var chromeWidths: [CGFloat] = []
        @ObservationIgnored var appearances = 0
        @ObservationIgnored var disappearances = 0
    }

    private struct Layer: View {
        let witness: Witness
        @Environment(\.colorScheme) private var scheme
        @Environment(\.horizontalSizeClass) private var sizeClass
        @Environment(\.mChrome) private var chrome
        @State private var taps = 0

        var body: some View {
            Color.clear
                .onGeometryChange(for: CGSize.self) { $0.size } action: { witness.sizes.append($0) }
                .onChange(of: scheme, initial: true) { _, value in witness.schemes.append(value) }
                .onChange(of: sizeClass, initial: true) { _, value in witness.sizeClasses.append(value) }
                .onChange(of: chrome.root.width, initial: true) { _, value in witness.chromeWidths.append(value) }
                .onAppear { witness.appearances += 1 }
                .onDisappear { witness.disappearances += 1 }
        }
    }

    private struct Harness: View {
        let stage: Stage
        let witness: Witness

        var body: some View {
            ZStack {
                Layer(witness: witness)
                    .mFreezesWhenCovered(stage.covered)
                // 兄弟层：被冻住的那一层不能把容器撑大、挤歪它。
                Color.clear
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { siblingSizes.append($0) }
            }
            .frame(width: stage.size.width, height: stage.size.height)
            .environment(\.mChrome, stage.chrome)
            .frame(width: 900, height: 900, alignment: .topLeading)
        }
    }

    nonisolated(unsafe) private static var siblingSizes: [CGSize] = []

    private func settle(_ host: UIViewController) async {
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        CATransaction.flush()
        try? await Task.sleep(for: .milliseconds(80))
        host.view.layoutIfNeeded()
    }

    /// 外观与尺寸类别走系统那条路（UIKit 的 trait），和转向、换深浅色时一样。
    private func apply(_ scheme: ColorScheme, _ sizeClass: UserInterfaceSizeClass, to host: UIViewController) {
        host.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        host.traitOverrides.horizontalSizeClass = sizeClass == .compact ? .compact : .regular
    }

    private func mount(covered: Bool = false) async -> (Stage, Witness, UIViewController) {
        Self.siblingSizes = []
        let stage = Stage(), witness = Witness()
        stage.covered = covered
        let (_, host) = MobileProbeWindow.make(size: CGSize(width: 900, height: 900),
                                               rootView: Harness(stage: stage, witness: witness))
        apply(.light, .regular, to: host)
        await settle(host)
        return (stage, witness, host)
    }

    private func chrome(width: CGFloat) -> MChromeGeometry {
        MChromeGeometry(root: CGRect(x: 0, y: 0, width: width, height: 300))
    }

    /// 没被盖住：和不挂这个修饰符一样，尺寸、外观、尺寸类别、几何都跟。
    func testUncoveredLayerFollowsEveryChange() async {
        defer { MobileProbeWindow.closeAll() }
        let (stage, witness, host) = await mount()
        XCTAssertEqual(witness.sizes.last, CGSize(width: 400, height: 300))
        stage.size = CGSize(width: 300, height: 400)
        apply(.dark, .compact, to: host)
        stage.chrome = chrome(width: 300)
        await settle(host)
        XCTAssertEqual(witness.sizes.last, CGSize(width: 300, height: 400))
        XCTAssertEqual(witness.schemes.last, .dark)
        XCTAssertEqual(witness.sizeClasses.last, .compact)
        XCTAssertEqual(witness.chromeWidths.last, 300)
    }

    /// 被盖住：转向（尺寸、尺寸类别、几何）、换深浅色，里面那一层一样都看不到；兄弟层照常跟着容器。
    func testCoveredLayerSeesNothingOfScenePasses() async {
        defer { MobileProbeWindow.closeAll() }
        let (stage, witness, host) = await mount()
        stage.covered = true
        await settle(host)
        let sizes = witness.sizes.count, schemes = witness.schemes.count
        let classes = witness.sizeClasses.count, chromes = witness.chromeWidths.count

        for (size, scheme, sizeClass) in [(CGSize(width: 300, height: 400), ColorScheme.dark, UserInterfaceSizeClass.compact),
                                          (CGSize(width: 400, height: 300), .light, .regular),
                                          (CGSize(width: 250, height: 500), .dark, .compact)] {
            stage.size = size
            apply(scheme, sizeClass, to: host)
            stage.chrome = chrome(width: size.width)
            await settle(host)
        }
        XCTAssertEqual(witness.sizes.count, sizes, "被盖住时不重排：\(witness.sizes)")
        XCTAssertEqual(witness.schemes.count, schemes, "被盖住时不换外观：\(witness.schemes)")
        XCTAssertEqual(witness.sizeClasses.count, classes, "被盖住时不换尺寸类别")
        XCTAssertEqual(witness.chromeWidths.count, chromes, "被盖住时不收新的系统几何")
        XCTAssertEqual(Self.siblingSizes.last, CGSize(width: 250, height: 500), "兄弟层跟着容器，不被冻住的那一层撑大")
        XCTAssertEqual(witness.disappearances, 0, "冻住不是卸掉：视图一直挂着")
    }

    /// 露出来：马上跟上此刻的尺寸、外观、尺寸类别、几何；视图没重建（出现只算一次）。
    func testUncoveringCatchesUpWithoutRebuilding() async {
        defer { MobileProbeWindow.closeAll() }
        let (stage, witness, host) = await mount()
        stage.covered = true
        await settle(host)
        stage.size = CGSize(width: 250, height: 500)
        apply(.dark, .compact, to: host)
        stage.chrome = chrome(width: 250)
        await settle(host)
        stage.covered = false
        await settle(host)
        XCTAssertEqual(witness.sizes.last, CGSize(width: 250, height: 500))
        XCTAssertEqual(witness.schemes.last, .dark)
        XCTAssertEqual(witness.sizeClasses.last, .compact)
        XCTAssertEqual(witness.chromeWidths.last, 250)
        XCTAssertEqual(witness.appearances, 1)
        XCTAssertEqual(witness.disappearances, 0)
    }

    /// 一挂上就是被盖住的（记录在终端下面打开）：按第一次排到的尺寸定住，之后不跟。
    func testLayerMountedCoveredHoldsItsFirstSize() async {
        defer { MobileProbeWindow.closeAll() }
        let (stage, witness, host) = await mount(covered: true)
        XCTAssertEqual(witness.sizes.last, CGSize(width: 400, height: 300))
        let sizes = witness.sizes.count
        stage.size = CGSize(width: 300, height: 400)
        await settle(host)
        XCTAssertEqual(witness.sizes.count, sizes)
        stage.covered = false
        await settle(host)
        XCTAssertEqual(witness.sizes.last, CGSize(width: 300, height: 400))
    }
}
