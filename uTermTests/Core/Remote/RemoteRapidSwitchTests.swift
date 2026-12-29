import CoreGraphics
@preconcurrency import Network
import XCTest
@testable import uTerm

/// 快速连续操作：连着换窗口、换显示器、转屏、退到后台再回来，最后总要停在最后选的那一个上，不留残局。
///
/// 真的 `RemoteHostServer` + `RemoteMacClient` + `RemoteDesktopSession`，经本机回环；Mac 那头换成假件，按真机的脾气
/// 设了延时（锁屏约 0.1 秒后才生效、调一次窗口约 0.12 秒、锁着屏调不动窗口）。只看协议和状态，不碰手机界面。
@MainActor
final class RemoteRapidSwitchTests: XCTestCase {
    private static let originals: [UInt32: CGRect] = [
        41: CGRect(x: 0, y: 40, width: 1200, height: 800),
        42: CGRect(x: 60, y: 80, width: 900, height: 700),
        43: CGRect(x: 200, y: 120, width: 640, height: 480)
    ]

    private struct Rig {
        let server: RemoteHostServer
        let mac: FakeDesktopMac
        let client: RemoteMacClient
        let session: RemoteDesktopSession

        @MainActor var slots: [(window: UInt32?, display: UInt32)] {
            server.connections.values.flatMap { $0.desktops.values.map { ($0.windowID, $0.displayID) } }
        }

        @MainActor func stop() {
            session.stop()
            client.disconnect()
            server.stop()
        }
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func makeRig(replyTimeout: Duration = .seconds(15)) async throws -> Rig {
        let mac = FakeDesktopMac()
        mac.unlockEnabled = true
        mac.screen.locked = true
        mac.screen.passwordlessUnlockAvailable = true
        mac.screen.lockDelay = .milliseconds(100)
        mac.screen.autoUnlockDelay = .milliseconds(80)
        mac.lockFollowsScreen = true
        mac.fitRefusedWhileLocked = true
        mac.fitDelay = .milliseconds(120)
        mac.restoreDelay = .milliseconds(60)
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        mac.hasSecondDisplay = true
        mac.windows = Self.originals.sorted { $0.key < $1.key }.map { (id: $0.key, app: "App \($0.key)", title: "窗口 \($0.key)", bounds: $0.value) }
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: mac.environment())
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 iPhone",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                     identity: identity)
        client.desktopReplyTimeout = replyTimeout
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        return Rig(server: server, mac: mac, client: client, session: session)
    }

    private func frame(_ mac: FakeDesktopMac, _ id: UInt32) -> CGRect? { mac.windows.first { $0.id == id }?.bounds }

    /// 停下来以后该是什么样。返回哪里不对（空 = 都对）。
    private func problems(_ rig: Rig) -> [String] {
        let session = rig.session, mac = rig.mac
        var found: [String] = []
        if session.state != .streaming { found.append("状态是 \(session.state)") }
        if session.awaitingFirstFrame { found.append("一直没有画面") }
        if session.info?.windowID != session.windowID {
            found.append("要看窗口 \(String(describing: session.windowID))，放的是 \(String(describing: session.info?.windowID))")
        }
        if session.windowID == nil, let wanted = session.displayID, session.info?.displayID != wanted {
            found.append("要看显示器 \(wanted)，放的是 \(String(describing: session.info?.displayID))")
        }
        let slots = rig.slots
        if slots.count != 1 { found.append("Mac 上有 \(slots.count) 路流：\(slots.map { String(describing: $0.window) })") }
        if mac.sources.filter(\.isStarted).count != 1 { found.append("Mac 上有 \(mac.sources.filter(\.isStarted).count) 个采集还开着") }
        if mac.screen.isLocked { found.append("Mac 停在锁屏上") }
        if !mac.screen.isCurtained { found.append("幕帘没挂着") }
        if session.lockPrompt(macName: "测试 Mac") != .none { found.append("手机上要人输密码") }
        for (id, original) in Self.originals {
            guard let now = frame(mac, id) else { continue }
            if id == session.windowID, let fit = session.windowFit {
                if now.size != fit { found.append("窗口 \(id) 是 \(now.size)，要 \(fit)") }
            } else if now != original {
                found.append("窗口 \(id) 没放回去：\(now)")
            }
        }
        return found
    }

    private func settle(_ rig: Rig, _ note: String, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line) async {
        _ = await waitUntil(timeout) { problems(rig).isEmpty }
        let left = problems(rig)
        XCTAssertTrue(left.isEmpty, "\(note)：\(left.joined(separator: "；"))", file: file, line: line)
    }

    /// 停稳以后再等过 `desktopReplyTimeout`：早先被顶掉的请求不能回头把好好的画面断开重来。
    private func assertStaysPut(_ rig: Rig, for time: Duration, file: StaticString = #filePath, line: UInt = #line) async throws {
        let generation = rig.session.generation
        let connections = Set(rig.server.connections.keys)
        try await Task.sleep(for: time)
        XCTAssertEqual(rig.session.generation, generation, "画面自己又重开了", file: file, line: line)
        XCTAssertEqual(Set(rig.server.connections.keys), connections, "连接自己断开重连了", file: file, line: line)
        XCTAssertEqual(problems(rig), [], file: file, line: line)
    }

    /// 1 秒内来回点两扇窗口：停在最后点的那扇，之后也不会自己断开重来。
    func test_tapping_back_and_forth_between_windows_ends_on_the_last_one() async throws {
        let rig = try await makeRig(replyTimeout: .seconds(2))
        defer { rig.stop() }
        let fit = CGSize(width: 400, height: 300)
        await rig.session.start()
        for id: UInt32 in [41, 42, 41, 42, 41] {
            Task { await rig.session.switchWindow(to: id, fit: fit) }
            try await Task.sleep(for: .milliseconds(40))
        }
        await settle(rig, "来回点两扇窗口")
        XCTAssertEqual(rig.session.windowID, 41)
        try await assertStaysPut(rig, for: .seconds(3))
    }

