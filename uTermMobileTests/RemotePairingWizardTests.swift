import XCTest
@testable import uTermMobile

/// 配对向导的纯逻辑：从粘贴来的文字里取邀请、各页能不能返回。
final class RemotePairingWizardTests: XCTestCase {
    private func invitation() -> RemotePairingInvitation {
        RemotePairingInvitation(macID: UUID(), macName: "书房的 Mac", macKey: Data(repeating: 7, count: 32),
                                token: RemotePairingInvitation.newToken(), relay: nil)
    }

    func testFindsInvitationInBareLink() {
        let invitation = invitation()
        XCTAssertEqual(RemotePairingWizardLink.invitation(in: "  \(invitation.url.absoluteString)\n"), invitation)
    }

    func testFindsInvitationInsideForwardedText() {
        let invitation = invitation()
        let text = "用这个链接配对：\n\(invitation.url.absoluteString) 10 分钟内有效"
        XCTAssertEqual(RemotePairingWizardLink.invitation(in: text), invitation, "聊天里转发时常带一句话")
    }

    func testRejectsOtherText() {
        XCTAssertNil(RemotePairingWizardLink.invitation(in: ""))
        XCTAssertNil(RemotePairingWizardLink.invitation(in: "https://example.com/pair?v=1"))
        XCTAssertNil(RemotePairingWizardLink.invitation(in: "uterm://pair?v=1&d=not-a-uuid"))
    }

    func testOnlyMethodPagesGoBack() {
        XCTAssertFalse(RemotePairingWizardStep.methods.canGoBack)
        XCTAssertTrue(RemotePairingWizardStep.nearby.canGoBack)
        XCTAssertTrue(RemotePairingWizardStep.scan.canGoBack)
        XCTAssertTrue(RemotePairingWizardStep.link.canGoBack)
        XCTAssertFalse(RemotePairingWizardStep.connect("mac").canGoBack, "配对已经记下：只能完成或重试")
    }
}
