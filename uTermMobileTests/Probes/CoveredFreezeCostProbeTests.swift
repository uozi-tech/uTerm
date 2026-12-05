import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 真的换外观（UIKit trait）、真的变尺寸时，一层文字很多的内容（400 行、每行两段）要花多少主线程：
/// 看得见 / 盖住不冻结 / 盖住并冻结（`mFreezesWhenCovered`）。只打印读数，不设门槛。
///
/// 模拟器（iPhone 18 Pro Max，2026-12-05）：看得见或盖住不冻结，换一次外观约 190–260 ms、变一次宽约 60–100 ms；
/// 冻结后换外观约 12 ms、变宽约 2 ms。只钉 `colorScheme`、尺寸类别几个键时换外观仍是约 200 ms。
@MainActor
final class CoveredFreezeCostProbeTests: XCTestCase {
    @Observable
    final class Stage {
        var covered = false
        var width: CGFloat = 400
        var phase: ScenePhase = .active
        var accent: Color = .blue
        var preferred: ColorScheme?
    }

    private struct Rows: View {
        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(0 ..< 400, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("第 \(index) 行：go test ./internal/order/... 通过，用时 1.42 秒，覆盖率 83%")
                                .font(M.sans(15)).foregroundStyle(M.text)
                            Text("这一行是说明文字，长一点好折行。The quick brown fox jumps over the lazy dog, twice.")
                                .font(M.sans(13)).foregroundStyle(M.text2)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(M.surface, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
    }

    private struct Harness: View {
        let stage: Stage
        let freezes: Bool

        var body: some View {
            ZStack {
                if freezes {
                    Rows().mFreezesWhenCovered(stage.covered).opacity(stage.covered ? 0 : 1)
                } else {
                    Rows().opacity(stage.covered ? 0 : 1)
                }
                if stage.covered { M.bg }
            }
            .frame(width: stage.width, height: 800)
            .frame(width: 900, height: 900, alignment: .topLeading)
            .preferredColorScheme(stage.preferred)
            .environment(\.scenePhase, stage.phase)
            .environment(\.mAccent, stage.accent)
        }
    }

    private func cost(_ host: UIViewController, _ change: () -> Void) async -> Double {
        let start = ProbeMetrics.threadCPUSeconds()
        change()
        for _ in 0 ..< 6 {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            CATransaction.flush()
            try? await Task.sleep(for: .milliseconds(60))
        }
        return (ProbeMetrics.threadCPUSeconds() - start) * 1000
    }

    private func run(label: String, freezes: Bool, covered: Bool) async {
        let stage = Stage()
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 900, height: 900),
                                                    rootView: Harness(stage: stage, freezes: freezes))
        _ = await cost(host) {}
        stage.covered = covered
        _ = await cost(host) {}
        _ = await cost(host) {}
        let idle = await cost(host) {}
        let dark = await cost(host) { window.overrideUserInterfaceStyle = .dark }
        let light = await cost(host) { window.overrideUserInterfaceStyle = .light }
        let narrow = await cost(host) { stage.width = 300 }
        let wide = await cost(host) { stage.width = 400 }
        let background = await cost(host) { stage.phase = .background }
        let active = await cost(host) { stage.phase = .active }
        let accent = await cost(host) { stage.accent = .red }
        let inactive = await cost(host) { host.traitOverrides.activeAppearance = .inactive }
        let level = await cost(host) { host.traitOverrides.userInterfaceLevel = .elevated }
        let pinSame = await cost(host) { stage.preferred = .light }
        let unpin = await cost(host) { stage.preferred = nil }
        let overrideSame = await cost(host) { host.overrideUserInterfaceStyle = .light }
        let overrideOff = await cost(host) { host.overrideUserInterfaceStyle = .unspecified }
        print(String(format: "[freeze-cost] %@：偏好从跟随改成当前外观 %.0fms，改回跟随 %.0fms；宿主控制器 override 成当前外观 %.0fms，取消 %.0fms",
                     label, pinSame, unpin, overrideSame, overrideOff))
        print(String(format: "[freeze-cost] %@：空转 %.0fms，换深色 %.0fms，换浅色 %.0fms，变窄 %.0fms，变宽 %.0fms",
                     label, idle, dark, light, narrow, wide))
        print(String(format: "[freeze-cost] %@：进后台(scenePhase) %.0fms，回前台 %.0fms，自定义键 %.0fms，activeAppearance %.0fms，userInterfaceLevel %.0fms",
                     label, background, active, accent, inactive, level))
        MobileProbeWindow.close(window)
    }

    func testCostOfScenePassesOnTextHeavyLayer() async throws {
        guard ProcessInfo.processInfo.environment["UTERM_MEASURE"] == "1" else {
            throw XCTSkip("测量探针：设 UTERM_MEASURE=1 才跑")
        }
        defer { MobileProbeWindow.closeAll() }
        await run(label: "看得见", freezes: false, covered: false)
        await run(label: "盖住不冻结", freezes: false, covered: true)
        await run(label: "盖住并冻结", freezes: true, covered: true)
    }
}
