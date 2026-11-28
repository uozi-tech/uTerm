import XCTest
@testable import uTerm

/// `HostDraft.save` 抛出的错：表单据此决定关不关（主机已存下时再点保存会被当成新建，存出第二台）。
/// 钥匙串没有可注入失败的缝，真的「钥匙串锁着」走不到，这里只钉错误本身的约定。
final class HostDraftSaveErrorTests: XCTestCase {
    func test_only_the_password_failure_means_the_host_was_saved() {
        XCTAssertTrue(HostDraftSaveError.password("locked").profileWasSaved)
        XCTAssertFalse(HostDraftSaveError.store("disk full").profileWasSaved)
    }

    func test_messages_carry_the_underlying_reason() {
        XCTAssertTrue(HostDraftSaveError.password("locked").localizedDescription.contains("locked"))
        XCTAssertTrue(HostDraftSaveError.store("disk full").localizedDescription.contains("disk full"))
    }
}
