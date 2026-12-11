import SwiftUI
import XCTest
@testable import uTermMobile

/// 远程桌面的状态遮罩（`RemoteDesktopNoticeCard`）不能比给它的宽。
///
/// 2026-12-11 回归：Pro Max 竖握、Mac 锁屏时开窗口模式，「Mac 已锁定」那一层三个按钮横排比画面宽，把画面那一格
/// 撑到约 597 点，窗口模式按撑宽的画布请 Mac 改窗口大小、重开流，重开时遮罩换成没按钮的「正在连接」又窄回去……
/// 流每 0.3–0.8 秒重开一次，锁屏那一层一直出不来。
@MainActor
final class RemoteDesktopNoticeCardTests: XCTestCase {
    /// 三个按钮（英文界面的长标题）横排放不下时换成竖排，宽度不超过画布。
    func testLockNoticeWithThreeButtonsFitsAPhoneCanvas() {
        for width in [320.0, 375.0, 440.0] {
            let size = fittingSize(of: card(titles: ["Unlock Mac", "Use Another Password", "Type on Lock Screen"]),
                                   width: width)
            XCTAssertLessThanOrEqual(size.width, width + 0.5, "画布 \(width) 点宽时遮罩量出 \(size.width) 点")
        }
    }

    private func card(titles: [String]) -> some View {
        RemoteDesktopNoticeCard(spinner: false, title: "Mac Is Locked",
                                message: "Enter this Mac's login password. After unlocking, the Mac screen turns black.") {
            ForEach(titles, id: \.self) { title in
                MBtn(title: title, kind: .secondary, height: 42) {}.fixedSize()
            }
        }
    }

    private func fittingSize(of view: some View, width: CGFloat) -> CGSize {
        let host = UIHostingController(rootView: view.environment(\.colorScheme, .dark))
        return host.sizeThatFits(in: CGSize(width: width, height: 2000))
    }
}
