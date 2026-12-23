import AppKit
import SwiftUI
import XCTest
@testable import uTerm

@MainActor
@Observable
private final class ImageTabs {
    var active: TerminalSession
    init(active: TerminalSession) { self.active = active }
}

private struct ImageTabHost: View {
    let tabs: ImageTabs
    var body: some View {
        RemoteControlledTerminal(session: tabs.active)
            .id(ObjectIdentifier(tabs.active))
            .frame(width: 800, height: 500)
    }
}

/// Claude Code 的图片缩略图：图片只传一次（kitty 图片协议 `a=T,U=1`），之后格子里只有 Unicode 占位符。终端丢了图片数据、
/// 留着占位符，就是一个空框，要等程序下次重传（点开大图）才出来。用 App 里真实的会话接线，逐条露出路径看图还在不在。
@MainActor
final class TerminalKittyImageReplayTests: XCTestCase {
    private var sessions: [TerminalSession] = []
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        sessions.forEach { $0.dispose() }
        sessions = []
        windows.forEach { $0.orderOut(nil) }
        windows = []
        try await super.tearDown()
    }

    private static let imageID = 0x6AA27F

    /// 图片之后才输出的一块蓝（绿在 P3 里偏得远，认不出）：它露出来了，那一帧就不是切走之前的旧画面。
    private static let blueBlock = "\u{1B}[48;2;0;0;255m" + (12..<15).map { "\u{1B}[\($0);4H" + String(repeating: " ", count: 20) }.joined() + "\u{1B}[m"

    private func makeSession() async -> TerminalSession {
        let session = TerminalSession()
        session.attentionSink = { _ in }
        sessions.append(session)
        await session.connect(using: MockBackend())
        session.feedOutput(text: "\u{1B}[?1049h\u{1B}[2J\u{1B}[HREADY")
        return session
    }

    private func host(_ tabs: ImageTabs) {
        let rect = NSRect(x: 0, y: 0, width: 800, height: 500)
        let hosting = NSHostingView(rootView: ImageTabHost(tabs: tabs))
        hosting.frame = rect
        windows.append(ProbeWindow.make(contentRect: rect, contentView: hosting, placement: .transparentOnScreen, keepsDrawing: true))
        hosting.layoutSubtreeIfNeeded()
    }

    private func sleep(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    private func pixels(_ session: TerminalSession) -> (image: Int, blue: Int) {
        guard let surface = GhosttyFrameWatch.currentSurface(of: session.ghostty.view) else { return (-1, -1) }
        return (SurfacePixels.colorCount(surface, rgb: (255, 0, 255), tolerance: 40).count,
                SurfacePixels.colorCount(surface, rgb: (0, 0, 255), tolerance: 40).count)
    }

    /// 等同一帧里图和蓝块都在。
    private func assertImage(_ session: TerminalSession, _ context: String, file: StaticString = #filePath, line: UInt = #line) async {
        session.feedOutput(text: Self.blueBlock)
        let deadline = Date().addingTimeInterval(4)
        var seen = pixels(session)
        while seen.image < 1000 || seen.blue < 1000, Date() < deadline {
            await sleep(30)
            seen = pixels(session)
        }
        XCTAssertGreaterThan(seen.blue, 1000, "\(context)：新的一帧没出来", file: file, line: line)
        XCTAssertGreaterThan(seen.image, 1000, "\(context)：图片没画出来（空框）。泵 \(session.outputPump.currentStats)", file: file, line: line)
    }

    /// 等画面上有内容、尺寸停稳。
    private func settle(_ session: TerminalSession) async {
        let deadline = Date().addingTimeInterval(3)
        while !(session.ghostty.viewportText() ?? "").contains("READY"), Date() < deadline { await sleep(20) }
        await sleep(300)
    }

    /// 标签一直露着。
    func testImageArrivingWhileVisible() async throws {
        let a = await makeSession()
        host(ImageTabs(active: a))
        await settle(a)
        a.feedOutput(text: KittyImageFixture.thumbnail(id: Self.imageID, row: 3))
        await assertImage(a, "一直露着")
    }

    /// 切走一小会儿（surface 还在），图在藏着时到。
    func testImageArrivingWhileBrieflyHidden() async throws {
        let a = await makeSession(), b = await makeSession()
        let tabs = ImageTabs(active: a)
        host(tabs)
        await settle(a)
        tabs.active = b
        await settle(b)
        a.feedOutput(text: KittyImageFixture.thumbnail(id: Self.imageID, row: 3))
        tabs.active = a
        await assertImage(a, "切走一小会儿")
    }

    /// 图画出来之后标签藏久了、surface 被放掉，再切回。
    func testImageSurvivesSurfaceRelease() async throws {
        let a = await makeSession(), b = await makeSession()
        a.ghostty.hiddenReleaseDelay = .milliseconds(40)
        let tabs = ImageTabs(active: a)
        host(tabs)
        await settle(a)
        a.feedOutput(text: KittyImageFixture.thumbnail(id: Self.imageID, row: 3))
        await assertImage(a, "切走之前")
        a.feedOutput(text: "\u{1B}[12;1H\u{1B}[J")
        tabs.active = b
        await settle(b)
        XCTAssertTrue(a.ghostty.isSurfaceReleased, "用例前提：surface 已放掉")
        tabs.active = a
        await assertImage(a, "surface 放掉后切回")
        XCTAssertGreaterThan(a.outputPump.currentStats.replays, 0, "用例前提：这次是整屏回放")
    }

    /// 标签还没露出过（App 刚重启、接回的会话），图先到，之后才露出。
    func testImageArrivingBeforeFirstShown() async throws {
        let a = await makeSession(), b = await makeSession()
        let tabs = ImageTabs(active: b)
        host(tabs)
        await settle(b)
        a.feedOutput(text: KittyImageFixture.thumbnail(id: Self.imageID, row: 3))
        tabs.active = a
        await assertImage(a, "第一次露出")
    }

    /// App 重启后接回：影子从检查点还原，标签再露出来。
    func testImageSurvivesRestoringACheckpoint() async throws {
        let before = await makeSession(), restored = await makeSession(), b = await makeSession()
        before.feedOutput(text: KittyImageFixture.thumbnail(id: Self.imageID, row: 3))
        restored.outputPump.applySnapshot(try before.shadow.snapshot())
        let tabs = ImageTabs(active: b)
        host(tabs)
        await settle(b)
        tabs.active = restored
        await assertImage(restored, "从检查点还原")
    }
}
