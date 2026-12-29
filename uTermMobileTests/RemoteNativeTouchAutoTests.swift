import XCTest
@testable import uTermMobile

final class RemoteNativeTouchAutoTests: XCTestCase {
    private func next(_ outcome: RemoteNativeTouchResult.Outcome?, sentPassword: Bool = false, hasSaved: Bool = false,
                      declined: Bool = false, toldSharingOff: Bool = false) -> RemoteNativeTouchStep {
        .next(after: outcome, sentPassword: sentPassword, hasSaved: hasSaved, declined: declined, toldSharingOff: toldSharingOff)
    }

    func testUsesTheSavedPasswordWithoutAsking() {
        XCTAssertEqual(next(.needsPassword, hasSaved: true), .useSavedPassword)
        XCTAssertEqual(next(.needsPassword), .askPassword(wrong: false))
    }

    /// 存着的密码不对时不能拿它反复试：连着错 5 次 Mac 就不再收了。
    func testAWrongPasswordIsAskedForAgainInsteadOfRetried() {
        XCTAssertEqual(next(.rejected, sentPassword: true, hasSaved: true), .askPassword(wrong: true))
        XCTAssertEqual(next(.needsPassword, sentPassword: true, hasSaved: true), .askPassword(wrong: false))
    }

    func testAMacWhosePasswordWasDeclinedIsLeftAlone() {
        XCTAssertEqual(next(.needsPassword, declined: true), .giveUp(nil))
        XCTAssertEqual(next(.needsPassword, hasSaved: true, declined: true), .giveUp(nil))
        XCTAssertEqual(next(.ready, declined: true), .done)
    }

    func testOnlySaysWhatTheUserCanActOn() {
        XCTAssertEqual(next(.sharingOff), .giveUp(.sharingOff))
        XCTAssertEqual(next(.sharingOff, toldSharingOff: true), .giveUp(nil))
        XCTAssertEqual(next(.unsupported), .giveUp(nil))
        XCTAssertEqual(next(.failed), .giveUp(nil))
        XCTAssertEqual(next(.failed, sentPassword: true), .giveUp(.failed))
        XCTAssertEqual(next(nil), .done)
    }

    func testRemembersPerMac() throws {
        let name = "native-touch-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let memory = RemoteNativeTouchMemory(defaults: defaults)
        let mac = UUID(), other = UUID()
        memory.setDeclined(true, mac)
        memory.setDeclined(true, other)
        memory.setDeclined(false, other)
        memory.setToldSharingOff(other)
        XCTAssertTrue(memory.declined(mac))
        XCTAssertFalse(memory.declined(other))
        XCTAssertTrue(memory.toldSharingOff(other))
        XCTAssertFalse(memory.toldSharingOff(mac))
        XCTAssertFalse(memory.declined(nil))
    }
}
