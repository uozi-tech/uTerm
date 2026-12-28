import SwiftUI
import XCTest
@testable import uTermMobile

/// Mac 面板顶上那排动作：宽屏一排、窄屏 2 × 2，不占掉列表的地方。
@MainActor
final class RemoteMacActionBarTests: XCTestCase {
    func testColumns() {
        // iPhone（390 / 440 减两边 16）折成两列，Duo 与 iPad 的面板一排。
        XCTAssertEqual(RemoteMacTileLayout.columns(count: 4, width: 358), 2)
        XCTAssertEqual(RemoteMacTileLayout.columns(count: 4, width: 408), 2)
        XCTAssertEqual(RemoteMacTileLayout.columns(count: 4, width: 620), 4)
        // 没有窗口模式的旧 Mac 只有三块，手机上一排放得下；再窄就两列。
        XCTAssertEqual(RemoteMacTileLayout.columns(count: 3, width: 358), 3)
        XCTAssertEqual(RemoteMacTileLayout.columns(count: 3, width: 288), 2)
    }

    func testHeightLeavesRoomForTerminals() {
        XCTAssertLessThanOrEqual(height(width: 652), 100, "一排")
        XCTAssertLessThanOrEqual(height(width: 390), 190, "两排")
    }

    func testTitlesAreDrawn() async throws {
        defer { MobileProbeWindow.closeAll() }
        for (width, style) in [(CGFloat(390), UIUserInterfaceStyle.light), (390, .dark), (652, .light), (652, .dark)] {
            let rig = MobileProbeRig(label: "mac-actions", size: CGSize(width: width, height: 420), placement: .visibleOnScreen)
            rig.mount(NavigationStack {
                List {
                    Section("Mac 上的终端") {
                        ForEach(0..<6, id: \.self) { Text(verbatim: "prod-web-0\($0)").listRowBackground(M.card) }
                    }
                }
                .scrollContentBackground(.hidden)
                .remoteMacActionBar { bar(filesSupported: width > 400) }
                .background(M.canvas)
                .navigationTitle(Text(verbatim: "Mac mini"))
                .navigationBarTitleDisplayMode(.inline)
            })
            rig.window?.overrideUserInterfaceStyle = style
            try await Task.sleep(for: .milliseconds(600))
            let png = try XCTUnwrap(rig.capturePNG())
            let name = "mac-actions-\(Int(width))-\(style == .dark ? "dark" : "light")"
            let shot = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
            if let dir = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"] {
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
            }
            let recognized = await VisionTextProbe.text(png)
            let text = try XCTUnwrap(recognized, "OCR 超时")
            for word in ["Terminal", "Screen", "Window", "Files"] {
                XCTAssertTrue(text.contains(word), "\(name) 里读不出「\(word)」：\(text)")
            }
            await rig.close()
        }
    }

    private func bar(filesSupported: Bool = true) -> RemoteMacActionBar {
        RemoteMacActionBar(actions: [
            .init(id: .terminal, title: "New Terminal") {},
            .init(id: .screen, title: "View and Control Screen") {},
            .init(id: .window, title: "Window Mode") {},
            .init(id: .files, title: "Browse Files", supported: filesSupported) {},
        ], workspaceChoices: .constant(nil), onPickWorkspace: { _ in })
    }

    private func height(width: CGFloat) -> CGFloat {
        UIHostingController(rootView: bar()).sizeThatFits(in: CGSize(width: width, height: 1000)).height
    }
}
