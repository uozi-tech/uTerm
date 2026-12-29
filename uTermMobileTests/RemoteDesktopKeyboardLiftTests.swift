import CoreVideo
import SwiftUI
import XCTest
@testable import uTermMobile

/// 远程桌面弹出软键盘：画面不缩小，按原来的大小整块往上挪，下沿落在键盘（键盘条）上面；顶边那截怎么挪出来见
/// `RemoteDesktopViewportKeyboardTests`。
///
/// 2026-11-30 user：「现在键盘展开的时候画面会变小，我现在想你不要变小。改为画面上移」。原来画布缩到键盘上面那一块，
/// 画面跟着等比缩小；只看一个窗口时还请 Mac 把窗口缩到那块里。真机挂真的 `RemoteDesktopScreen`（画面是画廊用的一张图），
/// 键盘收着、弹着各挂一次，比画面的大小和位置。外接键盘时系统不弹软键盘，跳过。
@MainActor
final class RemoteDesktopKeyboardLiftTests: XCTestCase {
    private var restore: (() -> Void)?
    private var observer: NSObjectProtocol?

    /// 通知回调里记下键盘的最终位置（回调在主队列上，读写都在主线程）。
    private final class KeyboardFrame: @unchecked Sendable {
        var value: CGRect?
    }

    override func tearDown() async throws {
        restore?()
        restore = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        try await super.tearDown()
    }

    private func picture(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer)
        let image = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(image, [])
        if let base = CVPixelBufferGetBaseAddress(image) {
            memset(base, 0x60, CVPixelBufferGetDataSize(image))
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        return image
    }

    private func canvas(in view: UIView) -> RemoteDesktopCanvasView? {
        if let match = view as? RemoteDesktopCanvasView { return match }
        for subview in view.subviews {
            if let found = canvas(in: subview) { return found }
        }
        return nil
    }

