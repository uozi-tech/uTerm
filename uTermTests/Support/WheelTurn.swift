import AppKit

/// 在窗口里转几下鼠标滚轮，走和真事件一样的路：事件队列 → 本地监视器 → AppKit 找指针下的视图。只进这个进程，不动用户的指针。
///
/// 触控板手势不能这样测：AppKit 接管手势（responsive scrolling）之后不从这个队列里读，只滚开头一步。
@MainActor
enum WheelTurn {
    private typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
    /// 事件在窗口里的位置没有公开的写法，不写的话 AppKit 找不到指针下的视图。
    private static let setWindowLocation = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation")
        .map { unsafeBitCast($0, to: SetWindowLocation.self) }

    /// 在 `window` 的 `point`（窗口坐标）上滚 `steps` 步，每步 `delta` 点。
    static func send(to window: NSWindow, at point: NSPoint, delta: Int, steps: Int) throws {
        guard let setWindowLocation else { throw CocoaError(.featureUnsupported) }
        for _ in 0 ..< steps {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(delta), wheel2: 0,
                                   wheel3: 0) else { throw CocoaError(.featureUnsupported) }
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(delta))
            for field in [51, 91, 92] as [UInt32] {
                CGEventField(rawValue: field).map { cg.setIntegerValueField($0, value: Int64(window.windowNumber)) }
            }
            setWindowLocation(cg, CGPoint(x: point.x, y: window.frame.height - point.y))
            guard let event = NSEvent(cgEvent: cg) else { throw CocoaError(.featureUnsupported) }
            NSApp.postEvent(event, atStart: false)
            // 测试里没有 `NSApp.run` 在取事件：自己取、自己派（取的时候 `NSApp.currentEvent` 才是它）。
            while let next = NSApp.nextEvent(matching: .scrollWheel, until: Date(timeIntervalSinceNow: 0.02), inMode: .default,
                                             dequeue: true) {
                NSApp.sendEvent(next)
            }
        }
    }
}
