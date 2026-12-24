import AppKit
import CoreMedia
import LocalAuthentication
import XCTest
@testable import uTerm

@MainActor
private final class FakeAuthenticator: BiometricAuthenticator {
    var outcome: AuthOutcome = .success
    private(set) var reasons: [String] = []

    func availability() -> BiometryAvailability { .biometrics }

    func authenticate(policy: LAPolicy, reason: String) async -> AuthOutcome {
        reasons.append(reason)
        return outcome
    }
}

@MainActor
final class ProviderDirectoryTests: XCTestCase {
    private func target(_ id: String, privilege: String = "control", ready: Bool = true) -> [String: Any] {
        ["id": id, "kind": "mac", "name": id, "group": "Build", "privilege": privilege, "features": ["screen", "pointer"],
         "availability": ready ? ["state": "ready"] : ["state": "unavailable", "code": "not_ready", "reason": "booting"]]
    }

    private func defaults() -> UserDefaults {
        let name = "uTerm.tests.provider-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    private func cache() -> ProviderCatalogCache {
        ProviderCatalogCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent("provider-dir-\(UUID().uuidString)"))
    }

    func testRefreshFillsTheSectionsAndAFailureKeepsThem() async throws {
        let (store, account) = try ProviderTestFixture.authorizedStore()
        nonisolated(unsafe) var response = ProviderFakeTransport.json(200, ["revision": "r1", "targets": [
            target("studio"), target("mini", privilege: "view"), target("old", ready: false),
        ]])
        let lock = NSLock()
        let transport = ProviderFakeTransport { _, _ in lock.withLock { response } }
        let cache = cache()
        let directory = ProviderDirectory(store: store, cache: cache, transport: transport, defaults: defaults(), authenticator: nil)
        XCTAssertEqual(directory.sections.map(\.rows.count), [0])

        await directory.refresh()
        let rows = try XCTUnwrap(directory.sections.first).rows
        XCTAssertEqual(rows.map(\.target.name), ["studio", "mini", "old"])
        XCTAssertEqual(rows.map(\.canOpen), [true, true, false])
        XCTAssertEqual(rows.map(\.id), ["studio", "mini", "old"].map { account.id.uuidString + "/" + $0 })
        XCTAssertTrue(rows[2].status.contains("booting"), "不可用时带上 Provider 给的原因")
        XCTAssertEqual(cache.load(account.id).entries.count, 3, "快照落盘，下次启动先有列表")

        // 一分钟内不重复取；手动刷新才取。Provider 出错时目标都留着，但打不开。
        lock.withLock { response = ProviderFakeTransport.failure(503, "PROVIDER_UNAVAILABLE") }
        await directory.refresh()
        XCTAssertEqual(transport.calls.count, 1)
        await directory.refresh(force: true)
        XCTAssertEqual(directory.sections.first?.unreachable, true)
        XCTAssertEqual(directory.sections.first?.rows.map(\.canOpen), [false, false, false])
        XCTAssertEqual(directory.sections.first?.rows.count, 3)

        // 授权没了：告诉界面，账户变回未授权，目标仍然留着。
        lock.withLock { response = ProviderFakeTransport.failure(401, "DEVICE_AUTH_INVALID") }
        await directory.refresh(force: true)
        XCTAssertNotNil(directory.problems[account.id])
        XCTAssertEqual(directory.accounts.first?.isAuthorized, false)
        XCTAssertEqual(directory.sections.first?.rows.count, 3)
    }

    /// Mac 锁着时取目录：说的是锁屏，账户仍然授权着、目标照旧打得开；解锁后再取一次就恢复。
    func testALockedMacIsReportedAsLockedAndRecoversAfterUnlocking() async throws {
        let storage = ProviderLockableStorage()
        let (store, account) = try ProviderTestFixture.authorizedStore(storage: storage)
        let listing = ProviderFakeTransport.json(200, ["revision": "r1", "targets": [target("studio")]])
        let transport = ProviderFakeTransport { _, _ in listing }
        let directory = ProviderDirectory(store: store, cache: cache(), transport: transport, defaults: defaults(), authenticator: nil)
        await directory.refresh()

        storage.setLocked("")
        await directory.refresh(force: true)
        XCTAssertEqual(directory.problems[account.id], ProviderCopy.error(ProviderError.deviceLocked))
        XCTAssertEqual(directory.accounts.first?.isAuthorized, true)
        XCTAssertEqual(directory.sections.first?.unreachable, false)
        XCTAssertEqual(directory.sections.first?.rows.map(\.canOpen), [true])
        XCTAssertEqual(transport.calls.count, 1, "锁着时没有发请求")

        storage.setLocked(nil)
        await directory.refresh(force: true)
        XCTAssertNil(directory.problems[account.id])
        XCTAssertEqual(transport.calls.count, 2)
    }

    func testEnrollmentShowsTheCodeOpensTheBrowserAndAddsTheAccount() async throws {
        let store = ProviderAccountStore(storage: RemoteMemoryStorage())
        nonisolated(unsafe) var approved = false
        let lock = NSLock()
        let listing = ProviderFakeTransport.json(200, ["revision": "r1", "targets": [target("studio")]])
        let transport = ProviderFakeTransport { call, _ in
            if call.path.hasSuffix("/v1/meta") {
                return ProviderFakeTransport.json(200, ["name": "Example Fleet", "protocolVersions": [1], "transports": ["framed-ws-v1"]])
            }
            if call.path.hasSuffix("/device/authorizations") {
                return ProviderFakeTransport.json(201, [
                    "deviceCode": "dc", "userCode": "ABCD-2345", "verificationUri": "https://provider.example.com/authorize",
                    "verificationUriComplete": "https://provider.example.com/authorize?user_code=ABCD-2345",
                    "expiresAt": Date().addingTimeInterval(600).formatted(.iso8601), "intervalSeconds": 1,
                ])
            }
            if call.path.hasSuffix("/device/token") {
                return lock.withLock { approved } ? ProviderFakeTransport.tokens("1") : ProviderFakeTransport.failure(428, "AUTHORIZATION_PENDING")
            }
            return listing
        }
        let directory = ProviderDirectory(store: store, cache: cache(), transport: transport, defaults: defaults(), authenticator: nil)
        let enrollment = ProviderEnrollment(directory: directory)

        enrollment.start(address: "provider.example.com") { _ in XCTFail("地址不合法时不该打开浏览器") }
        guard case .failed = enrollment.step else { return XCTFail("不是 https 的地址当场拒绝") }

        nonisolated(unsafe) var opened: [URL] = []
        enrollment.start(address: "https://provider.example.com/fleet") { opened.append($0) }
        XCTAssertEqual(enrollment.step, .contacting)
        try await poll { if case .awaitingApproval = enrollment.step { return true } else { return false } }
        XCTAssertEqual(enrollment.step, .awaitingApproval(
            userCode: "ABCD-2345", url: URL(string: "https://provider.example.com/authorize?user_code=ABCD-2345"),
            host: "provider.example.com", name: "Example Fleet"))
        XCTAssertEqual(opened.map(\.host), ["provider.example.com"])
        XCTAssertTrue(directory.isEmpty, "批准之前名单里没有它")

        lock.withLock { approved = true }
        try await poll(timeout: 8) { enrollment.step == .done }
        XCTAssertEqual(directory.accounts.map(\.name), ["Example Fleet"])
        XCTAssertEqual(directory.sections.first?.rows.map(\.target.name), ["studio"], "批准后立即取了一次目录")
        XCTAssertNotNil(directory.account(for: ProviderEndpoint("https://provider.example.com/fleet/")!), "同一个地址认得出来")

        await directory.remove(try XCTUnwrap(directory.accounts.first))
        XCTAssertTrue(directory.isEmpty)
        XCTAssertTrue(store.accounts().isEmpty)
        XCTAssertEqual(transport.calls.last?.method, "DELETE", "移除时先告诉 Provider 这台设备不再用了")
    }

    /// 别人发来的 `uterm://provider` 链接不能把正在进行的添加取消掉（链接谁都能发，以前一到就 `cancel()` 了等批准的那一次）。
    /// 还停在确认上、没开始联系的那一次照样换成新的。改之前：第二个链接一来，等批准的那一次就没了（step 变成确认）。
    func testALinkDoesNotCancelAnEnrollmentInProgress() async throws {
        let transport = ProviderFakeTransport { call, _ in
            if call.path.hasSuffix("/v1/meta") {
                return ProviderFakeTransport.json(200, ["name": "Example Fleet", "protocolVersions": [1], "transports": ["framed-ws-v1"]])
            }
            if call.path.hasSuffix("/device/authorizations") {
                return ProviderFakeTransport.json(201, [
                    "deviceCode": "dc", "userCode": "ABCD-2345", "verificationUri": "https://provider.example.com/authorize",
                    "expiresAt": Date().addingTimeInterval(600).formatted(.iso8601), "intervalSeconds": 1,
                ])
            }
            return ProviderFakeTransport.failure(428, "AUTHORIZATION_PENDING")
        }
        let directory = ProviderDirectory(store: ProviderAccountStore(storage: RemoteMemoryStorage()), cache: cache(),
                                          transport: transport, defaults: defaults(), authenticator: nil)
        let enrollment = ProviderEnrollment(directory: directory)
        let mine = try XCTUnwrap(ProviderEndpoint("https://provider.example.com"))
        let theirs = try XCTUnwrap(ProviderEndpoint("https://other.example.com"))

        enrollment.ask(endpoint: mine) { _ in }
        enrollment.ask(endpoint: theirs) { _ in }
        XCTAssertEqual(enrollment.step, .confirming(host: "other.example.com"), "还没开始的确认换成新的")

        enrollment.cancel()
        enrollment.ask(endpoint: mine) { _ in }
        enrollment.confirm()
        try await poll { if case .awaitingApproval = enrollment.step { return true } else { return false } }
        enrollment.ask(endpoint: theirs) { _ in XCTFail("没确认过的链接不该打开浏览器") }
        guard case .awaitingApproval(_, _, let host, _) = enrollment.step else { return XCTFail("等批准的那一次被换掉了") }
        XCTAssertEqual(host, "provider.example.com")
        XCTAssertEqual(enrollment.endpoint, mine)
        XCTAssertNil(enrollment.outcome, "也没被记成取消")
        enrollment.cancel()
    }

    func testOpeningAControllableTargetAsksOnceWithinTheGracePeriod() async throws {
        let (store, _) = try ProviderTestFixture.authorizedStore()
        let authenticator = FakeAuthenticator()
        let directory = ProviderDirectory(store: store, cache: cache(), transport: ProviderFakeTransport { _, _ in
            ProviderFakeTransport.failure(503, "PROVIDER_UNAVAILABLE")
        }, defaults: defaults(), authenticator: authenticator)
        let control = try JSONDecoder().decode(ProviderTarget.self, from: JSONSerialization.data(withJSONObject: target("studio")))
        let view = try JSONDecoder().decode(ProviderTarget.self, from: JSONSerialization.data(withJSONObject: target("mini", privilege: "view")))

        let viewOnly = await directory.confirmOpening(view)
        XCTAssertTrue(viewOnly)
        XCTAssertTrue(authenticator.reasons.isEmpty, "只看的不验")

        authenticator.outcome = .canceled
        let canceled = await directory.confirmOpening(control)
        XCTAssertFalse(canceled)
        authenticator.outcome = .success
        let first = await directory.confirmOpening(control)
        let second = await directory.confirmOpening(control)
        XCTAssertTrue(first && second)
        XCTAssertEqual(authenticator.reasons.count, 2, "取消的那次不算通过；通过之后五分钟内不再验")
        XCTAssertTrue(authenticator.reasons[0].contains("studio"))

        XCTAssertTrue(directory.requiresLocalConfirm, "默认要验")
        directory.requiresLocalConfirm = false
        let other = ProviderDirectory(store: store, cache: cache(), transport: ProviderFakeTransport { _, _ in
            ProviderFakeTransport.failure(503, "PROVIDER_UNAVAILABLE")
        }, defaults: defaults(), authenticator: authenticator)
        other.requiresLocalConfirm = false
        authenticator.outcome = .failed
        let skipped = await other.confirmOpening(control)
        XCTAssertTrue(skipped, "设置里关掉之后不验")
    }

    private func poll(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("没有等到") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

@MainActor
final class ProviderViewerModelTests: XCTestCase {
    private func target(kind: String = "mac", features: [String] = ["screen", "pointer", "keyboard", "clipboard"],
                        privilege: String = "control") -> ProviderTarget {
        ProviderTarget(id: "t1", kind: kind, name: "studio", group: nil, detail: nil, privilege: privilege,
                       features: features, availability: .ready)
    }

    private let record = Data([1, 100, 0, 32, 0xFF, 0xE1, 0, 1, 0x67, 1, 0, 1, 0x68]).base64EncodedString()

    private func config(width: Int, height: Int) -> Data {
        ProviderTestFixture.jsonFrame(type: 2, epoch: 1, [
            "codec": "h264", "description": record, "codedWidth": width, "codedHeight": height,
            "source": ["width": width * 2, "height": height * 2, "coordinateScale": 2],
        ])
    }

    /// 用系统编码器真编一个关键帧，连同它的 `config`：模型要解出一帧画面才算开始显示，假数据解不出来。
    private func realStream(width: Int, height: Int) async throws -> (config: Data, key: Data) {
        let encoder = try RemoteVideoEncoder(codec: .h264, width: width, height: height, bitrate: 2_000_000, frameRate: 30)
        let image = RemoteDesktopFixture.makeFrame(width: width, height: height, seed: 1)
        let encoded: RemoteEncodedFrame = try await withCheckedThrowingContinuation { continuation in
            encoder.encode(image, presentationNanos: 16_000_000, forceKeyframe: true, refine: false) {
                continuation.resume(with: $0.mapError { $0 as Error })
            }
        }
        let description = try RemoteVideoDecoder.formatDescription(codec: .h264, parameterSets: encoded.parameterSets)
        let atoms = try XCTUnwrap(CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any])
        let record = try XCTUnwrap(atoms["avcC"] as? Data)
        let config = ProviderTestFixture.jsonFrame(type: 2, epoch: 1, [
            "codec": "h264", "description": record.base64EncodedString(), "codedWidth": width, "codedHeight": height,
        ])
        return (config, ProviderTestFixture.frame(type: 3, flags: 1, epoch: 1, seq: 1, capture: 1, payload: encoded.data))
    }

    private func poll(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { return XCTFail("没有等到") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testViewOnlyTargetOpensNoInputChannel() async throws {
        let screen = ProviderFakeSocket()
        let broker = ProviderFakeBroker()
        broker.offersInput = false
        let connector = ProviderFakeConnector([.socket(screen)])
        let model = ProviderViewerModel(target: target(features: ["screen"], privilege: "view"), broker: broker, connector: connector)
        model.start()
        _ = try await within { await screen.expect("start") }
        XCTAssertEqual(model.input, .viewOnly)
        XCTAssertFalse(model.canControl)
        XCTAssertEqual(connector.connected.count, 1, "只连了画面")
        model.close()
        try await poll { broker.calls.contains("end") }
    }

    func testConfigSetsTheSizesAndAStopIsReported() async throws {
        let screen = ProviderFakeSocket(), input = ProviderFakeSocket()
        let broker = ProviderFakeBroker()
        let model = ProviderViewerModel(target: target(), broker: broker,
                                        connector: RoutingConnector(screen: [screen], input: [input]))
        XCTAssertEqual(model.phase, .connecting)
        model.start()
        _ = try await within { await screen.expect("start") }
        screen.feed(config(width: 640, height: 400))
        try await poll { model.contentSize != nil }
        XCTAssertEqual(model.contentSize, CGSize(width: 640, height: 400))
        XCTAssertEqual(model.displaySize, CGSize(width: 640, height: 400), "点 = 源像素 ÷ 点像素比")
        try await poll { model.input == .ready(profile: .pointer, display: nil) }
        XCTAssertFalse(model.canControl, "第一帧画面到之前不发输入")

        screen.feed(.text(#"{"t":"unavailable","code":"too_many_streams","message":"two viewers already"}"#))
        screen.finish(code: 4429)
        try await poll { if case .stopped = model.phase { return true } else { return false } }
        XCTAssertEqual(model.phase, .stopped(.busy, detail: "two viewers already"))
        model.close()
    }

    func testKeysAndPasteGoOutInOrderOnceTheChannelIsReady() async throws {
        let screen = ProviderFakeSocket(), input = ProviderFakeSocket()
        let model = ProviderViewerModel(target: target(), broker: ProviderFakeBroker(),
                                        connector: RoutingConnector(screen: [screen], input: [input]))
        // 画面还没到：这时按的键不该在之后补发过去。
        model.sendKey(virtualKey: 0x00, down: true)
        model.start()
        _ = try await within { await screen.expect("start") }
        let stream = try await realStream(width: 640, height: 400)
        screen.feed(stream.config)
        screen.feed(stream.key)
        try await poll { model.canControl }
        XCTAssertEqual(model.phase, .streaming)

        model.sendKey(virtualKey: 0x08, down: true)
        model.sendKey(virtualKey: 0x08, down: false)
        model.sendKey(virtualKey: 0x34, down: true)
        model.paste("你好")
        var sent: [String] = []
        for _ in 0..<7 {
            let message = ProviderTestMessage(try await within { await input.sent.take() })
            sent.append([message.type, message["code"] as? String ?? message["text"] as? String ?? "",
                         (message["down"] as? Bool).map { $0 ? "↓" : "↑" } ?? ""].joined())
        }
        XCTAssertEqual(sent, ["keyKeyC↓", "keyKeyC↑", "clipboard你好", "keyMetaLeft↓", "keyKeyV↓", "keyKeyV↑", "keyMetaLeft↑"],
                       "不认识的虚拟键码不发；粘贴是放进对方剪贴板再按一次 ⌘V")
        _ = try await within { await screen.expect("refresh") }
        model.close()
        _ = try await within { await input.expect("release") }
    }

    /// 远程桌面的界面只读 `RemoteDesktopSession`：Provider 的画面、能不能控制、停下的原因都要落到它上面，
    /// 它交来的键鼠要变成 `input-v1` 发出去。
    func testDesktopSessionShowsTheProviderStreamAndSendsItsInput() async throws {
        let screen = ProviderFakeSocket(), input = ProviderFakeSocket()
        let broker = ProviderFakeBroker()
        let connector = RoutingConnector(screen: [screen], input: [input])
        let target = target()
        var opened = 0
        let session = ProviderDesktopSource.session(target: target, maxWidth: 3024, maxHeight: 1964, maxFrameRate: 120) { options in
            opened += 1
            return ProviderViewerModel(target: target, broker: broker, connector: connector, options: options)
        }
        XCTAssertTrue(session.isExternal)
        XCTAssertEqual(session.client.macName, "studio")
        let shown = ProviderTestMailbox<Int>()
        session.receiver.setHandlers(onImage: { image, _ in shown.put(CVPixelBufferGetWidth(image)) }, onCursor: nil)
        var notes: [String] = []
        session.onNote = { notes.append($0) }

        await session.start()
        XCTAssertEqual(session.state, .connecting)
        XCTAssertNotNil(session.notice(macName: "studio", showsClose: false), "连接中盖着遮罩")
        let start = try await within { await screen.expect("start") }
        let box = start["box"] as? [String: Any]
        XCTAssertEqual(box?["w"] as? Int, 3024, "横竖都按长边要")
        XCTAssertEqual(box?["h"] as? Int, 3024)
        XCTAssertEqual(start["maxFps"] as? Int, 120)

        session.send(.key(code: 0x00, down: true, modifiers: []))
        let stream = try await realStream(width: 640, height: 400)
        screen.feed(stream.config)
        screen.feed(stream.key)
        try await poll { session.canControl }
        XCTAssertEqual(session.state, .streaming)
        XCTAssertNil(session.notice(macName: "studio", showsClose: false))
        XCTAssertEqual(session.info?.streamWidth, 640)
        XCTAssertEqual(session.info?.displayWidth, 640)
        let width = try await within { await shown.take() }
        XCTAssertEqual(width, 640, "解好的画面交给了画布接上的显示回调")
        XCTAssertTrue(session.canPaste)
        XCTAssertFalse(session.prefersDirectTouch)
        XCTAssertTrue(session.pictureCarriesPointer, "Mac 目标的指针画在画面里：界面不再显示本机的")
        session.externalMeasured(latency: RemoteDesktopLatency(p50Millis: 48, p95Millis: 90), roundTripMillis: 21)
        XCTAssertEqual(session.statItems.first { $0.kind == .latency }?.value, "48")
        XCTAssertEqual(session.statItems.first { $0.kind == .network }?.value, "21", "读数条上的网络往返用画面源量到的")
        XCTAssertEqual(session.externalActions, [])

        session.send(.move(x: 0.5, y: 0.25))
        session.send(.key(code: 0x08, down: true, modifiers: [.command]))
        session.send(.key(code: 0x08, down: false, modifiers: [.command]))
        session.paste(.text("你好"))
        var sent: [String] = []
        for _ in 0..<10 {
            let message = ProviderTestMessage(try await within { await input.sent.take() })
            sent.append([message.type, message["code"] as? String ?? message["text"] as? String ?? "",
                         (message["down"] as? Bool).map { $0 ? "↓" : "↑" } ?? ""].joined())
        }
        XCTAssertEqual(sent, ["move", "keyMetaLeft↓", "keyKeyC↓", "keyKeyC↑", "keyMetaLeft↑",
                              "clipboard你好", "keyMetaLeft↓", "keyKeyV↓", "keyKeyV↑", "keyMetaLeft↑"],
                       "画面到之前按的键不补发")
        session.paste(.png(Data([1])))
        XCTAssertEqual(notes, [ProviderDesktopPasteError.textOnly.localizedDescription])

        screen.feed(.text(#"{"t":"unavailable","code":"too_many_streams","message":"two viewers already"}"#))
        screen.finish(code: 4429)
        try await poll { session.state.isTerminal }
        XCTAssertEqual(session.state, .ended(ProviderCopy.stopped(.busy) + "\ntwo viewers already"),
                       "出过画面之后停下是「已结束」")
        XCTAssertFalse(session.canControl)
        XCTAssertEqual(opened, 1)

        session.stop()
        XCTAssertEqual(session.state, .idle)
        try await poll { broker.calls.contains("end") }
    }

    func testDesktopSessionOfATouchTargetOffersItsHardwareKeys() async throws {
        let screen = ProviderFakeSocket(), input = ProviderFakeSocket()
        let broker = ProviderFakeBroker()
        broker.profile = "touch"
        let connector = RoutingConnector(screen: [screen], input: [input])
        let target = target(kind: "ios-vm", features: ["screen", "touch", "text", "hardware"])
        let session = ProviderDesktopSource.session(target: target, maxWidth: 1179, maxHeight: 2556, maxFrameRate: nil) { options in
            ProviderViewerModel(target: target, broker: broker, connector: connector, options: options)
        }
        XCTAssertTrue(session.prefersDirectTouch, "还没连上就知道是触摸屏")
        XCTAssertFalse(session.pictureCarriesPointer)
        XCTAssertEqual(session.externalActions, [], "不能控制时不给按钮")
        await session.start()
        _ = try await within { await screen.expect("start") }
        let stream = try await realStream(width: 400, height: 640)
        screen.feed(stream.config)
        screen.feed(stream.key)
        try await poll { session.canControl }
        XCTAssertEqual(session.externalActions.map(\.id), ["home", "power", "volumeUp", "volumeDown"])

        session.send(.button(.left, down: true, clickCount: 1, x: 0.5, y: 0.5, modifiers: []))
        session.send(.button(.left, down: false, clickCount: 1, x: 0.5, y: 0.5, modifiers: []))
        session.perform(session.externalActions[0])
        session.send(.text("hi"))
        var sent: [String] = []
        for _ in 0..<5 {
            let message = ProviderTestMessage(try await within { await input.sent.take() })
            sent.append([message.type, message["phase"] as? String ?? message["name"] as? String ?? message["text"] as? String ?? "",
                         (message["down"] as? Bool).map { $0 ? "↓" : "↑" } ?? ""].joined())
        }
        XCTAssertEqual(sent, ["touchdown", "touchup", "hardwarehome↓", "hardwarehome↑", "texthi"])
        session.stop()
    }

    /// 目标说自己能转向：工具栏多出向左 / 向右两个按钮，点了发 `rotate`；Provider 回 `error` 就是没转成，告诉人一声。
    func testDesktopSessionTurnsATargetThatCanRotate() async throws {
        let screen = ProviderFakeSocket(), input = ProviderFakeSocket()
        let broker = ProviderFakeBroker()
        broker.profile = "touch"
        let connector = RoutingConnector(screen: [screen], input: [input])
        let target = target(kind: "ios-vm", features: ["screen", "touch", "hardware", "rotate"])
        let session = ProviderDesktopSource.session(target: target, maxWidth: 1179, maxHeight: 2556, maxFrameRate: nil) { options in
            ProviderViewerModel(target: target, broker: broker, connector: connector, options: options)
        }
        var notes: [String] = []
        session.onNote = { notes.append($0) }
        await session.start()
        _ = try await within { await screen.expect("start") }
        let stream = try await realStream(width: 400, height: 640)
        screen.feed(stream.config)
        screen.feed(stream.key)
        try await poll { session.canControl }
        XCTAssertEqual(session.externalActions.map(\.id),
                       ["home", "power", "rotate.left", "rotate.right", "volumeUp", "volumeDown"])

        // 没发过 `rotate` 时的 `error` 没有可以告诉人的。
        input.feed(.text(#"{"t":"error","message":"input: bad message"}"#))
        // 等它被读走：读在另一个任务里，不等的话它可能排到 `rotate` 之后才到。
        try await Task.sleep(for: .milliseconds(200))
        session.send(.button(.left, down: true, clickCount: 1, x: 0.5, y: 0.5, modifiers: []))
        session.perform(session.externalActions[3])
        var sent: [String] = []
        for _ in 0..<2 {
            let message = ProviderTestMessage(try await within { await input.sent.take() })
            sent.append(message.type + (message["direction"] as? String ?? ""))
        }
        XCTAssertEqual(sent, ["touch", "rotateright"])
        XCTAssertEqual(notes, [])

        input.feed(.text(#"{"t":"error","message":"the app in front does not turn that way"}"#))
        try await poll { !notes.isEmpty }
        XCTAssertEqual(notes.count, 1, "没转成：说一声")
        input.feed(.text(#"{"t":"error","message":"again"}"#))
        // 转向时那一头自己放开了手指：这里也当它已经抬起，迟到的抬起不再发，发出去的是下一次按下。
        session.send(.button(.left, down: false, clickCount: 1, x: 0.5, y: 0.5, modifiers: []))
        session.send(.button(.left, down: true, clickCount: 1, x: 0.25, y: 0.25, modifiers: []))
        let next = ProviderTestMessage(try await within { await input.sent.take() })
        XCTAssertEqual(next.type + (next["phase"] as? String ?? ""), "touchdown")
        XCTAssertEqual(notes.count, 1, "一次旋转只说一次")
        session.stop()
    }

    private func touchSession(_ features: [String], screen: ProviderFakeSocket, input: ProviderFakeSocket,
                              patience: Duration = .milliseconds(300)) -> RemoteDesktopSession {
        let broker = ProviderFakeBroker()
        broker.profile = "touch"
        let connector = RoutingConnector(screen: [screen], input: [input])
        let target = target(kind: "ios-vm", features: features)
        let source = ProviderDesktopSource(target: target) { options in
            ProviderViewerModel(target: target, broker: broker, connector: connector, options: options)
        }
        source.followPatience = patience
        return RemoteDesktopSession(client: .standIn(name: "phone"), maxWidth: 1179, maxHeight: 2556, source: source)
    }

    private func rotations(_ input: ProviderFakeSocket, count: Int) async throws -> [String] {
        var found: [String] = []
        while found.count < count {
            let message = ProviderTestMessage(try await within { await input.sent.take() })
            if message.type == "rotate" { found.append(message["direction"] as? String ?? "") }
        }
        return found
    }

    /// 还没连上就转了：连上之后补上。竖变横往右、横变竖往左；画面一换过来就不再转。
    func testTargetFollowsTheDeviceOnceItCanBeControlled() async throws {
        let screen = ProviderFakeSocket(), input = ProviderFakeSocket()
        let session = touchSession(["screen", "touch", "rotate"], screen: screen, input: input, patience: .seconds(5))
        await session.start()
        session.followDevice(landscape: true)
        _ = try await within { await screen.expect("start") }
        let stream = try await realStream(width: 400, height: 640)
        screen.feed(stream.config)
        screen.feed(stream.key)
        let right = try await rotations(input, count: 1)
        XCTAssertEqual(right, ["right"])
        screen.feed(config(width: 640, height: 400))
        try await poll { (session.info?.displayWidth ?? 0) > (session.info?.displayHeight ?? 0) }
        try await Task.sleep(for: .milliseconds(150))

        session.followDevice(landscape: true)
        session.followDevice(landscape: false)
        let left = try await rotations(input, count: 1)
        XCTAssertEqual(left, ["left"], "已经是横的就不再往横里转")
        session.stop()
    }

    /// 目标停在另一种横上时，第一下只转了半圈、画面还是横的：同一个方向再来一下，最多两下。
    func testFollowingTriesTheSameWayOnceMoreThenGivesUp() async throws {
        let screen = ProviderFakeSocket(), input = ProviderFakeSocket()
        let session = touchSession(["screen", "touch", "rotate"], screen: screen, input: input)
        await session.start()
        _ = try await within { await screen.expect("start") }
        let stream = try await realStream(width: 640, height: 400)
        screen.feed(stream.config)
        screen.feed(stream.key)
        try await poll { session.canControl }
        session.followDevice(landscape: false)
        let turns = try await rotations(input, count: 2)
        XCTAssertEqual(turns, ["left", "left"])
        try await Task.sleep(for: .milliseconds(700))
        session.perform(try XCTUnwrap(session.externalActions.first { $0.id == "rotate.right" }))
        let next = try await rotations(input, count: 1)
        XCTAssertEqual(next, ["right"], "没有第三下；自己点的照常")
        session.stop()
    }

    /// 前台的应用转不了（手机的主屏幕）：留在原处，不出声，也不再试。
    func testFollowingIsSilentWhenTheTargetCannotTurn() async throws {
        let screen = ProviderFakeSocket(), input = ProviderFakeSocket()
        let session = touchSession(["screen", "touch", "rotate"], screen: screen, input: input)
        var notes: [String] = []
        session.onNote = { notes.append($0) }
        await session.start()
        _ = try await within { await screen.expect("start") }
        let stream = try await realStream(width: 400, height: 640)
        screen.feed(stream.config)
        screen.feed(stream.key)
        try await poll { session.canControl }
        session.followDevice(landscape: true)
        _ = try await rotations(input, count: 1)
        input.feed(.text(#"{"t":"error","message":"the app in front does not turn that way"}"#))
        try await Task.sleep(for: .milliseconds(700))
        session.send(.button(.left, down: true, clickCount: 1, x: 0.5, y: 0.5, modifiers: []))
        let next = ProviderTestMessage(try await within { await input.sent.take() })
        XCTAssertEqual(next.type, "touch")
        XCTAssertEqual(notes, [])
        session.stop()
    }

    /// App 切换器：一根手指从底边上滑、停一下再抬起；划的时候别的手指不掺进来。
    func testSystemGesturesArePlayedAsOneFinger() async throws {
        let screen = ProviderFakeSocket(), input = ProviderFakeSocket()
        let session = touchSession(["screen", "touch"], screen: screen, input: input)
        await session.start()
        _ = try await within { await screen.expect("start") }
        let stream = try await realStream(width: 400, height: 640)
        screen.feed(stream.config)
        screen.feed(stream.key)
        try await poll { session.canControl }
        XCTAssertEqual(session.externalActions, [])
        XCTAssertEqual(session.externalGestures.map(\.id),
                       ["gesture.appSwitcher", "gesture.controlCenter", "gesture.notifications"])
        session.perform(session.externalGestures[0])
        session.send(.button(.left, down: true, clickCount: 1, x: 0.1, y: 0.1, modifiers: []))
        var phases: [String] = [], last = 0.0, first = 0.0
        while phases.last != "up" {
            let message = ProviderTestMessage(try await within { await input.sent.take() })
            guard message.type == "touch" else { continue }
            let y = message["y"] as? Double ?? -1
            if phases.isEmpty { first = y }
            last = y
            phases.append(message["phase"] as? String ?? "")
        }
        XCTAssertEqual(phases.filter { $0 == "down" }.count, 1)
        XCTAssertEqual(phases.first, "down")
        XCTAssertGreaterThan(first, 0.99, "从底边起手，Provider 才认成边缘手势")
        XCTAssertEqual(last, 0.55, accuracy: 0.001)
        session.stop()
    }

    func testDesktopSessionReportsAMissingAuthorizationAndCanRetry() async throws {
        let target = target()
        var attempts = 0
        let session = ProviderDesktopSource.session(target: target, maxWidth: 1920, maxHeight: 1080, maxFrameRate: nil) { _ in
            attempts += 1
            return nil
        }
        await session.start()
        XCTAssertEqual(session.state, .failed(ProviderCopy.stopped(.needsAuthorization)))
        XCTAssertEqual(session.notice(macName: "studio", showsClose: false)?.actions, [.retry])
        await session.start()
        XCTAssertEqual(attempts, 2, "重试会再建一次查看器")
        session.stop()
    }

    func testTouchTargetSendsTextDirectlyAndReleasesWhenTheScreenTurns() async throws {
        let screen = ProviderFakeSocket(), input = ProviderFakeSocket()
        let broker = ProviderFakeBroker()
        broker.profile = "touch"
        let model = ProviderViewerModel(target: target(kind: "ios-vm", features: ["screen", "touch", "text", "hardware"]),
                                        broker: broker, connector: RoutingConnector(screen: [screen], input: [input]))
        model.start()
        _ = try await within { await screen.expect("start") }
        let stream = try await realStream(width: 640, height: 400)
        screen.feed(stream.config)
        screen.feed(stream.key)
        try await poll { model.canControl }
        XCTAssertEqual(model.profile, .touch)

        model.send(.touch(.down, x: 0.5, y: 0.5))
        model.paste("hi")
        screen.feed(config(width: 400, height: 640))
        try await poll { model.contentSize == CGSize(width: 400, height: 640) }
        var sent: [String] = []
        for _ in 0..<3 { sent.append(ProviderTestMessage(try await within { await input.sent.take() }).type) }
        XCTAssertEqual(sent, ["touch", "text", "release"], "转向时先放开按着的触摸：它在新画面上已经对不上位置")
        model.close()
    }

    func testMacCanvasHidesFallbackCursorForProviderTargetsAndCastsShadowDownward() {
        let viewOnlyTarget = target(features: ["screen"], privilege: "view")
        let pointerSession = ProviderDesktopSource.session(target: viewOnlyTarget, maxWidth: 1920, maxHeight: 1080,
                                                           maxFrameRate: 60) { _ in nil }
        defer { pointerSession.stop() }
        XCTAssertTrue(pointerSession.pictureCarriesPointer)

        let canvas = RemoteDesktopCanvasNSView(session: pointerSession)
        defer { canvas.teardown() }
        XCTAssertEqual(canvas.layer?.isGeometryFlipped, true)
        XCTAssertEqual(canvas.cursorLayer.shadowOffset, CGSize(width: 0, height: 1),
                       "翻转坐标系下阴影必须向下偏移，不能沿用默认 (0, -3) 导致向上浮起")
        XCTAssertEqual(canvas.cursorLayer.shadowRadius, 1.0)
        XCTAssertEqual(canvas.cursorLayer.shadowOpacity, 0.25)

        let size = CGSize(width: 800, height: 500)
        canvas.frame = CGRect(origin: .zero, size: size)
        // 仅查看（canControl == false）：Provider 桌面画面自带指针，画布不得再画默认居中箭头。
        pointerSession.externalConfigured(displaySize: size, streamWidth: 800, streamHeight: 500,
                                          canControl: false, controlNote: nil)
        canvas.update(displaySize: size)
        canvas.update(canControl: false)
        canvas.layoutSubtreeIfNeeded()
        XCTAssertTrue(canvas.cursorLayer.isHidden, "Provider 仅查看时不应叠画默认居中光标")

        // 可控制但鼠标不在窗口内（mouseInside == false）：同样不得叠画默认居中箭头。
        pointerSession.externalConfigured(displaySize: size, streamWidth: 800, streamHeight: 500,
                                          canControl: true, controlNote: nil)
        canvas.update(canControl: true)
        canvas.layoutSubtreeIfNeeded()
        XCTAssertTrue(canvas.cursorLayer.isHidden, "Provider 鼠标移出窗口时不应叠画默认居中光标")

        // iOS 虚拟机触摸屏目标（prefersDirectTouch == true）：同样不画鼠标箭头。
        let touchTarget = target(kind: "ios-vm", features: ["screen", "touch"], privilege: "view")
        let touchSession = ProviderDesktopSource.session(target: touchTarget, maxWidth: 1179, maxHeight: 2556,
                                                         maxFrameRate: 60) { _ in nil }
        defer { touchSession.stop() }
        XCTAssertTrue(touchSession.prefersDirectTouch)
        let touchCanvas = RemoteDesktopCanvasNSView(session: touchSession)
        defer { touchCanvas.teardown() }
        touchCanvas.frame = CGRect(origin: .zero, size: CGSize(width: 400, height: 800))
        touchSession.externalConfigured(displaySize: CGSize(width: 400, height: 800), streamWidth: 400, streamHeight: 800,
                                        canControl: false, controlNote: nil)
        touchCanvas.update(displaySize: CGSize(width: 400, height: 800))
        touchCanvas.update(canControl: false)
        touchCanvas.layoutSubtreeIfNeeded()
        XCTAssertTrue(touchCanvas.cursorLayer.isHidden, "触摸屏目标不应画鼠标光标")
    }
}

/// 按地址把连接分给画面或输入：两个通道同时来连，顺序不定。
private final class RoutingConnector: ProviderSocketConnector, @unchecked Sendable {
    private let lock = NSLock()
    private var screen: [ProviderFakeSocket]
    private var input: [ProviderFakeSocket]

    init(screen: [ProviderFakeSocket], input: [ProviderFakeSocket]) {
        self.screen = screen
        self.input = input
    }

    func connect(to url: URL, subprotocols: [String]) async throws -> any ProviderSocket {
        let socket = lock.withLock { () -> ProviderFakeSocket? in
            if url.path.hasSuffix("/input") { return input.isEmpty ? nil : input.removeFirst() }
            return screen.isEmpty ? nil : screen.removeFirst()
        }
        guard let socket else { throw ProviderSocketError.handshake(status: nil) }
        return socket
    }
}