    /// 挂在宿主 App 的主窗口上（软键盘只给 key window 弹），返回窗口与画布。
    private func mount(keyBar: Bool, window windowID: UInt32?, toolbar: Bool = false,
                       pointSize: CGSize? = nil) async throws -> (UIWindow, RemoteDesktopCanvasView) {
        restore?()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController
        let client = RemoteMacClient(macName: "MacBook Pro", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let session = RemoteDesktopSession(client: client, maxWidth: 3024, maxHeight: 1964)
        let size = pointSize ?? CGSize(width: 1512, height: 982)
        session.showGalleryWindow(try picture(width: Int(size.width), height: Int(size.height)), windowID: windowID,
                                  title: windowID == nil ? nil : "prod-web-01", pointSize: size)
        window.rootViewController = UIHostingController(rootView: RemoteDesktopScreen(
            client: client, started: session, initialWindow: windowID, keyBar: keyBar, toolbar: toolbar, gestureIntro: false, onClose: {}))
        window.makeKeyAndVisible()
        restore = {
            window.endEditing(true)
            session.stop()
            window.rootViewController = original
        }
        try await Task.sleep(for: .milliseconds(keyBar ? 1_500 : 900))
        window.layoutIfNeeded()
        return (window, try XCTUnwrap(canvas(in: window), "远程桌面画布"))
    }

    /// 只看一个窗口、按设备调过大小：竖握左右铺满，上下让开屏幕圆角和灵动岛（横握四周都让），空处补窗口边缘的颜色，不留黑边
    /// （2026-12-28 user 定；之前是整个铺满、角被屏幕切掉）。
    func testFittedWindowFillsTheShortSideAndClearsTheCorners() async throws {
        let (_, first) = try await mount(keyBar: false, window: 1)
        let insets = first.windowInsets
        let room = RemoteDesktopWindowRoom.room(first.bounds.size, insets: insets)
        let (window, canvas) = try await mount(keyBar: false, window: 1, pointSize: room)
        XCTAssertEqual(canvas.windowInsets, insets)
        let frame = canvas.convert(canvas.pictureFrame, to: window), screen = window.bounds
        XCTAssertEqual(frame.minX, screen.minX + insets.left, accuracy: 1)
        XCTAssertEqual(frame.maxX, screen.maxX - insets.right, accuracy: 1)
        XCTAssertEqual(frame.minY, screen.minY + insets.top, accuracy: 1)
        XCTAssertEqual(frame.maxY, screen.maxY - insets.bottom, accuracy: 1)
        XCTAssertEqual(canvas.windowEdgeFill != nil, insets != .zero, "让出来的地方不留黑")
        if window.safeAreaInsets.top > 40, screen.height > screen.width {
            XCTAssertGreaterThan(insets.top, 40, "竖握让开灵动岛")
            XCTAssertGreaterThan(insets.bottom, 40)
        }
    }

    /// 没有常驻的顶栏和底栏：看整个屏幕时，横竖握画布都占满整块屏幕（2026-12-25 user 定）。
    func testWholeScreenCanvasFillsTheScreen() async throws {
        let (window, canvas) = try await mount(keyBar: false, window: nil)
        let frame = canvas.convert(canvas.bounds, to: window)
        XCTAssertEqual(frame.minY, window.bounds.minY, accuracy: 1)
        XCTAssertEqual(frame.height, window.bounds.height, accuracy: 1)
        XCTAssertEqual(frame.width, window.bounds.width, accuracy: 1)
        XCTAssertEqual(canvas.coveredBottom, 0)
    }

    /// 画面里亮着的像素的范围（胶囊的底色比黑亮；截图里画面本身是黑的）。去掉正中那块：指针在那里。
    private func litArea(in window: UIWindow, above limit: CGFloat) throws -> CGRect {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = try XCTUnwrap(UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }.cgImage)
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var area = CGRect.null
        for y in 0..<min(height, Int(limit)) {
            for x in 0..<width where pixels[y * width + x] > 28 && abs(x - width / 2) > 40 {
                area = area.union(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return area
    }

    /// 点「…」胶囊就地长成一竖列图标，没有横在画面上的工具卡（2026-12-25 user 定）；画面不跟着挪。
    func testToolsUnfoldAsAColumnAtTheEdge() async throws {
        let button = RemoteDesktopFloatingControls.buttonSize
        let (window, canvas) = try await mount(keyBar: false, window: nil, toolbar: true)
        let area = try litArea(in: window, above: window.bounds.height)
        XCTAssertLessThanOrEqual(area.width, button + 2, "只有一列：\(area)")
        XCTAssertGreaterThanOrEqual(area.height, 4 * button)
        XCTAssertTrue(area.minX > window.bounds.width * 0.75 || area.maxX < window.bounds.width * 0.25, "贴着一侧：\(area)")
        XCTAssertEqual(canvas.coveredBottom, 0)

        let (lifted, liftedCanvas) = try await mount(keyBar: true, window: nil, toolbar: true)
        try await Task.sleep(for: .milliseconds(600))
        lifted.layoutIfNeeded()
        let keyBarTop = liftedCanvas.convert(liftedCanvas.bounds, to: lifted).maxY - liftedCanvas.coveredBottom
        let above = try litArea(in: lifted, above: keyBarTop)
        XCTAssertGreaterThanOrEqual(above.minY, 0)
        XCTAssertLessThan(above.maxY, keyBarTop, "整列都在键盘条上面：\(above)")
        XCTAssertGreaterThanOrEqual(above.height, 3 * button)
    }

    private func checkLifted(window windowID: UInt32?) async throws {
        let (_, resting) = try await mount(keyBar: false, window: windowID)
        let restingSize = resting.pictureFrame.size
        XCTAssertGreaterThan(restingSize.height, 100)

        let keyboardFrame = KeyboardFrame()
        observer = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification,
                                                          object: nil, queue: .main) { note in
            keyboardFrame.value = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        }
        let (window, lifted) = try await mount(keyBar: true, window: windowID)
        let screenHeight = window.screen.bounds.height
        let up = { keyboardFrame.value.map { MKeyBarKeyboard.coversScreen(frame: $0, screenHeight: screenHeight) } ?? false }
        for _ in 0..<40 where !up() { try await Task.sleep(for: .milliseconds(100)) }
        guard up(), let keyboard = keyboardFrame.value else {
            throw XCTSkip("没弹出软键盘（接着外接键盘？最后一次键盘位置 \(String(describing: keyboardFrame.value))）")
        }
        // 键盘停稳、排版跟上。
        try await Task.sleep(for: .milliseconds(600))
        window.layoutIfNeeded()
        let keyboardTop = window.convert(keyboard, from: window.screen.coordinateSpace).minY
        let frame = lifted.convert(lifted.pictureFrame, to: window)

        XCTAssertEqual(frame.width, restingSize.width, accuracy: 1, "画面宽度不变")
        XCTAssertEqual(frame.height, restingSize.height, accuracy: 1,
                       "弹出键盘画面不缩小（收着 \(restingSize)，弹着 \(frame.size)）")
        // 键盘条浮在画布底边上：看得全的是它上面那块。
        XCTAssertGreaterThan(lifted.coveredBottom, 20)
        var canvas = lifted.convert(lifted.bounds, to: window)
        XCTAssertEqual(canvas.maxY, keyboardTop, accuracy: 1, "画布一直到键盘上沿")
        canvas.size.height -= lifted.coveredBottom
        XCTAssertLessThanOrEqual(frame.maxY, keyboardTop - 20, "画面下沿在键盘条上面（键盘上沿 \(keyboardTop)，画面 \(frame)）")
        if frame.height > canvas.height + 1 {
            // 放不下（Duo 横屏铺满）：底边贴着键盘条，上面那截藏在画布外。
            XCTAssertEqual(frame.maxY, canvas.maxY, accuracy: 1, "下沿贴着键盘条（画布 \(canvas)，画面 \(frame)）")
            XCTAssertLessThan(frame.minY, canvas.minY - 1, "上面那截藏在画布外")
        } else {
            // 放得下（竖屏 iPhone 看横屏的 Mac，上下本来就有黑边）：整块都在可见区里。
            XCTAssertGreaterThanOrEqual(frame.minY, canvas.minY - 1, "放得下时不藏（画布 \(canvas)，画面 \(frame)）")
            XCTAssertLessThanOrEqual(frame.maxY, canvas.maxY + 1, "放得下时不藏（画布 \(canvas)，画面 \(frame)）")
        }
    }

    func testWholeScreenMovesUpInsteadOfShrinking() async throws {
        try await checkLifted(window: nil)
    }

    /// 只看一个窗口时画布也不缩：画布大小不变，Mac 上的窗口就不会被请着缩到键盘上面那一块。
    func testWindowModeMovesUpInsteadOfShrinking() async throws {
        try await checkLifted(window: 1)
    }
}
