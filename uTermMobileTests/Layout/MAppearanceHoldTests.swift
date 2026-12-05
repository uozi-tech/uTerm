import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 跟随系统外观的 App 在后台期间不跟着系统翻外观（`mPreferredColorScheme`）。
///
/// 实机（iPhone Duo，2026-12-04）：App 一进后台系统就为切换器拍快照，把外观翻过去再翻回来，每翻一次整棵界面重新解析一遍，
/// 马上切回来时界面卡住不动。系统那一层的外观在这里用窗口场景的 trait 模拟（`UIWindowScene.traitOverrides`），
/// 前后台用环境里的 `scenePhase`。
@MainActor
final class MAppearanceHoldTests: XCTestCase {
    @Observable
    final class Stage {
        var phase: ScenePhase = .active
        var preferred: ColorScheme?
    }

    @Observable
    final class Witness {
        @ObservationIgnored var schemes: [ColorScheme] = []
    }

    private struct Layer: View {
        let witness: Witness
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            Color.clear.onChange(of: scheme, initial: true) { _, value in witness.schemes.append(value) }
        }
    }

    private struct Harness: View {
        let stage: Stage
        let witness: Witness

        var body: some View {
            Layer(witness: witness)
                .mPreferredColorScheme(stage.preferred)
                .environment(\.scenePhase, stage.phase)
        }
    }

    private func settle(_ host: UIViewController) async {
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        CATransaction.flush()
        try? await Task.sleep(for: .milliseconds(120))
        host.view.layoutIfNeeded()
    }

    private func mount(preferred: ColorScheme? = nil) async throws -> (Stage, Witness, UIWindowScene, UIViewController) {
        let stage = Stage(), witness = Witness()
        stage.preferred = preferred
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 300, height: 300),
                                                    rootView: Harness(stage: stage, witness: witness))
        let scene = try XCTUnwrap(window.windowScene)
        scene.traitOverrides.userInterfaceStyle = .light
        addTeardownBlock { @MainActor in scene.traitOverrides.remove(UITraitUserInterfaceStyle.self) }
        await settle(host)
        return (stage, witness, scene, host)
    }

    /// 在前台：跟着系统外观走。
    func testForegroundFollowsSystemAppearance() async throws {
        defer { MobileProbeWindow.closeAll() }
        let (_, witness, scene, host) = try await mount()
        XCTAssertEqual(witness.schemes.last, .light)
        scene.traitOverrides.userInterfaceStyle = .dark
        await settle(host)
        XCTAssertEqual(witness.schemes.last, .dark)
    }

    /// 在后台：系统把外观翻过去再翻回来（拍切换器快照），界面一次也不跟。
    func testBackgroundIgnoresSystemAppearanceFlips() async throws {
        defer { MobileProbeWindow.closeAll() }
        let (stage, witness, scene, host) = try await mount()
        stage.phase = .background
        await settle(host)
        let seen = witness.schemes.count
        for style in [UIUserInterfaceStyle.dark, .light, .dark, .light] {
            scene.traitOverrides.userInterfaceStyle = style
            await settle(host)
        }
        XCTAssertEqual(witness.schemes.count, seen, "后台期间不跟着系统翻外观：\(witness.schemes)")
        XCTAssertEqual(witness.schemes.last, .light)
    }

    /// 后台期间系统外观真的变了：回前台时跟上。
    func testReturningToForegroundCatchesUp() async throws {
        defer { MobileProbeWindow.closeAll() }
        let (stage, witness, scene, host) = try await mount()
        stage.phase = .background
        await settle(host)
        scene.traitOverrides.userInterfaceStyle = .dark
        await settle(host)
        XCTAssertEqual(witness.schemes.last, .light, "还在后台：停在离开那一刻")
        stage.phase = .inactive
        await settle(host)
        XCTAssertEqual(witness.schemes.last, .dark, "回来：跟上此刻的系统外观")
        stage.phase = .active
        scene.traitOverrides.userInterfaceStyle = .light
        await settle(host)
        XCTAssertEqual(witness.schemes.last, .light, "之后照常跟随")
    }

    /// 设了深色 / 浅色：一直是偏好值，前后台都一样。
    func testExplicitPreferenceIsUnaffected() async throws {
        defer { MobileProbeWindow.closeAll() }
        let (stage, witness, scene, host) = try await mount(preferred: .dark)
        XCTAssertEqual(witness.schemes.last, .dark)
        // 挂上那一刻偏好还没经窗口生效，可能先记了一笔系统的浅色；之后不该再变。
        let seen = witness.schemes.count
        stage.phase = .background
        await settle(host)
        scene.traitOverrides.userInterfaceStyle = .dark
        await settle(host)
        scene.traitOverrides.userInterfaceStyle = .light
        await settle(host)
        stage.phase = .active
        await settle(host)
        XCTAssertEqual(witness.schemes.count, seen, "设了深色：前后台、系统怎么翻都不变：\(witness.schemes)")
        scene.traitOverrides.userInterfaceStyle = .dark
        await settle(host)
        stage.preferred = nil
        await settle(host)
        XCTAssertEqual(witness.schemes.last, .dark, "改回跟随系统：系统此刻是深色")
        scene.traitOverrides.userInterfaceStyle = .light
        await settle(host)
        XCTAssertEqual(witness.schemes.last, .light)
    }
}
