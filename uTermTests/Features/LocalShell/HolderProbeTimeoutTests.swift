import Darwin
import XCTest
@testable import uTerm

/// `HolderProbe.exchangeHello` 的兜底：holder 不回话时 3 秒后放弃（不能把清点挂住），对端关了马上放弃。
final class HolderProbeTimeoutTests: XCTestCase {
    private var peerFDs: [Int32] = []

    override func tearDown() {
        peerFDs.forEach { Darwin.close($0) }
        peerFDs = []
        super.tearDown()
    }

    private func makeConnection() throws -> (HolderConnection, peer: Int32) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
        peerFDs.append(fds[1])
        return (HolderConnection(FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)), fds[1])
    }

    func testSilentHolderTimesOutAfterThreeSeconds() async throws {
        let (connection, _) = try makeConnection()
        let started = ContinuousClock.now
        let reply = await HolderProbe.exchangeHello(connection)
        let elapsed = ContinuousClock.now - started
        connection.close()
        XCTAssertNil(reply)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(2_900))
        XCTAssertLessThan(elapsed, .seconds(6))
    }

    func testClosedPeerGivesUpImmediately() async throws {
        let (connection, peer) = try makeConnection()
        Darwin.close(peer)
        peerFDs.removeAll { $0 == peer }
        let started = ContinuousClock.now
        let reply = await HolderProbe.exchangeHello(connection)
        let elapsed = ContinuousClock.now - started
        connection.close()
        XCTAssertNil(reply)
        XCTAssertLessThan(elapsed, .seconds(2))
    }
}
