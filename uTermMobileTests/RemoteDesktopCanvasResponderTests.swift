import XCTest
@testable import uTermMobile

/// 画布换第一响应者（弹 / 收软键盘）不能发生在调用的当场：调用方是 SwiftUI 的 `updateUIView`，在更新途中换第一响应者
/// 会让 AttributeGraph 判成环、主线程空转（2026-11-18 Duo：点键盘按钮后触摸全无反应）。
@MainActor
final class RemoteDesktopCanvasResponderTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    private func mountedCanvas(source: (any RemoteDesktopExternalSource)? = nil) throws -> RemoteDesktopCanvasView {
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let session = RemoteDesktopSession(client: client, maxWidth: 1280, maxHeight: 800, source: source)
        if source != nil {
            session.externalConfigured(displaySize: CGSize(width: 1280, height: 800), streamWidth: 1280, streamHeight: 800,
                                       canControl: true, controlNote: nil)
        }
        let canvas = RemoteDesktopCanvasView(session: session, keys: RemoteDesktopKeyState())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.isHidden = false
        window.makeKey()
        self.window = window
        canvas.frame = window.bounds
        window.addSubview(canvas)
        return canvas
    }

    private func turnRunLoop() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    private func keyInput(of canvas: RemoteDesktopCanvasView) throws -> RemoteKeyInputView {
        try XCTUnwrap(canvas.subviews.compactMap { $0 as? RemoteKeyInputView }.first)
    }

    func testMountingDoesNotTakeFirstResponderOnTheSpot() async throws {
        let canvas = try mountedCanvas()
        XCTAssertFalse(canvas.isFirstResponder, "挂上窗口的当场不换第一响应者")
        await turnRunLoop()
        XCTAssertTrue(canvas.isFirstResponder, "这一轮跑完画布才当第一响应者（外接键盘要用）")
        canvas.teardown()
    }

    func testShowingAndHidingKeyboardChangesResponderOnlyAfterTheCurrentTurn() async throws {
        let canvas = try mountedCanvas()
        let input = try keyInput(of: canvas)
        await turnRunLoop()

        canvas.setKeyboardVisible(true)
        XCTAssertFalse(input.isFirstResponder, "调用的当场不换")
        await turnRunLoop()
        XCTAssertTrue(input.isFirstResponder)

        canvas.setKeyboardVisible(false)
        XCTAssertTrue(input.isFirstResponder, "收起也一样")
        await turnRunLoop()
        XCTAssertFalse(input.isFirstResponder)
        XCTAssertTrue(canvas.isFirstResponder, "收起软键盘后画布接着当第一响应者")
        canvas.teardown()
    }

    func testLastRequestWinsWhenToggledWithinOneTurn() async throws {
        let canvas = try mountedCanvas()
        let input = try keyInput(of: canvas)
        await turnRunLoop()
        canvas.setKeyboardVisible(true)
        canvas.setKeyboardVisible(false)
        await turnRunLoop()
        XCTAssertFalse(input.isFirstResponder, "同一轮里先要后不要：最后不弹")
        canvas.teardown()
    }

    // MARK: - 系统键盘自带的「粘贴」

    func testSystemPasteIsForwardedInsteadOfIgnored() {
        let input = RemoteKeyInputView()
        let paste = #selector(UIResponderStandardEditActions.paste(_:))
        XCTAssertFalse(input.canPerformAction(paste, withSender: nil), "没人接的时候不声称能粘贴")
        var pasted = 0
        input.onPaste = { pasted += 1 }
        XCTAssertTrue(input.canPerformAction(paste, withSender: nil), "系统据此决定给不给「粘贴」")
        input.paste(nil)
        XCTAssertEqual(pasted, 1, "点了系统键盘上的粘贴：交给外面按「粘贴到 Mac」处理")
    }

    func testCanvasPassesSystemPasteOn() async throws {
        let canvas = try mountedCanvas()
        var pasted = 0
        canvas.onSystemPaste = { pasted += 1 }
        try keyInput(of: canvas).paste(nil)
        XCTAssertEqual(pasted, 1)
        canvas.teardown()
    }

    // MARK: - 触摸屏模式的落点

    func testTouchPointMapsIntoThePicture() {
        // 200×100 的画面放进 400×280：左右贴边，上下各留 40。
        let viewport = RemoteDesktopViewport(contentSize: CGSize(width: 200, height: 100),
                                             viewSize: CGSize(width: 400, height: 280), bleedsIntoCorners: true)
        XCTAssertEqual(viewport.source(at: CGPoint(x: 200, y: 140)), CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(viewport.source(at: CGPoint(x: 0, y: 40)), .zero)
        XCTAssertEqual(viewport.source(at: CGPoint(x: -5, y: 500)), CGPoint(x: 0, y: 1), "落在画面外的收到画面边上")
    }

    // MARK: - 鼠标、Apple Pencil 悬停

    /// 触摸屏模式下以前直接忽略；现在和触控板模式一样，指针跟过去、不按键。
    func testHoverMovesTheMacPointerInBothModes() async throws {
        for touchMode in [false, true] {
            let source = RecordingSource(prefersDirectTouch: false)
            let canvas = try mountedCanvas(source: source)
            canvas.updateContentSize(CGSize(width: 1280, height: 800))
            canvas.setTouchMode(touchMode)
            canvas.layoutIfNeeded()
            let picture = canvas.pictureFrame
            XCTAssertGreaterThan(picture.width, 0)
            canvas.hover(at: CGPoint(x: picture.minX + picture.width * 0.25, y: picture.minY + picture.height * 0.75))
            let sent = try await firstInput(from: source)
            guard case .move(let x, let y) = sent else { return XCTFail("触摸屏模式 \(touchMode)：\(sent)") }
            XCTAssertEqual(x, 0.25, accuracy: 0.001)
            XCTAssertEqual(y, 0.75, accuracy: 0.001)
            XCTAssertEqual(source.inputs.count, 1, "只移动，不按键")
            canvas.teardown()
            window = nil
        }
    }

    /// 按住到点就震，接着移动不再震第二下（2026-12-25 user：「现在是移动后才会轻震」）；触控板模式照旧在按下左键时震。
    func testHoldSignalsBeforeTheFingerMoves() throws {
        let canvas = try mountedCanvas(source: RecordingSource(prefersDirectTouch: false))
        var signals = 0
        canvas.signalHold = { signals += 1 }
        canvas.apply([.pointerJumped(to: CGPoint(x: 100, y: 100)), .hoverBegan])
        XCTAssertEqual(signals, 1, "还没移动就要震")
        canvas.apply([.dragBegan, .pointerJumped(to: CGPoint(x: 140, y: 100))])
        XCTAssertEqual(signals, 1)
        canvas.apply([.dragEnded])
        canvas.teardown()

        let trackpad = try mountedCanvas(source: RecordingSource(prefersDirectTouch: false))
        trackpad.signalHold = { signals += 1 }
        trackpad.apply([.dragBegan])
        XCTAssertEqual(signals, 2)
        trackpad.teardown()
    }

    /// 放大、回到整幅各报一次：胶囊上的「适配屏幕」只在放大着时出现（2026-12-25 user：「点了没用」）。
    func testReportsWhenThePictureIsZoomed() async throws {
        let canvas = try mountedCanvas(source: RecordingSource(prefersDirectTouch: false))
        canvas.updateContentSize(CGSize(width: 1280, height: 800))
        canvas.layoutIfNeeded()
        var reports: [Bool] = []
        canvas.onZoomedChange = { reports.append($0) }
        let anchor = CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
        canvas.apply([.zoomed(by: 1.5, anchor: anchor)])
        canvas.apply([.zoomed(by: 1.2, anchor: anchor)])
        await turnRunLoop()
        XCTAssertEqual(reports, [true])
        canvas.resetViewport()
        await turnRunLoop()
        XCTAssertEqual(reports, [true, false])
        canvas.teardown()
    }

    /// 目标本身是触摸屏：它没有悬停，什么都不发。
    func testHoverSendsNothingToATouchScreenTarget() async throws {
        let source = RecordingSource(prefersDirectTouch: true)
        let canvas = try mountedCanvas(source: source)
        canvas.updateContentSize(CGSize(width: 1280, height: 800))
        canvas.setTouchMode(true)
        canvas.layoutIfNeeded()
        canvas.hover(at: CGPoint(x: canvas.pictureFrame.midX + 40, y: canvas.pictureFrame.midY))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(source.inputs, [])
        canvas.teardown()
    }

    /// 菜单栏让开屏幕圆角后，画在哪儿就点到哪儿：悬停在画出来的苹果图标上，发给 Mac 的是图标在 Mac 上的位置。
    func testHoverOnTheNarrowedMenuBarHitsWhatIsDrawn() async throws {
        let source = RecordingSource(prefersDirectTouch: false)
        let canvas = try mountedCanvas(source: source)
        // 和屏幕一个比例的 Mac 屏幕：画面贴满，上面两个角落在屏幕圆角里。
        let display = CGSize(width: canvas.bounds.width * 2, height: canvas.bounds.height * 2)
        canvas.updateContentSize(display)
        canvas.updateMenuBarHeight(30)
        canvas.layoutIfNeeded()
        guard let fit = canvas.menuBarRestFit else { throw XCTSkip("这台设备的屏幕没有圆角") }
        for _ in 0..<100 where canvas.menuBarFit != fit { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(canvas.menuBarFit, fit, "收到位")
        XCTAssertGreaterThan(fit.left, 0)
        XCTAssertEqual(fit.left, fit.right, accuracy: 0.001)

        let logo = CGPoint(x: 20 / display.width, y: 15 / display.height)
        let drawn = fit.displayed(logo)
        XCTAssertGreaterThan(drawn.x, logo.x)
        let before = source.inputs.count
        let picture = canvas.pictureFrame
        canvas.hover(at: CGPoint(x: picture.minX + drawn.x * picture.width, y: picture.minY + drawn.y * picture.height))
        // 收菜单栏的动画每帧都走节拍器，指针的初始位置那时已经发过一次；看悬停之后的那一次。
        for _ in 0..<100 where source.inputs.count == before { try await Task.sleep(for: .milliseconds(20)) }
        guard source.inputs.count > before, case .move(let x, let y)? = source.inputs.last else {
            return XCTFail("没有移动指针：\(source.inputs)")
        }
        XCTAssertEqual(CGFloat(x), logo.x, accuracy: 0.001)
        XCTAssertEqual(CGFloat(y), logo.y, accuracy: 0.001)

        canvas.updateMenuBarHeight(0)
        XCTAssertNil(canvas.menuBarFit, "菜单栏没了（App 全屏）就照原样画")
        canvas.teardown()
    }

    /// 指针走到四个角上，画面不缩、不挪（2026-12-25 user：「鼠标移动到四角的时候不再缩放填充」）。
    func testPointerInACornerLeavesThePictureAlone() async throws {
        let source = RecordingSource(prefersDirectTouch: false)
        let canvas = try mountedCanvas(source: source)
        canvas.updateContentSize(CGSize(width: canvas.bounds.width * 2, height: canvas.bounds.height * 2))
        canvas.layoutIfNeeded()
        let resting = canvas.pictureFrame
        for corner in [CGPoint(x: resting.minX + 4, y: resting.maxY - 4), CGPoint(x: resting.maxX - 4, y: resting.maxY - 4),
                       CGPoint(x: resting.minX + 4, y: resting.minY + 4), CGPoint(x: resting.maxX - 4, y: resting.minY + 4)] {
            let sent = source.inputs.count
            canvas.hover(at: corner)
            for _ in 0..<50 where source.inputs.count == sent { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertGreaterThan(source.inputs.count, sent, "指针照样到得了角上")
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(canvas.pictureFrame, resting)
        }
        canvas.teardown()
    }

    /// 和屏幕一个比例的画面贴满整屏：四个角都报给 Mac；有黑边的真显示器不报。
    func testCornerCutsFollowThePicture() throws {
        let canvas = try mountedCanvas(source: RecordingSource(prefersDirectTouch: false))
        canvas.updateContentSize(CGSize(width: canvas.bounds.width * 2, height: canvas.bounds.height * 2))
        canvas.layoutIfNeeded()
        guard !canvas.cornerCuts.isEmpty else { throw XCTSkip("这台设备的屏幕没有圆角") }
        XCTAssertGreaterThan(canvas.cornerCuts.topLeft, 40)
        XCTAssertEqual(canvas.cornerCuts.topLeft, canvas.cornerCuts.bottomRight, accuracy: 1)
        canvas.updateContentSize(CGSize(width: 1000, height: 1000))
        XCTAssertTrue(canvas.cornerCuts.isEmpty)
        canvas.teardown()
    }

    private func firstInput(from source: RecordingSource) async throws -> RemoteDesktopInput {
        for _ in 0..<100 where source.inputs.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        return try XCTUnwrap(source.inputs.first, "指针没发出去")
    }

    /// 只记下画布发出的输入。
    private final class RecordingSource: RemoteDesktopExternalSource {
        let prefersDirectTouch: Bool
        private(set) var inputs: [RemoteDesktopInput] = []

        init(prefersDirectTouch: Bool) { self.prefersDirectTouch = prefersDirectTouch }

        func open(_ session: RemoteDesktopSession) {}
        func close() {}
        func send(_ input: RemoteDesktopInput) { inputs.append(input) }
        func setPaused(_ paused: Bool) {}
        var acceptsPaste: Bool { false }
        func paste(_ content: RemoteDesktopPaste) throws {}
        var pictureCarriesPointer: Bool { false }
        var actions: [RemoteDesktopExternalAction] { [] }
        var gestures: [RemoteDesktopExternalAction] { [] }
        func perform(_ action: RemoteDesktopExternalAction) {}
        func follow(landscape: Bool) {}
    }
}
