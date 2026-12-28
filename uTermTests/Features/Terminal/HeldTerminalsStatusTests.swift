import XCTest
@testable import uTerm

/// 设置里的「终端」：数几个、全部结束。真的起停见 `scripts/terminal-keeper-check.sh`。
@MainActor
final class HeldTerminalsStatusTests: XCTestCase {
    func testCountsAndEndsAll() async {
        var alive = (total: 5, attached: 2), ended = 0
        let status = HeldTerminalsStatus(environment: .init(status: { alive }, endAll: { ended += 1; alive = (0, 0) }, names: { ["a"] }))
        await status.refresh()
        XCTAssertEqual([status.total, status.attached], [5, 2])
        await status.endAll()
        XCTAssertEqual(ended, 1)
        XCTAssertEqual([status.total, status.attached], [0, 0])
        XCTAssertFalse(status.isEnding)
    }

    /// 问不到（辅助程序没起来）时留着上一次的数，不闪成 0。
    func testKeepsTheLastCountWhenItCannotAsk() async {
        var fails = false
        let status = HeldTerminalsStatus(environment: .init(status: { if fails { throw CancellationError() }; return (3, 0) }, endAll: {}, names: { [] }))
        await status.refresh()
        fails = true
        await status.refresh()
        XCTAssertEqual(status.total, 3)
    }

    /// 终端管家缺省关：正式版的命名空间都不用它；只有打开隐藏开关才用。
    func testTheKeeperIsOffByDefault() throws {
        let name = "keeper-preference-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for namespace in ["release", "release-ssh", "release-console"] { XCTAssertFalse(TerminalKeeperPreference.applies(to: namespace, in: defaults)) }
        XCTAssertTrue(TerminalKeeperPreference.applies(to: "keeper-x", in: defaults))
        defaults.set(true, forKey: DefaultsKey.terminalUsesKeeper)
        XCTAssertTrue(TerminalKeeperPreference.applies(to: "release", in: defaults))
        defaults.set(false, forKey: DefaultsKey.terminalUsesKeeper)
        XCTAssertFalse(TerminalKeeperPreference.applies(to: "release", in: defaults))
    }

    func testARequestToTheKeeperKeepsWorkingWhenFieldsAreAdded() throws {
        let newer = Data(#"{"version":9,"keeper":"/A/uterm-keeper","later":{"x":1}}"#.utf8)
        let request = try JSONDecoder().decode(KeeperRequest.self, from: newer)
        XCTAssertEqual(request.version, 9)
        XCTAssertNil(request.spawn)
        XCTAssertNil(try JSONDecoder().decode(KeeperReply.self, from: Data(#"{"version":1}"#.utf8)).pid)
    }

    func testAMessageAndADescriptorArriveTogether() throws {
        var pair: [Int32] = [-1, -1], pipe: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        XCTAssertEqual(Darwin.pipe(&pipe), 0)
        defer { (pair + pipe).forEach { close($0) } }
        let environment = (0..<3000).map { "V\($0)=" + String(repeating: "x", count: 100) }
        let request = KeeperRequest(keeper: "/A/uterm-keeper", spawn: .init(arguments: ["a"], environment: environment, logPath: "/l", ownsResponsibility: true, controlFD: 3))
        let sender = Thread { [pair, pipe] in try? KeeperWire.send(request, over: pair[0], passing: pipe[1]) }
        sender.start()
        let (value, passed) = try KeeperWire.receive(KeeperRequest.self, over: pair[1])
        XCTAssertEqual(value, request)
        let received = try XCTUnwrap(passed)
        defer { close(received) }
        XCTAssertEqual(write(received, "x", 1), 1)
        var byte: UInt8 = 0
        XCTAssertEqual(read(pipe[0], &byte, 1), 1)
    }
}