    /// 来回点显示器。
    func test_tapping_back_and_forth_between_displays_ends_on_the_last_one() async throws {
        let rig = try await makeRig(replyTimeout: .seconds(2))
        defer { rig.stop() }
        await rig.session.start()
        for id: UInt32 in [9, 7, 9, 7, 9] {
            // `switchDisplay` 按正在放的那块判断要不要换，这里连点时放的还是旧的一块，每次都真的换。
            Task { await rig.session.switchDisplay(to: id) }
            try await Task.sleep(for: .milliseconds(40))
        }
        await settle(rig, "来回点两块显示器")
        try await assertStaysPut(rig, for: .seconds(3))
    }

    /// 看整块屏时连着转手机：每转一次都按新尺寸重开。
    func test_turning_the_phone_repeatedly_keeps_one_picture() async throws {
        let rig = try await makeRig(replyTimeout: .seconds(2))
        defer { rig.stop() }
        await rig.session.start()
        for step in 0..<5 {
            let wide = step.isMultiple(of: 2)
            Task { await rig.session.reconfigureDisplay(maxWidth: wide ? 1000 : 600, maxHeight: wide ? 600 : 1000) }
            try await Task.sleep(for: .milliseconds(40))
        }
        await settle(rig, "连着转手机")
        try await assertStaysPut(rig, for: .seconds(3))
    }

    /// 打开马上关掉，反复很多次：不留幕帘、不留解锁、不留画面。
    func test_opening_and_closing_repeatedly_leaves_nothing_behind() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        for round in 0..<20 {
            let start = Task { await rig.session.start() }
            try await Task.sleep(for: .milliseconds(5 + round * 12))
            rig.session.stop()
            await start.value
        }
        let clean = await waitUntil(8) {
            rig.slots.isEmpty && rig.mac.screen.isLocked && !rig.mac.screen.isCurtained && !rig.mac.sources.contains(where: \.isStarted)
        }
        XCTAssertTrue(clean, "流 \(rig.slots.count)，锁着 \(rig.mac.screen.isLocked)，幕帘 \(rig.mac.screen.isCurtained)")
        XCTAssertEqual(rig.session.state, .idle)
    }

    /// 随机乱点。种子固定，失败时按打印的步骤重放；`TEST_RUNNER_UTERM_SWITCH_SEEDS=1-200` 多跑几组。
    func test_random_switching_always_settles_on_the_last_choice() async throws {
        let seeds: ClosedRange<UInt64>
        if let raw = ProcessInfo.processInfo.environment["UTERM_SWITCH_SEEDS"]?.split(separator: "-").compactMap({ UInt64($0) }),
           let first = raw.first, let last = raw.last, first <= last {
            seeds = first...last
        } else {
            seeds = 1...6
        }
        for seed in seeds {
            var random = SplitMix(state: seed)
            let rig = try await makeRig(replyTimeout: .seconds(2))
            await rig.session.start()
            var steps: [String] = []
            for _ in 0..<12 {
                let session = rig.session
                switch random.next(6) {
                case 0, 1:
                    let id = UInt32(41 + random.next(3))
                    let fit = random.next(2) == 0 ? CGSize(width: 400, height: 300) : CGSize(width: 300, height: 420)
                    steps.append("窗口 \(id) \(Int(fit.width))×\(Int(fit.height))")
                    Task { await session.switchWindow(to: id, fit: fit) }
                case 2:
                    steps.append("整屏")
                    Task { await session.switchWindow(to: nil) }
                case 3:
                    let id: UInt32 = random.next(2) == 0 ? 7 : 9
                    steps.append("显示器 \(id)")
                    Task { await session.switchDisplay(to: id) }
                case 4:
                    let fit = random.next(2) == 0 ? CGSize(width: 420, height: 300) : CGSize(width: 300, height: 400)
                    steps.append("转屏 \(Int(fit.width))×\(Int(fit.height))")
                    Task { await session.refitWindow(to: fit) }
                default:
                    steps.append("后台再回来")
                    session.setBackgrounded(true)
                    session.setBackgrounded(false)
                }
                let gap = [0, 10, 40, 120, 300][random.next(5)]
                steps[steps.count - 1] += "（隔 \(gap)）"
                try await Task.sleep(for: .milliseconds(gap))
            }
            await settle(rig, "种子 \(seed)：\(steps.joined(separator: " → "))")
            try await assertStaysPut(rig, for: .milliseconds(2500))
            rig.session.stop()
            let clean = await waitUntil(8) {
                rig.slots.isEmpty && rig.mac.screen.isLocked && !rig.mac.screen.isCurtained
            }
            XCTAssertTrue(clean, "种子 \(seed) 关掉之后：流 \(rig.slots.count)，锁着 \(rig.mac.screen.isLocked)，幕帘 \(rig.mac.screen.isCurtained)")
            // 锁着屏放不回去，人回到 Mac 前解锁后才放。
            // 停流自己发的那次锁屏先落下来。
            try await Task.sleep(for: .milliseconds(200))
            rig.mac.screen.locked = false
            let restored = await waitUntil(8) { Self.originals.allSatisfy { frame(rig.mac, $0.key) == $0.value } }
            XCTAssertTrue(restored, "种子 \(seed) 解锁之后窗口没放回去：\(rig.mac.windows.map(\.bounds))")
            rig.stop()
        }
    }

    private struct SplitMix {
        var state: UInt64
        mutating func next(_ count: Int) -> Int {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int((z ^ (z >> 31)) % UInt64(count))
        }
    }
}
