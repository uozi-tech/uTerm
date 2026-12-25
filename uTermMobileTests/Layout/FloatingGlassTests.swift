import SwiftUI
import XCTest
@testable import uTermMobile

/// 浮在内容上的控件（跳转胶囊、终端查找栏与提示条、删除进度）换成液态玻璃之后：自己的字照常画出来，尺寸不变。
/// 设 `UTERM_STYLE_SHOTS_DIR` 另写一份 PNG 供人眼核对。
///
/// 底是纯色的：进程内截图（`capturePNG`）不带玻璃的虚化，底下垫字会直接透上来，和屏幕上看到的不一样。
/// 要看压在字上的样子，用 `xcrun simctl io <UDID> screenshot` 截整屏或上真机。
@MainActor
final class FloatingGlassTests: XCTestCase {
    private static let width: CGFloat = 390

    func testTextIsDrawnOnGlass() async throws {
        defer { MobileProbeWindow.closeAll() }
        let search = TerminalSearch()
        search.present()
        // 只核对 OCR 认得稳的词：深色下的中文、下划线时有时无。
        let cases: [(name: String, view: AnyView, words: [String])] = [
            ("pills", AnyView(VStack(spacing: 24) {
                AgentNewMessagesPill {}
                ConsoleJumpPill(systemImage: "arrow.up", action: {}) { Text(verbatim: "Pending 3") }
            }), ["Pending"]),
            ("banners", AnyView(VStack(spacing: 24) {
                MTerminalReconnectBanner(notice: "Reconnecting", failure: "Connection refused")
                MTerminalAttentionBanner(message: "Password rejected") {}
                MTerminalReconnectBanner(notice: "Connecting")
            }), ["Reconnecting", "refused", "rejected"]),
            ("find", AnyView(MTerminalFindBar(search: search) { _ in }), []),
            ("deletion", AnyView(FilesDeletionBanner(
                progress: RemoteDeletionProgress(name: "node_modules", phase: .deleting, count: 40, total: 100, isCancelling: false),
                onCancel: {}).padding(12)), ["modules", "40"]),
        ]
        for item in cases {
            for style in [UIUserInterfaceStyle.light, .dark] {
                let rig = MobileProbeRig(label: "glass-\(item.name)", size: CGSize(width: Self.width, height: 320),
                                         placement: .visibleOnScreen)
                rig.mount(ZStack { M.surface; item.view })
                rig.window?.overrideUserInterfaceStyle = style
                try await Task.sleep(for: .milliseconds(600))
                let png = try XCTUnwrap(rig.capturePNG())
                let name = "glass-\(item.name)-\(style == .dark ? "dark" : "light")"
                let shot = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                shot.name = name
                shot.lifetime = .keepAlways
                add(shot)
                if let dir = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"] {
                    try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
                }
                if !item.words.isEmpty {
                    let recognized = await VisionTextProbe.text(png)
                    let text = try XCTUnwrap(recognized, "OCR 超时")
                    for word in item.words {
                        XCTAssertTrue(text.localizedCaseInsensitiveContains(word), "\(name) 里读不出「\(word)」：\(text)")
                    }
                }
                await rig.close()
            }
        }
    }

    /// 胶囊仍是 36pt 高、查找栏 40pt（加上顶边 8pt）；窄的分屏格里提示条不超出给它的宽。
    func testSizesStayPut() {
        XCTAssertEqual(size(AgentNewMessagesPill {}).height, 36, accuracy: 0.5)
        XCTAssertEqual(size(ConsoleJumpPill(systemImage: "arrow.up", action: {}) { Text(verbatim: "3") }).height, 36, accuracy: 0.5)
        XCTAssertEqual(size(MTerminalFindBar(search: TerminalSearch()) { _ in }).height, 48, accuracy: 0.5)
        let banner = MTerminalAttentionBanner(message: String(repeating: "Permission denied ", count: 6)) {}
        XCTAssertLessThanOrEqual(size(banner, width: 320).width, 320.5)
    }

    private func size(_ view: some View, width: CGFloat = FloatingGlassTests.width) -> CGSize {
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 1000))
    }
}
