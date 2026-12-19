import AppKit
import XCTest
@testable import uTerm

/// 自绘标题栏（38pt）里红绿灯要和栏内元素同一条水平线：按钮中心离窗口顶边 19pt。
/// AppKit 每次重排标题栏都会把它们放回系统默认的位置（按 ~32pt 的标题栏居中，高 3pt）。
///
/// 回归：终端窗口的标题跟着当前标签的 shell 标题变（`WindowTitleBinding`），每改一次标题 AppKit 就当场把
/// 按钮放回默认位置（`_titleDidChange` → `_updateButtonPositions`），不发任何窗口通知，红绿灯比标签高 3pt
/// （2026-12-01 user 截图）。
@MainActor
final class WindowTrafficLightCenteringTests: XCTestCase {
    private var window: NSWindow!

    /// 不放进 `setUp() async`：那里是主队列上的一个任务，里面再转 run loop 不会排主队列上的块，
    /// `DispatchQueue.main.async` 的居中永远等不到。
    private func openWindow() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 300))
        let chrome = WorkspaceWindowChrome.ChromeView(frame: .zero)
        content.addSubview(chrome)
        window = ProbeWindow.make(
            contentRect: content.frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            contentView: content)
        window.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor [window] in window?.close() }
        settle()
        XCTAssertEqual(lightCenters(), expected, "建窗后红绿灯没居中，后面的判定没有意义")
    }

    func testTitleChangeKeepsTrafficLightsCentered() {
        openWindow()
        for title in ["zsh", "do-release-upgrade", "vim ~/.zshrc"] {
            window.title = title
            settle()
            XCTAssertEqual(lightCenters(), expected, "标题改成「\(title)」之后")
        }
    }

    func testTitlebarRelayoutKeepsTrafficLightsCentered() {
        openWindow()
        // 不经任何窗口通知的重排：标题栏视图自己被标成要布局。
        let titlebar = window.standardWindowButton(.closeButton)?.superview
        titlebar?.needsLayout = true
        titlebar?.superview?.needsLayout = true
        settle()
        XCTAssertEqual(lightCenters(), expected)
    }

    func testResizeKeepsTrafficLightsCentered() {
        openWindow()
        var frame = window.frame
        frame.size.width += 120
        window.setFrame(frame, display: true)
        settle()
        XCTAssertEqual(lightCenters(), expected)
    }

    /// 连续改变窗口高度（拉高 / 压矮、顶边锚定）时，每一帧 `setFrame(..., display: true)` 上屏当刻红绿灯都必须已经在位，
    /// 不能先掉回系统默认的 16pt 等下一轮异步 run loop 再拉回 19pt（否则实时拖高度时红绿灯会上下浮动 3pt）。
    func testHeightResizeKeepsTrafficLightsCenteredSynchronouslyEveryFrame() {
        openWindow()
        for deltaH: CGFloat in [24, 48, -30, -60, 18, -12] {
            var frame = window.frame
            frame.origin.y -= deltaH
            frame.size.height += deltaH
            window.setFrame(frame, display: true)
            XCTAssertEqual(lightCenters(), expected, "高度变化 \(deltaH)pt 当帧上屏时红绿灯不能偏移")
        }
        settle()
        XCTAssertEqual(lightCenters(), expected)
    }

    func testTitleChangeRecenterBeforeDisplayWithoutRunLoopTurn() {
        openWindow()
        window.title = "htop — prod"
        window.displayIfNeeded()
        XCTAssertEqual(lightCenters(), expected, "改标题后同帧上屏前红绿灯即应归位")
    }

    func testEditedFlagAndSubtitleKeepTrafficLightsCentered() {
        openWindow()
        window.isDocumentEdited = true
        settle()
        XCTAssertEqual(lightCenters(), expected, "isDocumentEdited 之后")
        window.subtitle = "prod"
        settle()
        XCTAssertEqual(lightCenters(), expected, "改副标题之后")
    }

    // MARK: -

    private var expected: [CGFloat] {
        Array(repeating: WorkspaceWindowChrome.ChromeView.selfDrawnTitleBarHeight / 2, count: 3)
    }

    /// 三个按钮的中心离窗口顶边多远（pt）。
    private func lightCenters() -> [CGFloat] {
        [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { type in
            guard let button = window.standardWindowButton(type) else { return nil }
            let inWindow = button.convert(button.bounds, to: nil)
            return ((window.frame.height - inWindow.midY) * 2).rounded() / 2
        }
    }

    /// 让 AppKit 自己的显示周期把排着的布局、`DispatchQueue.main.async` 的居中、`apply()` 里 0.1 秒后的补刀都跑完。
    /// 不手动 `layoutSubtreeIfNeeded`：要看的就是 AppKit 自己重排之后的位置。
    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }
}
