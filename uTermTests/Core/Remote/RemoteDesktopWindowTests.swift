import CoreGraphics
import CoreVideo
import os
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 远程桌面「只看一个窗口」：窗口列表、按窗口开流、画面范围变了之后的几何更新。
///
/// 采集换成合成画面（测试进程没有屏幕录制授权），其余是生产代码：真服务端、真连接、真客户端与会话。
@MainActor
final class RemoteDesktopWindowTests: XCTestCase {
    // MARK: - 端到端

    func test_lists_windows_then_streams_one_and_follows_its_geometry() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "uTerm — RemoteProtocol.swift", bounds: CGRect(x: 200, y: 100, width: 951, height: 639)),
                       (id: 43, app: "Google Chrome", title: "", bounds: CGRect(x: 0, y: 30, width: 1200, height: 800))]
        XCTAssertTrue(client.supportsDesktopWindows, "新版 Mac 握手时报 desktop-windows 能力")

        // 1. 列表原样到达，顺序不变。
        let list = try await client.desktopWindows()
        XCTAssertNil(list.message)
        XCTAssertEqual(list.windows.map(\.id), [42, 43])
        XCTAssertEqual(list.windows[0].menuTitle, "uTerm — RemoteProtocol.swift")
        XCTAssertEqual(list.windows[0].menuDetail, "Xcode · 951×639")
        XCTAssertEqual(list.windows[1].menuTitle, "Google Chrome", "没标题的窗口用 App 名")
        XCTAssertEqual(list.windows[1].menuDetail, "1200×800")
        XCTAssertNil(list.icons, "Mac 没取到图标时不带这个键")

        // 图标随列表来，只带列表里出现的 App。
        mac.windowIcons = ["Xcode": Data([0x89, 0x50]), "已经退出的 App": Data([1])]
        let withIcons = try await client.desktopWindows()
        XCTAssertEqual(withIcons.icons.map { Set($0.keys) }, ["Xcode"])

        // 2. 先看整块显示器，再换成只看 42 号窗口：重开流，Mac 先把它提到最前，采集目标是那个窗口。
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        XCTAssertNil(session.info?.windowID)
        XCTAssertEqual(mac.openedWindows, [nil])
        XCTAssertEqual(mac.latestSource?.observesGeometry, false, "整块显示器的流不订几何")

        await session.switchWindow(to: 42)
        XCTAssertEqual(session.state, .streaming)
        let info = try XCTUnwrap(session.info)
        XCTAssertEqual(info.windowID, 42)
        XCTAssertEqual(info.windowTitle, "uTerm — RemoteProtocol.swift")
        XCTAssertEqual(info.displayWidth, 951, "归一化坐标与画面比例按窗口的点尺寸算")
        XCTAssertEqual(info.displayHeight, 639)
        // 窗口 1902×1278 像素，比手机要的框小：不放大，原样。
        XCTAssertEqual(info.streamWidth, 1902)
        XCTAssertEqual(info.streamHeight, 1278)
        // 默认要「独立键鼠」：输入直接投给窗口所在的进程，开流前不把 App 变成当前 App。
        XCTAssertEqual(mac.surfacedWindows, [42])
        XCTAssertTrue(mac.raisedWindows.isEmpty)
        XCTAssertEqual(mac.independentInputs, [false, true], "整块显示器不要，窗口要")
        XCTAssertEqual(mac.openedWindows, [nil, 42])
        XCTAssertEqual(session.contentFraction, CGSize(width: 1, height: 1))
        let source = try XCTUnwrap(mac.latestSource)
        XCTAssertTrue(source.observesGeometry)

        // 3. 光挪位置：注入与光标回报按新位置算，主控端不用知道（尺寸和占比都没变）。
        source.report(.whole(CGRect(x: 500, y: 300, width: 951, height: 639)))
        let moved = await waitUntil { mac.injector.allBounds.last == CGRect(x: 500, y: 300, width: 951, height: 639) }
        XCTAssertTrue(moved, "窗口挪了，注入的范围要跟着走")
        XCTAssertEqual(session.info?.displayWidth, 951)

        // 4. 窗口变大（或菜单伸出窗口）：系统把新范围缩进同一帧，下边空出一截。主控端收到新的点尺寸与占比。
        let grown = RemoteDesktopFrameGeometry(bounds: CGRect(x: 500, y: 300, width: 1200, height: 700),
                                               contentFraction: CGSize(width: 1, height: 0.868))
        source.report(grown)
        let updated = await waitUntil { session.info?.displayWidth == 1200 }
        XCTAssertTrue(updated, "几何更新没到主控端")
        XCTAssertEqual(session.info?.displayHeight, 700)
        XCTAssertEqual(session.contentFraction.width, 1, accuracy: 0.0001)
        XCTAssertEqual(session.contentFraction.height, 0.868, accuracy: 0.0001)
        XCTAssertEqual(mac.injector.allBounds.last, grown.bounds)

        // 5. 再重开一条流（换回整块显示器）：占比回到 1，不带着上一条流的裁切。
        await session.switchWindow(to: nil)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertNil(session.info?.windowID)
        XCTAssertEqual(session.contentFraction, CGSize(width: 1, height: 1))
        XCTAssertEqual(session.info?.displayWidth, 1512)
        XCTAssertEqual(mac.openedWindows, [nil, 42, nil])
    }

    func test_fits_window_to_viewer_canvas_and_restores_it_afterwards() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        let original = CGRect(x: 200, y: 100, width: 1512, height: 874)
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: original),
                       (id: 43, app: "Google Chrome", title: "B", bounds: CGRect(x: 0, y: 30, width: 1200, height: 800))]
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }

        // 1. 按手机画布（Duo 内屏横握，扣掉顶栏）开：Mac 先把窗口调成这么大，流按调好的尺寸来。
        await session.switchWindow(to: 42, fit: CGSize(width: 951, height: 619))
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.fittedWindows.map(\.id), [42])
        XCTAssertEqual(mac.fittedWindows.last?.size, CGSize(width: 951, height: 619))
        XCTAssertEqual(session.info?.displayWidth, 951)
        XCTAssertEqual(session.info?.displayHeight, 619)
        XCTAssertEqual(session.info?.streamWidth, 1902, "窗口 2 倍像素没超过手机要的框：原样，不缩")
        XCTAssertTrue(mac.restoredWindows.isEmpty)

        // 2. 转屏：画布变了，按新的再调一次；中间窗口先回到原位，最初的位置没丢。
        await session.refitWindow(to: CGSize(width: 669, height: 901))
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.fittedWindows.last?.size, CGSize(width: 669, height: 901))
        XCTAssertEqual(session.info?.displayWidth, 669)
        XCTAssertEqual(session.info?.displayHeight, 901)
        // 差不到 8 点不重调（键盘条收放之类的抖动）。
        let fitsBefore = mac.fittedWindows.count
        await session.refitWindow(to: CGSize(width: 672, height: 905))
        XCTAssertEqual(mac.fittedWindows.count, fitsBefore)

        // 3. 换去看另一个窗口：先前那个放回最初的位置和大小。
        await session.switchWindow(to: 43)
        XCTAssertEqual(session.state, .streaming)
        let restored = await waitUntil { mac.windows.first { $0.id == 42 }?.bounds == original }
        XCTAssertTrue(restored, "换窗口后先前调过大小的窗口应还原：\(mac.restoredWindows)")
        XCTAssertEqual(mac.fittedWindows.count, fitsBefore, "没带 fit 的不调大小")

        // 4. 要的比 App 的最小窗口还小：得到的是最小尺寸，流照开。
        await session.switchWindow(to: 43, fit: CGSize(width: 300, height: 200))
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(session.info?.displayWidth, 400)
        XCTAssertEqual(session.info?.displayHeight, 350)

        // 5. 关掉屏幕：窗口放回去。
        session.stop()
        let back = await waitUntil { mac.windows.first { $0.id == 43 }?.bounds == CGRect(x: 0, y: 30, width: 1200, height: 800) }
        XCTAssertTrue(back, "停流后窗口应还原：\(mac.restoredWindows)")
    }

    func test_refit_never_races_with_restore() async throws {
        // 2026-11-17 真机：转屏时主控端「停流 → 按新尺寸再开」，Mac 停流时的还原是异步的，和新的调大小互相抢，
        // 还原落在后面窗口就回到了原来的大尺寸。重调同一个窗口时不该有还原。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        let original = CGRect(x: 200, y: 100, width: 1512, height: 874)
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: original)]
        mac.restoreDelay = .milliseconds(300)
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: CGSize(width: 669, height: 897))
        XCTAssertEqual(session.state, .streaming)
        // 连着转两次屏。
        await session.refitWindow(to: CGSize(width: 951, height: 669))
        await session.refitWindow(to: CGSize(width: 678, height: 466))
        XCTAssertEqual(session.state, .streaming)
        // 等过还原的宽限期和它的耗时：窗口仍是最后要的大小，中间一次还原都没发生。
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(mac.windows[0].bounds.size, CGSize(width: 678, height: 466), "窗口被还原抢了回去：\(mac.restoredWindows)")
        XCTAssertTrue(mac.restoredWindows.isEmpty, "重调同一个窗口时不该还原：\(mac.restoredWindows)")
        XCTAssertEqual(session.info?.displayWidth, 678)
        // 真的不看了：放回最初的位置和大小。
        session.stop()
        let back = await waitUntil { mac.windows[0].bounds == original }
        XCTAssertTrue(back, "停流后窗口应还原到最初的大小：\(mac.windows[0].bounds)")
    }

    // MARK: - 服务端停掉、随即释放

    /// 服务端停掉、没人再持有它，而连接的关闭通知要晚一拍才到：照样要收尾（调过大小的窗口放回去、停采集），
    /// 收完服务端才释放。连接只拿着不持有的引用时，它会和服务端一起没掉，窗口就停在调过的大小上。
    func test_connection_cleans_up_after_stopped_server_is_released() async throws {
        let mac = FakeDesktopMac()
        let original = CGRect(x: 200, y: 100, width: 1512, height: 874)
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: original)]
        let isReleased = try await streamFittedWindowThenStopServer(mac)

        let restored = await waitUntil { mac.windows.first?.bounds == original }
        XCTAssertTrue(restored, "连接断开后窗口没放回去：\(mac.restoredWindows)")
        XCTAssertEqual(mac.latestSource?.stopped, true, "采集没停")
        let released = await waitUntil { isReleased() }
        XCTAssertTrue(released, "收完尾服务端还没释放：和连接互相持有着")
    }

    /// 同上，但关闭时连接还被没做完的请求占着（比服务端活得久）：以前收尾时访问已释放的服务端，
    /// 整个进程中断（2026-12-16、12-19 测试宿主的崩溃报告，`didClose` → `swift_abortRetainUnowned`）。
    func test_connection_busy_with_a_request_outlives_stopped_server() async throws {
        let mac = FakeDesktopMac()
        let original = CGRect(x: 200, y: 100, width: 1512, height: 874)
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: original)]
        let hold = RequestHold()
        let isReleased = try await streamFittedWindowThenStopServer(mac, whileListingWindowsHeldBy: hold)

        let restored = await waitUntil { mac.windows.first?.bounds == original }
        XCTAssertTrue(restored, "连接断开后窗口没放回去：\(mac.restoredWindows)")
        hold.isOpen = true
        let released = await waitUntil { isReleased() }
        XCTAssertTrue(released, "请求做完后服务端还没释放")
    }

    /// 让一条请求停在半路，直到用例放行。
    @MainActor
    private final class RequestHold {
        var isWaiting = false
        var isOpen = false

        func wait() async {
            isWaiting = true
            while !isOpen { try? await Task.sleep(for: .milliseconds(3)) }
        }
    }

    /// 开一扇调过大小的窗口，然后停掉服务端。返回时用例这边已经不持有服务端了；返回的闭包问它释放了没有。
    private func streamFittedWindowThenStopServer(_ mac: FakeDesktopMac,
                                                  whileListingWindowsHeldBy hold: RequestHold? = nil)
        async throws -> @MainActor () -> Bool {
        let (server, client) = try await makeRig(mac: mac)
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        await session.switchWindow(to: 42, fit: CGSize(width: 951, height: 619))
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.windows.first?.bounds.width, 951)
        if let hold {
            server.desktopEnvironment.screenCaptureAuthorized = {
                await hold.wait()
                return true
            }
            Task { _ = try? await client.desktopWindows() }
            let waiting = await waitUntil { hold.isWaiting }
            XCTAssertTrue(waiting, "请求没到 Mac")
        }
        server.stop()
        return { [weak server] in server == nil }
    }

    // MARK: - 锁屏时调不动窗口

    func test_locked_mac_sends_no_picture_until_the_window_is_fitted() async throws {
        // 2026-11-25 真机：Mac 锁屏 + 息屏时从手机接管 Claude 的窗口，辅助功能改不动它的大小（锁屏时），流照开、
        // 第一帧就是原来的宽尺寸，手机上下两大条黑边，解锁后也没人再去调。应当：画面先不发、按要调成的大小告诉手机；
        // 解锁后调好，第一帧就是调好尺寸的画面；不看了照常放回原处。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        // 画面取小一点：测试里现场生成大画面要几百毫秒。
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        let original = CGRect(x: 0, y: 30, width: 800, height: 500)
        mac.windows = [(id: 42, app: "Claude", title: "Claude", bounds: original)]
        mac.screenLocked = true
        mac.screen.locked = true
        mac.fitRefusedWhileLocked = true
        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        defer { session.stop() }

        // 锁着的这段时间：单窗口不憋首帧也不盖解锁遮罩，直接按窗口当前大小出画面、支持按进程直操。
        await session.switchWindow(to: 42, fit: CGSize(width: 400, height: 300))
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.refusedFits.map(\.id), [42], "锁着屏，调大小没生效")
        let info = try XCTUnwrap(session.info)
        XCTAssertEqual(info.displayWidth, 800, "锁屏接入：先报窗口实际大小")
        XCTAssertEqual(info.displayHeight, 500)

        let source = try XCTUnwrap(mac.latestSource)
        for _ in 0..<4 {
            source.emit()
            try await Task.sleep(for: .milliseconds(80))
        }
        let locked = await waitUntil { session.screen.locked }
        XCTAssertTrue(locked, "手机应收到锁屏状态")
        let shownWhileLocked = await waitUntil(4) { session.stats.totalFrames > 0 }
        XCTAssertTrue(shownWhileLocked, "锁屏时单窗口应立即出画面，不再黑屏等解锁")
        XCTAssertEqual(session.lockPrompt(macName: "测试 Mac"), .none, "单窗口锁屏接入不盖解锁遮罩")
        XCTAssertEqual(mac.windows[0].bounds, original)

        // 解锁：Mac 自己把窗口调好，流原地换成新尺寸。
        mac.screenLocked = false
        mac.screen.locked = false
        let fitted = await waitUntil { mac.windows[0].bounds.size == CGSize(width: 400, height: 300) }
        XCTAssertTrue(fitted, "解锁后应把窗口调成要的大小：\(mac.windows[0].bounds)")
        let resizedInfo = await waitUntil(6) { session.info?.displayWidth == 400 && session.info?.displayHeight == 300 }
        XCTAssertTrue(resizedInfo, "解锁适配后排版应切到新尺寸：\(String(describing: session.info))")
        XCTAssertEqual(source.retargetedSizes.map { [$0.width, $0.height] }, [[800, 600]], "流原地换成调好的尺寸")
        XCTAssertEqual(session.stats.decodeFailures, 0)

        // 不看了：放回原来的位置和大小。
        session.stop()
        let back = await waitUntil { mac.windows[0].bounds == original }
        XCTAssertTrue(back, "停流后窗口应还原：\(mac.windows[0].bounds)")
    }

    func test_window_that_never_fits_is_shown_as_it_is_once_unlocked() async throws {
        // App 本来就不让改大小（锁不锁屏都一样）：锁屏时直接按实际大小放画面，解锁后也保持实际大小、不报错。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        let original = CGRect(x: 0, y: 30, width: 400, height: 250)
        mac.windows = [(id: 42, app: "Claude", title: "Claude", bounds: original)]
        mac.screenLocked = true
        mac.screen.locked = true
        mac.fitRefused = true
        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: CGSize(width: 400, height: 300))
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(session.info?.displayHeight, 250)

        let source = try XCTUnwrap(mac.latestSource)
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                source.emit()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { ticker.cancel() }
        let shownWhileLocked = await waitUntil(4) { session.stats.totalFrames > 0 }
        XCTAssertTrue(shownWhileLocked, "锁屏时按窗口实际大小立即出画面")

        mac.screenLocked = false
        mac.screen.locked = false
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(session.info?.displayHeight, 250, "排版保持窗口实际大小")
        XCTAssertEqual(mac.windows[0].bounds, original)
        XCTAssertTrue(mac.restoredWindows.isEmpty, "窗口没动过，不用还原")
    }

    func test_window_left_at_the_last_size_is_fitted_even_if_the_first_try_after_unlock_fails() async throws {
        // 2026-11-27 真机：窗口还是上一次连接调成的大小（手机键盘弹着时的 1426×514），锁屏时接管要 1426×1003；
        // 锁屏期间先直接出画面，解锁后头两次调不动也应当接着试，直到调成要的大小。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        let leftover = CGRect(x: 0, y: 30, width: 400, height: 150)
        mac.windows = [(id: 42, app: "Claude", title: "Claude", bounds: leftover)]
        mac.screenLocked = true
        mac.screen.locked = true
        mac.fitRefusedWhileLocked = true
        mac.fitRefusalsAfterUnlock = 2
        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        defer { session.stop() }

        await session.switchWindow(to: 42, fit: CGSize(width: 400, height: 300))
        XCTAssertEqual(session.info?.displayHeight, 150)
        let source = try XCTUnwrap(mac.latestSource)
        source.emit()
        let shownWhileLocked = await waitUntil(4) { session.stats.totalFrames > 0 }
        XCTAssertTrue(shownWhileLocked)

        mac.screenLocked = false
        mac.screen.locked = false
        let fitted = await waitUntil(6) { mac.windows[0].bounds.size == CGSize(width: 400, height: 300) }
        XCTAssertTrue(fitted, "解锁后头两次调不动，之后应调成要的大小：\(mac.windows[0].bounds)")
        let resized = await waitUntil(6) { session.info?.displayHeight == 300 }
        XCTAssertTrue(resized)
        XCTAssertEqual(mac.fitRefusalsAfterUnlock, 0)
    }

    func test_refit_refused_while_locked_is_applied_after_unlock() async throws {
        // 看着的时候 Mac 锁了屏，手机弹出键盘：调不动，画面照旧走；解锁后应把窗口调成键盘弹着时要的大小，
        // 不能一直留着之前的大小（2026-11-27 真机：下次连上来窗口还是上一次的大小）。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        mac.windows = [(id: 42, app: "Claude", title: "Claude", bounds: CGRect(x: 0, y: 30, width: 800, height: 500))]
        mac.fitRefusedWhileLocked = true
        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: CGSize(width: 400, height: 300))
        XCTAssertEqual(mac.windows[0].bounds.size, CGSize(width: 400, height: 300))
        let source = try XCTUnwrap(mac.latestSource)
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                source.emit()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { ticker.cancel() }
        let shown = await waitUntil { session.stats.totalFrames > 0 }
        XCTAssertTrue(shown)

        mac.screenLocked = true
        mac.screen.locked = true
        await session.refitWindow(to: CGSize(width: 400, height: 160))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(mac.windows[0].bounds.size, CGSize(width: 400, height: 300), "锁着屏，调不动")
        XCTAssertEqual(session.state, .streaming)

        mac.screenLocked = false
        mac.screen.locked = false
        let fitted = await waitUntil(6) { mac.windows[0].bounds.size == CGSize(width: 400, height: 160) }
        XCTAssertTrue(fitted, "解锁后应按键盘弹着时要的大小调：\(mac.windows[0].bounds)")
        let corrected = await waitUntil { session.info?.displayHeight == 160 }
        XCTAssertTrue(corrected, "排版应换成调好的大小：\(String(describing: session.info))")
    }

    func test_refit_that_keeps_the_size_ends_the_resize_veil_right_away() async throws {
        // 2026-12-07 审查：窗口改不动（或本来就是这个大小）时视频像素数不变，换尺寸的过渡以前只在像素数变了才收，
        // 手机上那张模糊的旧画面要盖着新画面整整 `retargetGrace`（1.5 秒）。Mac 放开冻结时总会发一份几何，收到就该收掉。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        mac.windows = [(id: 42, app: "Claude", title: "Claude", bounds: CGRect(x: 0, y: 30, width: 800, height: 500))]
        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: CGSize(width: 400, height: 300))
        let source = try XCTUnwrap(mac.latestSource)
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                source.emit()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { ticker.cancel() }
        let shown = await waitUntil { session.stats.totalFrames > 0 }
        XCTAssertTrue(shown)

        mac.fitRefused = true
        await session.refitWindow(to: CGSize(width: 400, height: 160))
        XCTAssertTrue(session.isTransitioningSize, "发出原地换尺寸就进入过渡")
        let ended = await waitUntil(1) { !session.isTransitioningSize }
        XCTAssertTrue(ended, "窗口改不动、像素数没变：Mac 回了几何就该收掉过渡，不等 1.5 秒")
        XCTAssertEqual(mac.windows[0].bounds.size, CGSize(width: 400, height: 300))
    }

    func test_unlocked_mac_never_holds_the_picture() async throws {
        // 没锁屏时调不动（App 不让改）：照旧马上放画面，不等。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        mac.windows = [(id: 42, app: "Claude", title: "Claude", bounds: CGRect(x: 0, y: 30, width: 400, height: 250))]
        mac.fitRefused = true
        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: CGSize(width: 400, height: 300))
        XCTAssertEqual(session.info?.displayHeight, 250)
        let shown = await waitUntil { session.stats.totalFrames > 0 }
        XCTAssertTrue(shown, "开流就有第一帧")
        XCTAssertTrue(mac.restoredWindows.isEmpty)
    }

    func test_fit_wait_rule() {
        let fit = CGSize(width: 1426, height: 1003)
        XCTAssertTrue(RemoteWindowFitWait.mustWait(fit: fit, window: CGSize(width: 2304, height: 1204), resized: false, locked: true),
                      "2026-11-25 真机：锁着屏、窗口没动")
        XCTAssertFalse(RemoteWindowFitWait.mustWait(fit: fit, window: CGSize(width: 2304, height: 1204), resized: false, locked: false),
                       "没锁屏：App 不让改，等也没用")
        XCTAssertFalse(RemoteWindowFitWait.mustWait(fit: fit, window: CGSize(width: 1500, height: 1003), resized: true, locked: true),
                       "改动过（App 的最小尺寸比要的大）：已经尽力了")
        XCTAssertFalse(RemoteWindowFitWait.mustWait(fit: fit, window: CGSize(width: 1426, height: 1004), resized: false, locked: true),
                       "本来就是这个大小（差 1 点以内）")
        XCTAssertTrue(RemoteWindowFitWait.mustWait(fit: fit, window: CGSize(width: 1425, height: 515), resized: false, locked: false,
                                                   unlockedFor: .milliseconds(0)),
                      "2026-11-27 真机：刚解锁那一下调不动，接着试")
        XCTAssertTrue(RemoteWindowFitWait.mustWait(fit: fit, window: CGSize(width: 1425, height: 515), resized: false, locked: false,
                                                   unlockedFor: RemoteWindowFitWait.unlockGrace - .milliseconds(1)))
        XCTAssertFalse(RemoteWindowFitWait.mustWait(fit: fit, window: CGSize(width: 1425, height: 515), resized: false, locked: false,
                                                    unlockedFor: RemoteWindowFitWait.unlockGrace),
                       "解锁后试够了还调不成：App 不让改，放行")
        XCTAssertFalse(RemoteWindowFitWait.mustWait(fit: fit, window: CGSize(width: 1426, height: 1003), resized: false, locked: false,
                                                    unlockedFor: .zero), "调好了")
        let window = RemoteDesktopDisplay(id: 2, bounds: CGRect(x: 0, y: 30, width: 2304, height: 1204),
                                          pixelWidth: 4608, pixelHeight: 2408, windowID: 42)
        let announced = RemoteWindowFitWait.announced(fit: CGSize(width: 1425.6, height: 1003.2), window: window)
        XCTAssertEqual(announced.bounds, CGRect(x: 0, y: 30, width: 1426, height: 1003))
        XCTAssertEqual(announced.pixelWidth, 2852)
        XCTAssertEqual(announced.pixelHeight, 2006)
        XCTAssertEqual(announced.windowID, 42)
        XCTAssertEqual(announced.id, 2)
    }

    // MARK: - 原地换尺寸

    func test_refit_resizes_the_window_in_place_without_reopening_the_stream() async throws {
        // 转屏、键盘弹出收起：新的 Mac 不停流，改窗口大小、流原地换成新尺寸，新的点尺寸和像素数随几何更新到主控端。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        let original = CGRect(x: 200, y: 100, width: 1512, height: 874)
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: original)]
        let session = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2006)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: CGSize(width: 1426, height: 1003))
        let showing = await waitUntil { session.state == .streaming && !session.awaitingFirstFrame }
        XCTAssertTrue(showing)
        XCTAssertEqual(session.info?.streamWidth, 2852)
        XCTAssertEqual(mac.openedWindows.count, 1)

        var left = false
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                if session.state != .streaming { left = true }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        // 弹出键盘：画布变矮。
        await session.refitWindow(to: CGSize(width: 1426, height: 535))
        let resized = await waitUntil { session.info?.displayHeight == 535 && session.info?.streamHeight == 1070 }
        watcher.cancel()
        XCTAssertTrue(resized, "新的点尺寸和像素数应随几何更新到：\(String(describing: session.info))")
        XCTAssertEqual(session.info?.displayWidth, 1426)
        XCTAssertEqual(session.info?.streamWidth, 2852)
        XCTAssertEqual(mac.windows[0].bounds.size, CGSize(width: 1426, height: 535))
        XCTAssertEqual(mac.openedWindows.count, 1, "没有重开采集")
        XCTAssertFalse(left, "全程都在放，没有停流")
        XCTAssertEqual(session.windowFit, CGSize(width: 1426, height: 535))
        // 换完之后画面接着来。
        let before = session.stats.totalFrames
        let more = await waitUntil(6) { session.stats.totalFrames > before }
        XCTAssertTrue(more, "换完尺寸后应继续收到画面")
        XCTAssertEqual(session.stats.decodeFailures, 0, "换尺寸的那一帧（新尺寸的关键帧）要解得开")
        // 不看了：窗口回到最初的位置和大小。
        session.stop()
        let back = await waitUntil { mac.windows[0].bounds == original }
        XCTAssertTrue(back, "停流后窗口应还原到最初的大小：\(mac.windows[0].bounds)")
    }

    func test_refit_sends_nothing_transitional_while_the_window_is_resizing() async throws {
        // 改窗口大小到采集换成新尺寸之间有过渡状态：采集还是旧的那套，系统把新窗口缩在旧画面的一角、报来新的范围。
        // 这些一张都不该到主控端——它停在上一张画面上，等新尺寸的第一帧到了一次换完（2026-11-18 user：换尺寸时闪）。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        // 画面取小一点：测试里现场生成一张大画面要几百毫秒，会把「改窗口期间」这段时间吃掉。
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 200, y: 100, width: 400, height: 300))]
        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: CGSize(width: 400, height: 300))
        let showing = await waitUntil { session.state == .streaming && !session.awaitingFirstFrame }
        XCTAssertTrue(showing)
        XCTAssertEqual(session.info?.streamHeight, 600)
        let source = try XCTUnwrap(mac.latestSource)

        mac.fitDelay = .milliseconds(1500)
        let asked = ContinuousClock.now
        await session.refitWindow(to: CGSize(width: 400, height: 160))
        // 等 Mac 收到请求、开始改窗口。
        try await Task.sleep(for: .milliseconds(200))
        let framesBefore = session.stats.totalFrames
        // 过渡状态：采集出的还是旧尺寸的帧，内容只占画面的一角。
        for _ in 0..<3 {
            source.emit()
            source.report(RemoteDesktopFrameGeometry(bounds: CGRect(x: 200, y: 100, width: 400, height: 160),
                                                     contentFraction: CGSize(width: 1, height: 0.5)))
            try await Task.sleep(for: .milliseconds(60))
        }
        try XCTSkipIf(ContinuousClock.now - asked > .milliseconds(1300), "机器太忙：没赶在窗口改完之前断言")
        XCTAssertTrue(mac.fittedWindows.count == 1, "窗口还在改：\(mac.fittedWindows)")
        XCTAssertEqual(session.stats.totalFrames, framesBefore, "改窗口大小期间的过渡画面不该发出来")
        XCTAssertEqual(session.contentFraction, CGSize(width: 1, height: 1), "过渡状态的几何不该发出来")
        XCTAssertEqual(session.info?.displayHeight, 300, "主控端还停在旧的排版上")
        XCTAssertEqual(session.info?.streamHeight, 600)

        // 改完：新的几何和新尺寸的画面一起到。
        let resized = await waitUntil(6) { session.info?.streamHeight == 320 && session.stats.totalFrames > framesBefore }
        XCTAssertTrue(resized, "\(String(describing: session.info))")
        XCTAssertEqual(session.info?.displayHeight, 160)
        XCTAssertEqual(session.contentFraction, CGSize(width: 1, height: 1))
        XCTAssertEqual(source.retargetedSizes.map(\.height), [320])
        XCTAssertEqual(session.stats.decodeFailures, 0)
    }

    func test_new_layout_waits_for_the_first_frame_of_the_new_shape() async throws {
        // 主控端：视频帧的形状要变了而新形状的画面还没显示出来时，先不换排版——现在就换，画布会拿新的比例去摆旧的
        // 画面，拉变形一下才换成新的。等送显示的那一层报「这一帧是新形状的」再一起换。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 200, y: 100, width: 1512, height: 874))]
        let session = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2006)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: CGSize(width: 1426, height: 1003))
        let showing = await waitUntil { session.state == .streaming && !session.awaitingFirstFrame }
        XCTAssertTrue(showing)
        // 画布上显示着 2852×2006 的画面。
        session.frameShown(width: 2852, height: 2006)

        await session.refitWindow(to: CGSize(width: 1426, height: 535))
        let refitted = await waitUntil { mac.latestSource?.retargetedSizes.isEmpty == false }
        XCTAssertTrue(refitted)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(session.info?.streamHeight, 2006, "新形状的画面还没显示：排版先不动")
        XCTAssertEqual(session.info?.displayHeight, 1003)
        // Mac 降了编码分辨率、形状没变的帧：不算。
        session.frameShown(width: 1426, height: 1003)
        XCTAssertEqual(session.info?.streamHeight, 2006)
        // 新形状的第一帧要显示了：排版跟着换。
        session.frameShown(width: 2852, height: 1070)
        XCTAssertEqual(session.info?.streamHeight, 1070)
        XCTAssertEqual(session.info?.displayHeight, 535)
        XCTAssertEqual(session.info?.displayWidth, 1426)
    }

    func test_new_layout_is_applied_anyway_if_the_new_frame_never_shows() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 200, y: 100, width: 1512, height: 874))]
        let session = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2006)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: CGSize(width: 1426, height: 1003))
        let showing = await waitUntil { session.state == .streaming && !session.awaitingFirstFrame }
        XCTAssertTrue(showing)
        session.frameShown(width: 2852, height: 2006)
        await session.refitWindow(to: CGSize(width: 1426, height: 535))
        let applied = await waitUntil(4) { session.info?.streamHeight == 1070 }
        XCTAssertTrue(applied, "新形状的画面一直没报上来：到点照几何换，排版不能一直停在旧的上")
    }

    func test_same_shape_tolerates_rounding_but_not_a_real_change() {
        XCTAssertTrue(RemoteDesktopSession.sameShape((2852, 2006), (1426, 1003)))
        XCTAssertTrue(RemoteDesktopSession.sameShape((2852, 2006), (1900, 1336)), "等比缩小后取偶数")
        XCTAssertFalse(RemoteDesktopSession.sameShape((2852, 2006), (2852, 1070)), "键盘弹出：矮了一半")
        XCTAssertFalse(RemoteDesktopSession.sameShape((2852, 2006), (2006, 2852)), "转屏")
    }

    // MARK: - 换大小时不盖遮罩

    func test_refitting_the_same_window_keeps_the_picture_uncovered() async throws {
        // 转屏、键盘弹出收起时按新尺寸重开流只要几百毫秒：这期间不盖「正在连接」，画布上留着上一张画面。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 1200, height: 800))]
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        // 第一次打开：照常盖「正在连接」。
        let first = Task { await session.switchWindow(to: 42, fit: CGSize(width: 951, height: 669)) }
        let coveredWhileOpening = await waitUntil(2) { session.notice(macName: "Mac", showsClose: true) != nil }
        XCTAssertTrue(coveredWhileOpening, "第一次打开时要有「正在连接」")
        await first.value
        let showing = await waitUntil { session.state == .streaming && !session.awaitingFirstFrame }
        XCTAssertTrue(showing)
        XCTAssertNil(session.notice(macName: "Mac", showsClose: true))
        // 换大小（老 Mac 的做法：停流、按新尺寸再开同一个窗口；新 Mac 原地换，见上面那条）：从发起到新画面出来，一直不盖。
        var covered = false
        let refit = Task { await session.switchWindow(to: 42, fit: CGSize(width: 669, height: 897)) }
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                if session.notice(macName: "Mac", showsClose: true) != nil { covered = true }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        await refit.value
        let back = await waitUntil { session.state == .streaming && !session.awaitingFirstFrame && !session.isRetargeting }
        watcher.cancel()
        XCTAssertTrue(back, "换完大小应回到正常在放")
        XCTAssertFalse(covered, "换大小期间不该盖「正在连接」")
        XCTAssertEqual(session.info?.displayWidth, 669)
        // 换到另一个窗口不算换大小：照常盖。
        mac.windows.append((id: 43, app: "Safari", title: "B", bounds: CGRect(x: 0, y: 0, width: 900, height: 600)))
        let other = Task { await session.switchWindow(to: 43) }
        let coveredForOther = await waitUntil(2) { session.notice(macName: "Mac", showsClose: true) != nil }
        XCTAssertTrue(coveredForOther, "换窗口时照常提示正在连接")
        await other.value
    }

    // MARK: - 看着时保持在最前

    func test_keep_front_raises_the_window_again_when_another_app_comes_forward() async throws {
        // 被别的 App 盖住的窗口 macOS 不让它重绘，画面停在最后一帧：主控端要了「保持在最前」时，Mac 隔一会儿看一眼，
        // 它的 App 不在最前了就重新提上来。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 900, height: 600))]
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        await session.switchWindow(to: 42, keepFront: true, independentInput: false)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.raisedWindows, [42], "开流时提一次")
        // 一直在最前：不反复去提。
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(mac.raisedWindows, [42])
        // 别的 App 到前面来了。
        mac.windowsBehind = [42]
        let raised = await waitUntil(4) { mac.raisedWindows == [42, 42] }
        XCTAssertTrue(raised, "退到后面之后应重新提到最前：\(mac.raisedWindows)")
        // 不看了：之后它退到后面也不再管。
        session.stop()
        _ = await waitUntil { server.desktopViewer == nil }
        mac.windowsBehind = [42]
        try await Task.sleep(for: .milliseconds(1800))
        XCTAssertEqual(mac.raisedWindows, [42, 42], "停流后不该再去提窗口")
    }

    func test_window_is_left_alone_unless_keep_front_was_asked() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 900, height: 600))]
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        await session.switchWindow(to: 42, independentInput: false)
        XCTAssertEqual(session.state, .streaming)
        mac.windowsBehind = [42]
        try await Task.sleep(for: .milliseconds(1800))
        XCTAssertEqual(mac.raisedWindows, [42], "没要保持在最前：只在开流时提一次，不和坐在 Mac 前的人抢窗口")
        // 中途打开：按同一个窗口重开流，从此开始保持。
        await session.switchWindow(to: 42, keepFront: true, independentInput: false)
        let raised = await waitUntil(4) { mac.raisedWindows.count >= 2 && mac.windowsBehind.isEmpty }
        XCTAssertTrue(raised, "打开开关后应把窗口提回最前：\(mac.raisedWindows)")
    }

    func test_independent_input_leaves_the_app_in_the_background() async throws {
        // 「独立键鼠」：输入直接投给窗口所在的进程，开流前不把 App 变成当前 App；关掉就回到老办法，先提到最前。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 900, height: 600))]
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        XCTAssertTrue(session.supportsWindowInput)
        await session.switchWindow(to: 42)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.independentInputs, [true])
        XCTAssertEqual(mac.surfacedWindows, [42])
        XCTAssertTrue(mac.raisedWindows.isEmpty, "不抢 Mac 上的前台 App")

        await session.switchWindow(to: 42, independentInput: false)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.independentInputs, [true, false])
        XCTAssertEqual(mac.raisedWindows, [42], "走全局通道：点击只落到最上面的窗口，开流前提到最前")
        XCTAssertEqual(mac.surfacedWindows, [42])
    }

    func test_proxy_window_defaults_to_independent_input() throws {
        let suiteName = "uTerm.test.independentInput.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertTrue(RemoteWindowProxyHub.prefersIndependentInput(defaults: defaults), "未设置偏好时默认启用独立键鼠")
        defaults.set(false, forKey: DefaultsKey.remoteDesktopWindowIndependentInput)
        XCTAssertFalse(RemoteWindowProxyHub.prefersIndependentInput(defaults: defaults), "显式关闭后应跟随偏好")
        defaults.set(true, forKey: DefaultsKey.remoteDesktopWindowIndependentInput)
        XCTAssertTrue(RemoteWindowProxyHub.prefersIndependentInput(defaults: defaults), "显式开启后应跟随偏好")
    }

    func test_independent_input_is_not_asked_of_an_old_mac() async throws {
        let old = RemoteConstants.localFeatures.filter { $0 != RemoteFeature.desktopWindowInput }
        let (server, mac, client) = try await makeRig(features: old)
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 900, height: 600))]
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        XCTAssertFalse(session.supportsWindowInput, "主控端据此不显示开关")
        await session.switchWindow(to: 42)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.independentInputs, [false])
        XCTAssertEqual(mac.raisedWindows, [42])
    }

    func test_view_only_never_uses_independent_input() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 900, height: 600))]
        mac.canControl = false
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        await session.switchWindow(to: 42)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertTrue(mac.independentInputs.isEmpty, "没有「辅助功能」授权：不建输入落点")
        XCTAssertTrue(mac.surfacedWindows.isEmpty)
    }

    func test_connection_drop_restores_fitted_window() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        let original = CGRect(x: 200, y: 100, width: 1512, height: 874)
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: original)]
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        await session.switchWindow(to: 42, fit: CGSize(width: 951, height: 619))
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.windows[0].bounds.size, CGSize(width: 951, height: 619))
        // 手机那头整条连接断了（没来得及发停流）：Mac 自己把窗口放回去。
        client.disconnect()
        let restored = await waitUntil { mac.windows[0].bounds == original }
        XCTAssertTrue(restored, "连接断开后窗口应还原")
    }

    func test_window_fitted_before_a_locked_drop_is_restored_after_unlock() async throws {
        // 2026-11-27 真机：看着的时候 Mac 锁了屏、手机那头断了，辅助功能改不动，窗口没放回去，一直是手机的大小。
        // 应当：解锁后放回原来的位置和大小。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        let original = CGRect(x: 0, y: 30, width: 800, height: 500)
        mac.windows = [(id: 42, app: "Claude", title: "Claude", bounds: original)]
        mac.fitRefusedWhileLocked = true
        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        await session.switchWindow(to: 42, fit: CGSize(width: 400, height: 300))
        XCTAssertEqual(mac.windows[0].bounds.size, CGSize(width: 400, height: 300))

        mac.screenLocked = true
        mac.screen.locked = true
        // 手机不看了、连接也断了（光断连接的话会话会自己重连、接着看同一个窗口）。
        session.stop()
        client.disconnect()
        let tried = await waitUntil { !mac.refusedRestores.isEmpty }
        XCTAssertTrue(tried, "断开后应试着还原")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(mac.windows[0].bounds.size, CGSize(width: 400, height: 300), "锁着屏，还原不了")

        mac.screenLocked = false
        mac.screen.locked = false
        let restored = await waitUntil(6) { mac.windows[0].bounds == original }
        XCTAssertTrue(restored, "解锁后应把窗口放回原处：\(mac.windows[0].bounds)")
    }

    func test_giving_up_on_a_restore_hands_the_window_back() async throws {
        // 解锁着也放不回去（App 不让改）：试够了就放弃，并说一声——为这个窗口留着的虚拟屏靠这一声才拆
        // （2026-12-18 起放回失败时不再立刻拆屏）。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        mac.windows = [(id: 42, app: "Claude", title: "Claude", bounds: CGRect(x: 0, y: 30, width: 800, height: 500))]
        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        await session.switchWindow(to: 42, fit: CGSize(width: 400, height: 300))
        XCTAssertEqual(mac.windows[0].bounds.size, CGSize(width: 400, height: 300))
        mac.restoreRefused = true
        session.stop()
        let tried = await waitUntil { !mac.refusedRestores.isEmpty }
        XCTAssertTrue(tried, "停流后应试着还原")
        XCTAssertEqual(mac.abandonedWindows, [], "还在试，先不放弃")
        let abandoned = await waitUntil(8) { mac.abandonedWindows == [42] }
        XCTAssertTrue(abandoned, "试够了应放弃这个窗口：\(mac.abandonedWindows)")
    }

    func test_stopping_a_window_stream_with_nothing_to_restore_hands_the_window_back() async throws {
        // 开流时没改动窗口（挪不动、或本来就是这个大小）：没有放回记录，停流时也要交还，否则为它留着的虚拟屏没人拆。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        mac.windows = [(id: 42, app: "Claude", title: "Claude", bounds: CGRect(x: 0, y: 30, width: 400, height: 300))]
        let session = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        await session.switchWindow(to: 42, fit: CGSize(width: 400, height: 300))
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.abandonedWindows, [])
        session.stop()
        let abandoned = await waitUntil { mac.abandonedWindows == [42] }
        XCTAssertTrue(abandoned, "停流后应交还窗口：\(mac.abandonedWindows)")
    }

    func test_reconnecting_while_locked_keeps_the_true_original_frame() async throws {
        // 锁着屏断开、还没解锁又连上来看同一个窗口：结束时要放回最初的位置和大小，不是上一次留下的手机大小；
        // 解锁时也不能先被放回原处、把正在看的画面改走。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.minimumWindowSize = CGSize(width: 100, height: 100)
        let original = CGRect(x: 0, y: 30, width: 800, height: 500)
        mac.windows = [(id: 42, app: "Claude", title: "Claude", bounds: original)]
        mac.fitRefusedWhileLocked = true
        let first = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        await first.switchWindow(to: 42, fit: CGSize(width: 400, height: 300))
        XCTAssertEqual(mac.windows[0].bounds.size, CGSize(width: 400, height: 300))
        mac.screenLocked = true
        mac.screen.locked = true
        client.disconnect()
        let tried = await waitUntil { !mac.refusedRestores.isEmpty }
        XCTAssertTrue(tried)

        await client.connect()
        XCTAssertEqual(client.state, .connected)
        let second = RemoteDesktopSession(client: client, maxWidth: 800, maxHeight: 600)
        defer { second.stop() }
        await second.switchWindow(to: 42, fit: CGSize(width: 400, height: 160))
        XCTAssertEqual(second.state, .streaming)

        mac.screenLocked = false
        mac.screen.locked = false
        let fitted = await waitUntil(6) { mac.windows[0].bounds.size == CGSize(width: 400, height: 160) }
        XCTAssertTrue(fitted, "解锁后按这次要的大小调：\(mac.windows[0].bounds)")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(mac.windows[0].bounds.size, CGSize(width: 400, height: 160), "正在看着，不该被放回原处")

        second.stop()
        let back = await waitUntil { mac.windows[0].bounds == original }
        XCTAssertTrue(back, "不看了应放回最初的位置和大小：\(mac.windows[0].bounds)")
    }

    func test_view_only_does_not_resize_the_window() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 1512, height: 874))]
        mac.canControl = false
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: CGSize(width: 951, height: 619))
        XCTAssertEqual(session.state, .streaming)
        XCTAssertTrue(mac.fittedWindows.isEmpty, "没有辅助功能授权时不动窗口")
        XCTAssertEqual(session.info?.displayWidth, 1512)
    }

    func test_static_window_stream_stays_connected() async throws {
        // 2026-11-17 真机：切到只看一个窗口后画面一静止，手机每隔 4–10 秒就判定连接已死、重连重开流。
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 200, y: 100, width: 951, height: 615))]
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        await session.switchWindow(to: 42, fit: CGSize(width: 951, height: 615))
        XCTAssertEqual(session.state, .streaming)
        let sourcesBefore = mac.sources.count
        // 画面完全不动 7 秒：连接要一直在，流不该被重开。
        try await Task.sleep(for: .seconds(7))
        XCTAssertEqual(client.state, .connected)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.sources.count, sourcesBefore, "静止期间流被重开了 \(mac.sources.count - sourcesBefore) 次")
    }

    func test_window_gone_is_rejected_and_connection_survives() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        await session.switchWindow(to: 99)
        guard case .failed(let message) = session.state else { return XCTFail("窗口不存在应被拒：\(session.state)") }
        XCTAssertTrue(message.contains("找不到要看的窗口"), message)
        XCTAssertEqual(client.state, .connected)
        XCTAssertTrue(mac.sources.isEmpty, "被拒时不该开采集")
    }

    func test_view_only_does_not_raise_the_window() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 800, height: 600))]
        // 没有「辅助功能」授权：提不动窗口（同一项授权），流照开。
        mac.canControl = false
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        await session.switchWindow(to: 42)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(session.info?.windowID, 42)
        XCTAssertTrue(mac.raisedWindows.isEmpty)
    }

    func test_window_list_explains_when_desktop_is_off_or_unauthorized() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 800, height: 600))]
        mac.enabled = false
        var list = try await client.desktopWindows()
        XCTAssertTrue(list.windows.isEmpty)
        XCTAssertTrue(list.message?.contains("未开启远程桌面") == true, list.message ?? "nil")
        mac.enabled = true
        mac.screenAuthorized = false
        list = try await client.desktopWindows()
        XCTAssertTrue(list.windows.isEmpty)
        XCTAssertTrue(list.message?.contains("屏幕录制") == true, list.message ?? "nil")
    }

    func test_old_mac_gets_no_window_request() async throws {
        // 老 Mac：不声明 desktop-windows。主控端不发 `desktopWindows`（老 Mac 会断开整条连接），开流也不带窗口号。
        let old = RemoteConstants.localFeatures.filter { $0 != RemoteFeature.desktopWindows }
        let (server, mac, client) = try await makeRig(features: old)
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 800, height: 600))]
        XCTAssertFalse(client.supportsDesktopWindows)
        do {
            _ = try await client.desktopWindows()
            XCTFail("老 Mac 上应直接报版本太旧")
        } catch RemoteAttachError.rejected(let message) {
            XCTAssertTrue(message.contains("版本太旧"), message)
        }
        XCTAssertEqual(client.state, .connected)
        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        XCTAssertFalse(session.supportsWindows)
        await session.switchWindow(to: 42)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.openedWindows, [nil], "老 Mac 上照旧看整块显示器")
        XCTAssertTrue(mac.raisedWindows.isEmpty)
    }

    // MARK: - 几何换算

    func test_frame_geometry_from_capture_attachments() throws {
        // 2026-11-17 探针的读数：400×332 的窗口按 800×664 开流，之后放大到 520×412。
        let start = try XCTUnwrap(RemoteDesktopFrameGeometry.make(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 332), contentScale: 1, scaleFactor: 2,
            screenRect: CGRect(x: 300, y: 664, width: 400, height: 332), frameSize: CGSize(width: 800, height: 664)))
        XCTAssertEqual(start, .whole(CGRect(x: 300, y: 664, width: 400, height: 332)))

        let grown = try XCTUnwrap(RemoteDesktopFrameGeometry.make(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 316), contentScale: 0.7692307829856873, scaleFactor: 2,
            screenRect: CGRect(x: 300, y: 664, width: 520, height: 412), frameSize: CGSize(width: 800, height: 664)))
        XCTAssertEqual(grown.bounds.origin, CGPoint(x: 300, y: 664))
        XCTAssertEqual(grown.bounds.width, 520, accuracy: 0.5)
        XCTAssertEqual(grown.bounds.height, 411, accuracy: 1)
        XCTAssertEqual(grown.contentFraction.width, 1, accuracy: 0.001)
        XCTAssertEqual(grown.contentFraction.height, 632.0 / 664, accuracy: 0.001)
        XCTAssertTrue(grown.differsVisibly(from: start))

        // 菜单伸出窗口：范围比窗口大，系统报的屏幕位置还是窗口的。按左上角不动算。
        let menu = try XCTUnwrap(RemoteDesktopFrameGeometry.make(
            contentRect: CGRect(x: 0, y: 0, width: 399, height: 326), contentScale: 0.681430995464325, scaleFactor: 2,
            screenRect: CGRect(x: 450, y: 524, width: 520, height: 412), frameSize: CGSize(width: 800, height: 664)))
        XCTAssertEqual(menu.bounds.origin, CGPoint(x: 450, y: 524))
        XCTAssertEqual(menu.bounds.width, 585.5, accuracy: 0.5)
        XCTAssertEqual(menu.bounds.height, 478.4, accuracy: 0.5)

        // 光挪位置不算「看得出的变化」。
        let moved = RemoteDesktopFrameGeometry.whole(CGRect(x: 900, y: 10, width: 400, height: 332))
        XCTAssertFalse(moved.differsVisibly(from: start))

        // 缺东西、尺寸为零都算不出。
        XCTAssertNil(RemoteDesktopFrameGeometry.make(contentRect: .zero, contentScale: 1, scaleFactor: 2,
                                                     screenRect: .zero, frameSize: CGSize(width: 800, height: 664)))
        XCTAssertNil(RemoteDesktopFrameGeometry.make(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10), contentScale: 0,
                                                     scaleFactor: 2, screenRect: .zero, frameSize: CGSize(width: 800, height: 664)))
    }

    // MARK: 两种采法

    /// 2026-12-17 真机：在标签栏上点右键，菜单好好地在窗口里，但它那圈看不见的阴影伸出窗口顶，整幅画面被缩小、往下挪了一截。
    func test_menu_inside_the_window_never_moves_the_picture() {
        let frame = CGRect(x: 0, y: 30, width: 2304, height: 1200)
        let menu = sibling(2, CGRect(x: 700, y: -32, width: 420, height: 560), layer: 101)
        XCTAssertFalse(RemoteWindowCapturePlanner().needsRoomForPopups(window: frame, id: 1, windows: [menu, sibling(1, frame)]))
    }


    private func sibling(_ id: UInt32, _ bounds: CGRect, layer: Int = 0) -> RemoteDesktopWindows.Entry {
        RemoteDesktopWindows.Entry(id: id, pid: 9, app: "Chrome", title: "", bounds: bounds, layer: layer, alpha: 1)
    }

    /// 2026-12-17 真机：Chrome 悬停链接的网址气泡往左、往下各伸出 1 点，而且每次都是新建的窗口。一律不为它换采法，换了就抖。
    func test_small_overflow_never_changes_how_the_window_is_captured() {
        let frame = CGRect(x: 100, y: 30, width: 2304, height: 1200)
        let main = sibling(1, frame)
        let planner = RemoteWindowCapturePlanner()
        for id in UInt32(2)..<8 {
            let bubble = sibling(id, CGRect(x: 99, y: 1207, width: 300 + CGFloat(id), height: 24))
            XCTAssertFalse(planner.needsRoomForPopups(window: frame, id: 1, windows: [bubble, main]))
        }
    }

    /// 菜单伸出去要看得全；同一个 App 的另一扇窗口压在旁边不算，垫在下面的更不算。
    func test_popups_that_stick_out_get_room_but_unrelated_windows_do_not() {
        let frame = CGRect(x: 100, y: 100, width: 800, height: 500)
        let main = sibling(1, frame)
        let other = sibling(2, CGRect(x: 20, y: 20, width: 400, height: 300))
        let panel = sibling(3, CGRect(x: 800, y: 300, width: 300, height: 240))
        let menu = sibling(4, CGRect(x: 725, y: 220, width: 450, height: 400), layer: 101)
        var planner = RemoteWindowCapturePlanner()
        XCTAssertTrue(planner.needsRoomForPopups(window: frame, id: 1, windows: [menu, main]))
        XCTAssertFalse(planner.needsRoomForPopups(window: frame, id: 1, windows: [main, other]), "在下面的不是附属窗口")
        XCTAssertTrue(planner.needsRoomForPopups(window: frame, id: 1, windows: [other, main]), "没见过的先量一次")
        planner.learn(captured: frame.size, window: frame, id: 1, windows: [other, main])
        XCTAssertFalse(planner.needsRoomForPopups(window: frame, id: 1, windows: [other, main]))
        XCTAssertTrue(planner.needsRoomForPopups(window: frame, id: 1, windows: [panel, other, main]))
        planner.learn(captured: CGSize(width: 1000, height: 500), window: frame, id: 1, windows: [panel, other, main])
        XCTAssertEqual(planner.isAttached, [2: false, 3: true])
        XCTAssertTrue(planner.needsRoomForPopups(window: frame, id: 1, windows: [panel, other, main]))
        // 大小对不上（画面还没跟上窗口列表）：什么都不记。
        var lagging = RemoteWindowCapturePlanner()
        lagging.learn(captured: CGSize(width: 830, height: 500), window: frame, id: 1, windows: [panel, main])
        XCTAssertEqual(lagging.isAttached, [:])
        planner.forgetStale(window: frame, id: 1, windows: [main])
        XCTAssertEqual(planner.isAttached, [:], "编号会被别的窗口用上")
    }

    // MARK: 窗口墙

    func test_wall_wraps_rows_and_arrow_keys_follow_what_is_on_screen() {
        let widths: [CGFloat] = [300, 300, 300, 200, 200, 500]
        let rows = RemoteWindowWallLayout.rows(widths: widths, maxWidth: 1000, spacing: 10)
        XCTAssertEqual(rows, [[0, 1, 2], [3, 4, 5]])
        func go(_ move: RemoteWindowWallLayout.Move, _ from: Int) -> Int {
            RemoteWindowWallLayout.move(move, from: from, rows: rows, widths: widths, spacing: 10)
        }
        XCTAssertEqual(go(.right, 2), 3, "左右挨个走，跨行")
        XCTAssertEqual(go(.left, 0), 0)
        XCTAssertEqual(go(.right, 5), 5)
        XCTAssertEqual(go(.down, 0), 3, "下一行里水平位置最近的")
        XCTAssertEqual(go(.down, 2), 5)
        XCTAssertEqual(go(.up, 5), 2)
        XCTAssertEqual(go(.up, 1), 1, "已经在第一行")
        XCTAssertEqual(RemoteWindowWallLayout.rows(widths: [1200], maxWidth: 1000, spacing: 10), [[0]], "比一行还宽的自己占一行")
        XCTAssertEqual(RemoteWindowWallLayout.rows(widths: [], maxWidth: 1000, spacing: 10), [])
        // 细长的、扁宽的窗口不会把格子撑得没法看。
        XCTAssertEqual(RemoteWindowWallLayout.thumbnailWidth(window: CGSize(width: 100, height: 2000), height: 100), 75)
        XCTAssertEqual(RemoteWindowWallLayout.thumbnailWidth(window: CGSize(width: 4000, height: 100), height: 100), 210)
        XCTAssertEqual(RemoteWindowWallLayout.thumbnailWidth(window: CGSize(width: 300, height: 200), height: 100), 150)
    }

    func test_thumbnails_come_only_for_listed_windows() async throws {
        let mac = FakeDesktopMac()
        mac.windowsOnOtherSpaces = [43]
        mac.windowThumbnails = [42: Data("a".utf8), 43: Data("b".utf8), 99: Data("x".utf8)]
        let (server, client) = try await makeRig(mac: mac)
        defer { server.stop() }
        mac.windows = [(id: 42, app: "设置", title: "A", bounds: CGRect(x: 200, y: 100, width: 900, height: 600)),
                       (id: 43, app: "设置", title: "B", bounds: CGRect(x: 0, y: 0, width: 400, height: 300))]
        XCTAssertTrue(client.supportsDesktopWindowThumbnails)
        let found = try await client.desktopWindowThumbnails([42, 43, 99, 7], pixels: 100_000)
        XCTAssertEqual(found, [42: Data("a1280".utf8), 43: Data("b1280".utf8)], "不在列表里的窗口不给；像素数夹在上限里")
        // 列表照常要得到，不受影响。
        let list = try await client.desktopWindows()
        XCTAssertEqual(list.windows.map(\.id), [42, 43])
        XCTAssertNil(list.thumbnails)
    }

    // MARK: 红绿灯

    /// 独立窗口把自己的红绿灯正好叠在远端窗口的那三个上（2026-12-18 user：盖一块底色不够沉浸）。
    func test_independent_window_learns_where_the_remote_traffic_lights_are() async throws {
        let buttons = [CGRect(x: 20, y: 19, width: 14, height: 16), CGRect(x: 40, y: 19, width: 14, height: 16),
                       CGRect(x: 60, y: 19, width: 14, height: 16)]
        let mac = FakeDesktopMac()
        mac.windowButtons = buttons
        // 刚开流时读不到（窗口正被挪动）：要自己再读，不能等窗口下一次变化。
        mac.windowButtonMisses.withLock { $0 = 2 }
        let (server, client) = try await makeRig(mac: mac)
        defer { server.stop() }
        mac.windows = [(id: 42, app: "设置", title: "A", bounds: CGRect(x: 200, y: 100, width: 900, height: 600))]
        let session = RemoteDesktopSession(client: client, maxWidth: 1800, maxHeight: 1200, windowID: 42)
        session.onPopupOverlay = { _ in }
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        let arrived = await waitUntil { session.windowButtons == buttons }
        XCTAssertTrue(arrived, "\(session.windowButtons)")

        // 拖拽改窗口高度途中辅助功能瞬时按旧位置对不上窗口（返回 nil）时，不能把已知红绿灯清空退回左上角兜底色块。
        mac.windowButtonMisses.withLock { $0 = 1 }
        mac.windows = [(id: 42, app: "设置", title: "A", bounds: CGRect(x: 200, y: 100, width: 900, height: 480))]
        mac.latestSource?.report(.whole(CGRect(x: 200, y: 100, width: 900, height: 480)))
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(session.windowButtons, buttons, "改高度途中瞬时漏读不能清空已知红绿灯位置")

        let plain = RemoteDesktopSession(client: client, maxWidth: 1800, maxHeight: 1200, windowID: 42)
        defer { plain.stop() }
        await plain.start()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(plain.windowButtons, [], "手机、内嵌窗口不用，不去读")
    }

    func test_garbled_button_frames_are_ignored() {
        var update = RemoteDesktopFrameGeometry.whole(CGRect(x: 0, y: 0, width: 10, height: 10)).update
        update.windowButtons = [1, 2, 3]
        XCTAssertEqual(update.buttonFrames, [])
        update.windowButtons = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, .infinity]
        XCTAssertEqual(update.buttonFrames, [])
    }

    func test_proxy_window_height_changes_keep_traffic_lights_anchored() {
        let buttons = [
            CGRect(x: 14, y: 14, width: 14, height: 14),
            CGRect(x: 34, y: 14, width: 14, height: 14),
            CGRect(x: 54, y: 14, width: 14, height: 14),
        ]
        let screenVis = CGSize(width: 1512, height: 945)
        let baselinePic = WindowProxyCanvasLayout.pictureFrame(
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 600),
            framePixelSize: CGSize(width: 2000, height: 1200),
            contentFraction: CGSize(width: 1, height: 1),
            remoteWindowSize: CGSize(width: 1000, height: 600),
            screenVisibleSize: screenVis,
            fillsScreen: false
        )
        let baselineLights = WindowProxyCanvasLayout.trafficLightPlacement(
            pictureFrame: baselinePic,
            remoteWindowWidth: 1000,
            remoteButtons: buttons
        )

        // 1. 压矮窗口高度（远端帧仍是 2000×1200 未追上）：红绿灯不能跟着高度比例往左上角缩。
        let shrunkPic = WindowProxyCanvasLayout.pictureFrame(
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 420),
            framePixelSize: CGSize(width: 2000, height: 1200),
            contentFraction: CGSize(width: 1, height: 1),
            remoteWindowSize: CGSize(width: 1000, height: 600),
            screenVisibleSize: screenVis,
            fillsScreen: false
        )
        XCTAssertEqual(
            WindowProxyCanvasLayout.trafficLightPlacement(pictureFrame: shrunkPic, remoteWindowWidth: 1000, remoteButtons: buttons),
            baselineLights
        )

        // 2. 拉高窗口高度 + 松手 retarget 新帧先到而旧 contentFraction 尚未复位：红绿灯依然保持原地不动。
        let retargetMismatchPic = WindowProxyCanvasLayout.pictureFrame(
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            framePixelSize: CGSize(width: 2000, height: 1600),
            contentFraction: CGSize(width: 0.75, height: 1),
            remoteWindowSize: CGSize(width: 1000, height: 800),
            screenVisibleSize: screenVis,
            fillsScreen: false
        )
        XCTAssertEqual(
            WindowProxyCanvasLayout.trafficLightPlacement(pictureFrame: retargetMismatchPic, remoteWindowWidth: 1000, remoteButtons: buttons),
            baselineLights
        )

        // 3. 瞬时漏读（incoming == nil）保留已知按钮位置。
        XCTAssertEqual(WindowProxyCanvasLayout.mergedRemoteButtons(incoming: nil, previous: buttons), buttons)

        // 4. 全屏模式依然按整屏等比完整放入（不裁边）。
        let fullScreenPic = WindowProxyCanvasLayout.pictureFrame(
            bounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            framePixelSize: CGSize(width: 3840, height: 2160),
            contentFraction: CGSize(width: 1, height: 1),
            remoteWindowSize: CGSize(width: 1920, height: 1080),
            screenVisibleSize: screenVis,
            fillsScreen: true
        )
        XCTAssertEqual(fullScreenPic, CGRect(x: 0, y: 0, width: 1512, height: 851))
    }

    // MARK: 全屏

    /// 窗口进、出全屏的那半秒里系统的窗口表里查不到它（2026-12-18 探针：约 0.5 秒），不能当成关了。
    /// 2026-12-18 user：Chrome 一全屏独立窗口就没了。
    func test_a_window_missing_during_a_fullscreen_transition_is_not_reported_closed() {
        XCTAssertFalse(RemoteDesktopWindows.isClosedForGood(missingNanos: 0, ownerAlive: true))
        XCTAssertFalse(RemoteDesktopWindows.isClosedForGood(missingNanos: 900_000_000, ownerAlive: true))
        XCTAssertTrue(RemoteDesktopWindows.isClosedForGood(missingNanos: 1_600_000_000, ownerAlive: true))
        XCTAssertTrue(RemoteDesktopWindows.isClosedForGood(missingNanos: 0, ownerAlive: false), "App 退了不用等")
    }

    func test_geometry_says_when_the_window_fills_its_screen() {
        let screen = CGRect(x: 0, y: 0, width: 2304, height: 1296)
        XCTAssertTrue(RemoteDesktopWindows.fillsScreen(screen, screen: screen))
        XCTAssertFalse(RemoteDesktopWindows.fillsScreen(CGRect(x: 0, y: 30, width: 2304, height: 1266), screen: screen), "最大化不算")
        XCTAssertFalse(RemoteDesktopWindows.fillsScreen(screen, screen: .zero))
        var update = RemoteDesktopFrameGeometry.whole(screen).update
        XCTAssertNil(update.fullScreen)
        XCTAssertFalse(String(decoding: RemoteJSON.encode(update), as: UTF8.self).contains("fullScreen"), "不全屏时不带这个键")
        update.fullScreen = true
        XCTAssertEqual(try RemoteJSON.decode(RemoteDesktopGeometryUpdate.self, from: RemoteJSON.encode(update)).fullScreen, true)
    }

    /// 借出去的窗口停在别的桌面上时，App 报的列表里没有它，只有另一扇一样大的（2026-12-23 用户报窗口拖不回来）。
    func test_a_same_sized_sibling_is_never_mistaken_for_a_window_that_is_not_listed() {
        let bounds = CGRect(x: 10, y: 20, width: 1200, height: 800)
        func pick(_ numbers: [UInt32?], _ frames: [CGRect?], fullScreen: Bool = false) -> Int? {
            RemoteDesktopWindows.pickWindow(id: 42, numbers: numbers, bounds: bounds, frame: { frames[$0] }, isFullScreen: { _ in fullScreen })
        }
        XCTAssertNil(pick([7], [bounds]))
        XCTAssertNil(pick([7], [bounds.offsetBy(dx: 300, dy: 0)]))
        XCTAssertEqual(pick([7, 42], [bounds, nil]), 1)
        XCTAssertEqual(pick([7, nil], [bounds, bounds]), 1, "读不出编号的才按位置大小猜")
        XCTAssertEqual(pick([7, nil], [bounds, bounds.offsetBy(dx: 300, dy: 0)]), 1)
    }

    func test_valid_title_buttons_rejects_fullscreen_and_negative_overlay_coords() {
        let normal = [
            CGRect(x: 20, y: 19, width: 14, height: 16),
            CGRect(x: 40, y: 19, width: 14, height: 16),
            CGRect(x: 60, y: 19, width: 14, height: 16),
        ]
        XCTAssertEqual(RemoteDesktopWindows.validTitleButtons(normal, isFullScreen: false), normal)
        XCTAssertEqual(RemoteDesktopWindows.validTitleButtons(normal, isFullScreen: nil), normal)
        XCTAssertNil(RemoteDesktopWindows.validTitleButtons(normal, isFullScreen: true), "原生全屏不返回常规窗口内红绿灯")

        let overlayNegative = [
            CGRect(x: 20, y: -24, width: 14, height: 16),
            CGRect(x: 40, y: -24, width: 14, height: 16),
            CGRect(x: 60, y: -24, width: 14, height: 16),
        ]
        XCTAssertNil(RemoteDesktopWindows.validTitleButtons(overlayNegative, isFullScreen: false), "全屏自动隐藏菜单栏浮层的负 y 按钮必须过滤")
        XCTAssertNil(RemoteDesktopWindows.validTitleButtons(overlayNegative, isFullScreen: nil))

        // 刘海屏 AX 与 CGWindow 顶边差 32–44pt 时全屏匹配辅助规则
        XCTAssertTrue(RemoteDesktopWindows.matchesFullScreenNotch(
            CGRect(x: 0, y: 0, width: 1512, height: 982),
            CGRect(x: 0, y: 32, width: 1512, height: 950)
        ))
        XCTAssertFalse(RemoteDesktopWindows.matchesFullScreenNotch(
            CGRect(x: 0, y: 0, width: 1400, height: 982),
            CGRect(x: 0, y: 32, width: 1512, height: 950)
        ))
    }

    /// 刘海屏 Mac（如 1512×982）原生全屏时窗口 `minY = 32`（`fillsScreen == false`），
    /// 依赖 `AXFullScreen == true` 上报 `fullScreen = true` 并隐藏远端红绿灯；
    /// 而同坐标的普通最大化（Zoom + 自动隐藏 Dock，`AXFullScreen == false`）不能误判成全屏。
    func test_notched_mac_ax_fullscreen_reports_full_screen_and_distinguishes_zoom() async throws {
        let buttons = [
            CGRect(x: 20, y: 19, width: 14, height: 16),
            CGRect(x: 40, y: 19, width: 14, height: 16),
            CGRect(x: 60, y: 19, width: 14, height: 16),
        ]
        let mac = FakeDesktopMac()
        mac.windowButtons = buttons
        mac.windowAXFullScreen.withLock { $0 = false }
        let (server, client) = try await makeRig(mac: mac)
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Safari", title: "Demo", bounds: CGRect(x: 200, y: 100, width: 900, height: 600))]

        let session = RemoteDesktopSession(client: client, maxWidth: 3024, maxHeight: 1964, windowID: 42)
        session.onPopupOverlay = { _ in }
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        let gotButtons = await waitUntil { session.windowButtons == buttons }
        XCTAssertTrue(gotButtons)
        XCTAssertFalse(session.windowFillsScreen)

        // 1. 普通最大化（Zoom + 自动隐藏 Dock）：刘海下方 (0, 32, 1512, 950)，但 AXFullScreen == false -> 不是全屏。
        let notchedFullBounds = CGRect(x: 0, y: 32, width: 1512, height: 950)
        XCTAssertFalse(RemoteDesktopWindows.fillsScreen(notchedFullBounds, screen: mac.display.bounds))
        mac.windows = [(id: 42, app: "Safari", title: "Demo", bounds: notchedFullBounds)]
        mac.latestSource?.report(.whole(notchedFullBounds))
        let zoomed = await waitUntil { session.info?.displayWidth == 1512 && session.info?.displayHeight == 950 }
        XCTAssertTrue(zoomed)
        XCTAssertFalse(session.windowFillsScreen, "普通最大化（AXFullScreen == false）绝不能误判成全屏")
        XCTAssertEqual(session.windowButtons, buttons)

        // 2. 进入原生全屏：同样在刘海下方 (0, 32, 1512, 950)，AXFullScreen == true -> 必须上报 fullScreen = true 且不发红绿灯。
        mac.windowAXFullScreen.withLock { $0 = true }
        mac.latestSource?.report(.whole(CGRect(x: 0, y: 37, width: 1512, height: 945)))
        let enteredFS = await waitUntil { session.windowFillsScreen && session.windowButtons.isEmpty }
        XCTAssertTrue(enteredFS, "刘海屏原生全屏应通过 AXFullScreen 上报全屏态并清空红绿灯")

        // 3. 退出原生全屏回到普通窗口：fullScreen 复位为 false，红绿灯重新上报。
        mac.windowAXFullScreen.withLock { $0 = false }
        mac.windows = [(id: 42, app: "Safari", title: "Demo", bounds: CGRect(x: 200, y: 100, width: 900, height: 600))]
        mac.latestSource?.report(.whole(CGRect(x: 200, y: 100, width: 900, height: 600)))
        let exitedFS = await waitUntil { !session.windowFillsScreen && session.windowButtons == buttons }
        XCTAssertTrue(exitedFS, "退出全屏后应复位全屏标志并恢复红绿灯位置")
    }

    /// 独立窗口点击绿灯触发远端窗口原生全屏切换：新版被控端经 `desktopWindowAction` 切换并立即刷新全屏态；
    /// 老版本被控端不发未知消息，连接不受影响。
    func test_toggle_window_full_screen_reaches_host_and_skips_old_macs() async throws {
        let mac = FakeDesktopMac()
        mac.windowAXFullScreen.withLock { $0 = false }
        mac.toggleFullScreenFlipsAXState = true
        let (server, client) = try await makeRig(mac: mac)
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Safari", title: "Demo", bounds: CGRect(x: 0, y: 32, width: 1512, height: 950))]

        let session = RemoteDesktopSession(client: client, maxWidth: 3024, maxHeight: 1964, windowID: 42)
        session.onPopupOverlay = { _ in }
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        XCTAssertTrue(session.supportsWindowAction)
        XCTAssertFalse(session.windowFillsScreen)

        XCTAssertTrue(session.toggleWindowFullScreen())
        let toggled = await waitUntil { mac.toggledFullScreenWindows == [42] }
        XCTAssertTrue(toggled, "远端应收到窗口 42 的原生全屏切换动作")
        let becameFullScreen = await waitUntil { session.windowFillsScreen }
        XCTAssertTrue(becameFullScreen, "切换全屏后被控端应主动补查并把 AXFullScreen 同步回主控端")

        // 老版本被控端不声明 desktop-window-action：不发 91 号消息，连接不断。
        let oldFeatures = RemoteConstants.localFeatures.filter { $0 != RemoteFeature.desktopWindowAction }
        let (oldServer, oldMac, oldClient) = try await makeRig(features: oldFeatures)
        defer { oldServer.stop() }
        oldMac.windows = [(id: 42, app: "Safari", title: "Demo", bounds: CGRect(x: 200, y: 100, width: 900, height: 600))]
        let oldSession = RemoteDesktopSession(client: oldClient, maxWidth: 1800, maxHeight: 1200, windowID: 42)
        defer { oldSession.stop() }
        await oldSession.start()
        XCTAssertEqual(oldSession.state, .streaming)
        XCTAssertFalse(oldSession.supportsWindowAction)
        XCTAssertFalse(oldSession.toggleWindowFullScreen())
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(oldClient.state, .connected)
        XCTAssertTrue(oldMac.toggledFullScreenWindows.isEmpty)
    }

    // MARK: 伸出窗口外的菜单

    func test_popup_overlay_survives_the_wire_and_rejects_garbage() throws {
        let pixels = Data((0..<(40 * 30 * 4)).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let overlay = RemotePopupOverlay(frame: CGRect(x: -20, y: 600, width: 20, height: 15), windowSize: CGSize(width: 900, height: 600),
                                         pixelWidth: 40, pixelHeight: 30, pixels: pixels)
        let data = overlay.encoded()
        XCTAssertEqual(RemotePopupOverlay(decoding: data), overlay)
        XCTAssertEqual(RemotePopupOverlay(decoding: RemotePopupOverlay.gone.encoded())?.isGone, true)
        XCTAssertNil(RemotePopupOverlay(decoding: data.dropLast(20)), "像素不够数的不要")
        XCTAssertNil(RemotePopupOverlay(decoding: Data([0xFF, 0xFF, 0xFF, 0x7F, 1])))
        XCTAssertNil(RemotePopupOverlay(decoding: Data()))
    }

    /// 只截窗口外面的；从两边伸出去时截整块、里面的清掉，不和主画面重着画。
    func test_only_the_part_outside_the_window_is_captured() {
        let window = CGRect(x: 100, y: 100, width: 800, height: 500)
        XCTAssertNil(RemotePopupOverlayCapture.area(window: window, popups: []))
        XCTAssertEqual(RemotePopupOverlayCapture.area(window: window, popups: [CGRect(x: 300, y: 500, width: 200, height: 300)]),
                       CGRect(x: 300, y: 600, width: 200, height: 200))
        let corner = CGRect(x: 800, y: 500, width: 200, height: 300)
        XCTAssertEqual(RemotePopupOverlayCapture.area(window: window, popups: [corner]), corner)

        // 4×1：不透明、半透明阴影、全透明、窗口里面的。
        func data(_ values: [UInt32]) -> Data { values.withUnsafeBytes { Data($0) } }
        var pixels = data([0xFF10_1010, 0x4000_0000, 0, 0xFF22_2222])
        RemotePopupOverlayCapture.compose(&pixels, solid: data([0xFFEE_EEEE, 0xFFBB_BBBB, 0xFFFF_FFFF, 0xFFEE_EEEE]),
                                          width: 4, height: 1, hidden: CGRect(x: 3, y: 0, width: 1, height: 1))
        XCTAssertEqual(pixels, data([0xFFEE_EEEE, 0x4000_0000, 0, 0]))
    }

    /// 指针能点到伸出去的菜单，别处照旧夹在窗口里。
    func test_pointer_reaches_the_popup_outside_the_window() {
        let window = CGRect(x: 100, y: 100, width: 800, height: 500), menu = CGRect(x: 300, y: 600, width: 200, height: 200)
        func point(_ x: Float, _ y: Float, _ reach: CGRect?) -> CGPoint {
            RemoteDesktopGeometry.globalPoint(x: x, y: y, displayBounds: window, reach: reach)
        }
        XCTAssertEqual(point(0.375, 1.25, menu).y, 725, accuracy: 0.01)
        XCTAssertEqual(point(0.375, 1.25, nil).y, 599, accuracy: 0.01)
        XCTAssertEqual(point(0.9, 1.25, menu).y, 599, accuracy: 0.01, "菜单旁边不算")
    }

    func test_popups_are_sent_separately_only_when_asked_for() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.windows = [(id: 42, app: "Chrome", title: "A", bounds: CGRect(x: 200, y: 100, width: 900, height: 600))]
        let plain = RemoteDesktopSession(client: client, maxWidth: 1800, maxHeight: 1200, windowID: 42)
        await plain.start()
        XCTAssertEqual(mac.sources.last?.observesPopups, false, "没要的照旧整幅缩小")
        plain.stop()

        let session = RemoteDesktopSession(client: client, maxWidth: 1800, maxHeight: 1200, windowID: 42)
        let received = OSAllocatedUnfairLock<[RemotePopupOverlay]>(initialState: [])
        session.onPopupOverlay = { data in received.withLock { $0.append(RemotePopupOverlay(decoding: data) ?? .gone) } }
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        let source = try XCTUnwrap(mac.sources.last)
        XCTAssertTrue(source.observesPopups)
        let overlay = RemotePopupOverlay(frame: CGRect(x: 50, y: 600, width: 2, height: 1), windowSize: CGSize(width: 900, height: 600),
                                         pixelWidth: 4, pixelHeight: 2, pixels: Data(repeating: 9, count: 32))
        source.report(overlay)
        source.report(.gone)
        let arrived = await waitUntil { received.withLock { $0.count } == 2 }
        XCTAssertTrue(arrived)
        XCTAssertEqual(received.withLock { $0 }, [overlay, .gone])
    }

    /// 画面底部没盖满的那一两行是黑的，要告诉主控端裁掉；只盖住半行的也不算盖住。
    func test_a_few_uncovered_rows_are_reported_so_no_black_line_shows() throws {
        func geometry(_ height: CGFloat) throws -> RemoteDesktopFrameGeometry {
            try XCTUnwrap(RemoteDesktopFrameGeometry.make(
                contentRect: CGRect(x: 0, y: 0, width: 2304, height: height), contentScale: 1, scaleFactor: 2,
                screenRect: CGRect(x: 0, y: 30, width: 2304, height: height), frameSize: CGSize(width: 4608, height: 2400)))
        }
        let full = try geometry(1200)
        XCTAssertEqual(full.contentFraction.height, 1)
        let short = try geometry(1199.6)
        XCTAssertEqual(short.contentFraction.height * 2400, 2399, accuracy: 0.001)
        XCTAssertTrue(short.differsVisibly(from: full))
    }

    func test_window_fit_shrinks_the_window_for_bigger_text() {
        let canvas = CGSize(width: 951, height: 619)
        XCTAssertEqual(RemoteDesktopWindowFit.size(canvas: canvas, textScale: 1), CGSize(width: 951, height: 619))
        // 字大 1.25 倍：窗口只有画布的 0.8，画面放大 1.25 倍铺满。
        XCTAssertEqual(RemoteDesktopWindowFit.size(canvas: canvas, textScale: 1.25), CGSize(width: 761, height: 495))
        XCTAssertEqual(RemoteDesktopWindowFit.size(canvas: canvas, textScale: 0.8), CGSize(width: 1189, height: 774))
        // 离谱的值夹住；画布还没量出来时没有尺寸。
        XCTAssertEqual(RemoteDesktopWindowFit.size(canvas: canvas, textScale: 10), CGSize(width: 476, height: 310))
        XCTAssertNil(RemoteDesktopWindowFit.size(canvas: .zero, textScale: 1))
        XCTAssertNil(RemoteDesktopWindowFit.size(canvas: canvas, textScale: .nan))
        XCTAssertTrue(RemoteDesktopWindowFit.textScales.contains(1))
    }

    /// 「最清晰」（默认）：Mac 每点 2 个像素，窗口调成画布像素数的一半那么多点，画面不经放大。
    func test_sharpest_text_scale_maps_mac_pixels_onto_device_pixels() {
        let canvas = CGSize(width: 951, height: 669)
        XCTAssertEqual(RemoteDesktopWindowFit.defaultTextScale, RemoteDesktopWindowFit.sharpest, "默认是最清晰")
        let phone = RemoteDesktopWindowFit.size(canvas: canvas, textScale: RemoteDesktopWindowFit.sharpest, displayScale: 3)
        XCTAssertEqual(phone, CGSize(width: 1426, height: 1003),
                       "3 倍屏：画布 2853×2007 像素，窗口 2852×2006 像素（往下取整，不能比画布多出一个像素）")
        XCTAssertEqual(RemoteDesktopWindowFit.size(canvas: CGSize(width: 950, height: 668), textScale: RemoteDesktopWindowFit.sharpest,
                                                   displayScale: 3), CGSize(width: 1425, height: 1002), "像素数是偶数时正好对上")
        XCTAssertEqual(RemoteDesktopWindowFit.size(canvas: canvas, textScale: RemoteDesktopWindowFit.sharpest, displayScale: 2),
                       CGSize(width: 951, height: 669), "2 倍屏：和标准一样")
        XCTAssertEqual(RemoteDesktopWindowFit.size(canvas: canvas, textScale: 1, displayScale: 3),
                       CGSize(width: 951, height: 669), "别的档不看屏幕的倍数")
        XCTAssertEqual(RemoteDesktopWindowFit.scale(for: RemoteDesktopWindowFit.sharpest, displayScale: 0), 2, "倍数没报上来时不除以零")
    }

    /// 画面和画布只差一两个像素时按原生像素一比一排、落在整像素上，不拉去铺满。
    func test_viewport_shows_a_nearly_fitting_picture_at_native_pixels() {
        // 「最清晰」的真实情形：画布 951×669 点（3 倍屏），窗口 1426×1003 点，视频 2852×2006 像素。
        var viewport = RemoteDesktopViewport(contentSize: CGSize(width: 1426, height: 1003),
                                             viewSize: CGSize(width: 951, height: 669), bleedsIntoCorners: true)
        let stretched = viewport.contentFrame
        XCTAssertEqual(stretched.width, 951, accuracy: 0.01, "前提：不给原生大小时拉去铺满")
        viewport.nativeSize = CGSize(width: 2852.0 / 3, height: 2006.0 / 3)
        viewport.pixelsPerPoint = 3
        let frame = viewport.contentFrame
        XCTAssertEqual(frame.width * 3, 2852, accuracy: 0.001, "一个视频像素对一个屏幕像素")
        XCTAssertEqual(frame.height * 3, 2006, accuracy: 0.001)
        XCTAssertEqual((frame.minX * 3).rounded(), frame.minX * 3, accuracy: 0.001, "位置在整像素上")
        XCTAssertEqual((frame.minY * 3).rounded(), frame.minY * 3, accuracy: 0.001)
        XCTAssertEqual(viewport.scale, 2852.0 / 3 / 1426, accuracy: 0.0001, "滚动量、指针照这个比例换算")
    }

    func test_viewport_does_not_snap_when_the_picture_is_far_from_native_or_too_big() {
        var viewport = RemoteDesktopViewport(contentSize: CGSize(width: 951, height: 669),
                                             viewSize: CGSize(width: 951, height: 669), bleedsIntoCorners: true)
        viewport.pixelsPerPoint = 3
        viewport.nativeSize = CGSize(width: 1902.0 / 3, height: 1338.0 / 3)
        XCTAssertNil(viewport.snappedSize, "标准字号：视频只有画布三分之二的像素，照旧放大铺满")
        XCTAssertEqual(viewport.contentFrame.width, 951, accuracy: 0.01)
        viewport.contentSize = CGSize(width: 1427, height: 1004)
        viewport.nativeSize = CGSize(width: 2854.0 / 3, height: 2008.0 / 3)
        XCTAssertNil(viewport.snappedSize, "比画布还大一个像素：放不下，照旧缩进去")
    }

    /// 2026-12-17 真机：点 Chrome 的地址栏，下拉框被当成新开的窗口，独立窗口模式又弹出一扇。
    func test_dropdowns_attached_to_a_window_are_not_windows_of_their_own() {
        func entry(_ id: UInt32, _ bounds: CGRect, title: String = "", pid: pid_t = 100) -> RemoteDesktopWindows.Entry {
            RemoteDesktopWindows.Entry(id: id, pid: pid, app: "Chrome", title: title, bounds: bounds, layer: 0, alpha: 1)
        }
        let main = entry(1, CGRect(x: 0, y: 30, width: 2304, height: 1200), title: "Issues")
        let dropdown = entry(2, CGRect(x: 100, y: 60, width: 1850, height: 170))
        let second = entry(3, CGRect(x: 200, y: 200, width: 900, height: 600), title: "Pull requests")
        let otherApp = entry(4, CGRect(x: 300, y: 300, width: 500, height: 400), pid: 200)
        let untitledBehind = entry(5, CGRect(x: 300, y: 300, width: 500, height: 400))
        XCTAssertEqual(RemoteDesktopWindows.listable([dropdown, second, otherApp, main, untitledBehind]).map(\.id), [3, 4, 1, 5])
    }

    func test_listable_windows_skip_overlays_and_tiny_ones() {
        func entry(_ id: UInt32, layer: Int = 0, alpha: Double = 1, size: CGSize = CGSize(width: 800, height: 600),
                   app: String = "App", title: String = "") -> RemoteDesktopWindows.Entry {
            RemoteDesktopWindows.Entry(id: id, pid: 100, app: app, title: title,
                                       bounds: CGRect(origin: .zero, size: size), layer: layer, alpha: alpha)
        }
        let listed = RemoteDesktopWindows.listable([
            entry(1, app: "Xcode", title: "uTerm"),
            entry(2, layer: 25),                                   // 菜单栏上的状态项
            entry(3, alpha: 0),                                    // 看不见的
            entry(4, size: CGSize(width: 120, height: 40)),        // 太小
            entry(5, app: "Google Chrome"),
        ])
        XCTAssertEqual(listed.map(\.id), [1, 5], "只留普通层级、看得见、不太小的，顺序不变")
        XCTAssertEqual(listed[0], RemoteDesktopWindowSummary(id: 1, app: "Xcode", title: "uTerm", width: 800, height: 600, pid: 100))
    }

    func test_resize_tries_again_when_the_window_moved_but_missed_the_target() {
        // 2026-11-27 真机：平铺「填满」的窗口要 1426×1003，第一次设完得到 2160×1128、挪到 (72, 69)。
        let target = CGRect(x: 0, y: 30, width: 1426, height: 1003)
        XCTAssertTrue(RemoteDesktopWindows.shouldRetry(before: CGRect(x: 0, y: 30, width: 2304, height: 1204),
                                                       after: CGRect(x: 72, y: 69, width: 2160, height: 1128), target: target))
        XCTAssertFalse(RemoteDesktopWindows.shouldRetry(before: CGRect(x: 0, y: 30, width: 2304, height: 1204),
                                                        after: CGRect(x: 0, y: 30, width: 1426, height: 1004), target: target),
                       "到了（差 1 点以内）")
        XCTAssertFalse(RemoteDesktopWindows.shouldRetry(before: CGRect(x: 0, y: 30, width: 1500, height: 1100),
                                                        after: CGRect(x: 0, y: 30, width: 1500, height: 1100), target: target),
                       "没动（App 的最小尺寸）：再设也一样")
    }

    func test_window_frame_matching_tolerates_one_point() {
        let frame = CGRect(x: 100, y: 50, width: 800, height: 600)
        XCTAssertTrue(RemoteDesktopWindows.matches(frame, frame.offsetBy(dx: 0.5, dy: -1)))
        XCTAssertFalse(RemoteDesktopWindows.matches(frame, frame.offsetBy(dx: 2, dy: 0)))
        XCTAssertFalse(RemoteDesktopWindows.matches(frame, CGRect(x: 100, y: 50, width: 803, height: 600)))
    }

    // MARK: - 重复帧比对

    func test_identical_frames_compare_equal_and_one_changed_byte_does_not() {
        let first = RemoteDesktopFixture.makeFrame(width: 320, height: 200, seed: 3)
        let same = RemoteDesktopFixture.makeFrame(width: 320, height: 200, seed: 3)
        let other = RemoteDesktopFixture.makeFrame(width: 320, height: 200, seed: 4)
        XCTAssertTrue(RemoteFrameCompare.identical(first, first))
        XCTAssertTrue(RemoteFrameCompare.identical(first, same))
        XCTAssertFalse(RemoteFrameCompare.identical(first, other))
        XCTAssertFalse(RemoteFrameCompare.identical(first, RemoteDesktopFixture.makeFrame(width: 320, height: 202, seed: 3)),
                       "尺寸不同不算一样")

        // 只改色度面最后一行的最后一个字节（闪烁的光标就是这么小的变化）：必须比得出来。
        CVPixelBufferLockBaseAddress(same, [])
        let stride = CVPixelBufferGetBytesPerRowOfPlane(same, 1)
        let rows = CVPixelBufferGetHeightOfPlane(same, 1)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(same, 1)!.assumingMemoryBound(to: UInt8.self)
        chroma[(rows - 1) * stride + 319] ^= 0xFF
        CVPixelBufferUnlockBaseAddress(same, [])
        XCTAssertFalse(RemoteFrameCompare.identical(first, same))
    }

    // MARK: - 协议

    func test_wire_numbers_and_old_peers_ignore_the_new_keys() throws {
        XCTAssertEqual(RemoteMessage.Kind.desktopWindows.rawValue, 54)
        XCTAssertEqual(RemoteMessage.Kind.desktopWindowList.rawValue, 55)
        XCTAssertEqual(RemoteMessage.Kind.desktopGeometry.rawValue, 56)
        XCTAssertEqual(RemoteMessage.Kind.desktopWindowAction.rawValue, 91)
        XCTAssertEqual(RemoteFeature.desktopWindows, "desktop-windows")
        XCTAssertEqual(RemoteFeature.desktopWindowAction, "desktop-window-action")
        XCTAssertTrue(RemoteConstants.localFeatures.contains(RemoteFeature.desktopWindows))
        XCTAssertTrue(RemoteConstants.localFeatures.contains(RemoteFeature.desktopWindowAction))
        XCTAssertEqual(WindowProxyWire.Kind.toggleFullScreen.rawValue, 0x1E)
        let action = RemoteDesktopWindowAction(action: .toggleFullScreen)
        XCTAssertEqual(try RemoteJSON.decode(RemoteDesktopWindowAction.self, from: RemoteJSON.encode(action)), action)

        // 老主控端的开流请求没有 windowID：解出来是 nil（整块显示器）。
        let legacy = #"{"requestID":"8E6B6C7E-2D6B-4B0B-9A52-3F4E2A1B0C9D","maxWidth":1206,"maxHeight":2622,"codec":"hevc"}"#
        let request = try RemoteJSON.decode(RemoteDesktopStartRequest.self, from: Data(legacy.utf8))
        XCTAssertNil(request.windowID)

        var withWindow = request
        withWindow.windowID = 42
        XCTAssertEqual(try RemoteJSON.decode(RemoteDesktopStartRequest.self, from: RemoteJSON.encode(withWindow)).windowID, 42)

        let update = RemoteDesktopGeometryUpdate(width: 1200, height: 700, contentWidth: 1, contentHeight: 0.868)
        XCTAssertEqual(try RemoteJSON.decode(RemoteDesktopGeometryUpdate.self, from: RemoteJSON.encode(update)), update)
    }

    func test_valid_title_buttons_rejects_negative_and_out_of_bounds_coordinates() {
        let normal = [
            CGRect(x: 14, y: 10, width: 12, height: 12),
            CGRect(x: 34, y: 10, width: 12, height: 12),
            CGRect(x: 54, y: 10, width: 12, height: 12),
        ]
        XCTAssertEqual(RemoteDesktopWindows.validTitleButtons(normal, isFullScreen: false, windowSize: CGSize(width: 860, height: 644)), normal)
        XCTAssertNil(RemoteDesktopWindows.validTitleButtons(normal, isFullScreen: true, windowSize: CGSize(width: 860, height: 644)))

        // 2026-12-24 录屏实测：屏外停泊窗与屏内子浮层失配产生 `(-3213, 527)` 异常红绿灯坐标
        let bogusParked = [
            CGRect(x: -3213, y: 527, width: 12, height: 12),
            CGRect(x: -3193, y: 527, width: 12, height: 12),
            CGRect(x: -3173, y: 527, width: 12, height: 12),
        ]
        XCTAssertNil(RemoteDesktopWindows.validTitleButtons(bogusParked, isFullScreen: false, windowSize: CGSize(width: 860, height: 644)))

        let tooFarDown = [
            CGRect(x: 14, y: 200, width: 12, height: 12),
            CGRect(x: 34, y: 200, width: 12, height: 12),
            CGRect(x: 54, y: 200, width: 12, height: 12),
        ]
        XCTAssertNil(RemoteDesktopWindows.validTitleButtons(tooFarDown, isFullScreen: false, windowSize: CGSize(width: 860, height: 644)))
    }

    // MARK: - 夹具

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(3))
        }
        return true
    }

    /// 服务端（不广播，只在 127.0.0.1 监听）+ 已预先互信、已连上的手机客户端。
    private func makeRig(features: [String] = RemoteConstants.localFeatures)
        async throws -> (RemoteHostServer, FakeDesktopMac, RemoteMacClient) {
        let mac = FakeDesktopMac()
        let (server, client) = try await makeRig(features: features, mac: mac)
        return (server, mac, client)
    }

    private func makeRig(features: [String] = RemoteConstants.localFeatures, mac: FakeDesktopMac)
        async throws -> (RemoteHostServer, RemoteMacClient) {
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      localFeatures: features, desktopEnvironment: mac.environment())
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready, "服务端没起来：\(server.status)")
        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 iPhone",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                     identity: phoneIdentity)
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        return (server, client)
    }
}
