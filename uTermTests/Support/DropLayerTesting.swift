import AppKit
import SwiftUI
import UAppKitBridge
import UniformTypeIdentifiers
import XCTest

/// 拖放落点的回归用例共用的夹具。
///
/// App 里的落点都是 AppKit 的落点层（`.appKitDrop`，uAppKit 的 `UAppKitBridge`），不用 SwiftUI 的 `.onDrop`：
/// 后者收下之后要再过约 300ms 才结束拖动会话，松手后跟着光标的卡片停在原地、界面也不重画
/// （2026-12 macOS 27.2 独立探针真鼠标实测：`.onDrop` 303ms，AppKit 的落点 1ms）。
///
/// 测试宿主发不了鼠标事件，系统的拖动会话驱动不了。落点那一侧这样测：照系统的路由找落点
/// （`AppKitDropProbe.destination`，AppKit 自己找落点的那一步），把落点的回调按系统的顺序调一遍
/// （`AppKitDropProbe.drop`）。每个用例核两件事：视图树里没有 SwiftUI 的落点；该接的地方由该接的落点接，结果和以前一样。
@MainActor
enum DropLayerTesting {
    /// 摆在屏外的窗口里，等布局停稳。
    static func host(_ view: some View, size: NSSize) -> (window: NSWindow, host: NSView) {
        let rect = NSRect(origin: .zero, size: size)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, key: true)
        settle(window)
        return (window, host)
    }

    static func settle(_ window: NSWindow, seconds: TimeInterval = 0.3) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        }
    }

    static func close(_ window: NSWindow) {
        window.contentView = NSView()
        window.orderOut(nil)
    }

    /// 一块一次性的拖拽板，用例结束时释放。
    static func pasteboard(_ test: XCTestCase, items: [NSPasteboardItem] = [],
                           objects: [any NSPasteboardWriting] = []) -> NSPasteboard {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("drop-layer-\(UUID().uuidString)"))
        test.addTeardownBlock { @MainActor in pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects(items + objects))
        return pasteboard
    }

    /// 只带一种类型一份数据的拖拽板条目（各处拖拽源写的就是这样）。
    static func item(_ type: UTType, _ data: Data) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
        return item
    }

    /// 收 `types` 的落点层（按绘制顺序）。
    static func layers(accepting types: [UTType], in view: NSView) -> [AppKitDropLayerView] {
        AppKitDropProbe.dropLayers(in: view).filter { $0.acceptedTypes == types }
    }

    /// 落点 `layer` 里（左上为原点、y 向下）按比例取的一点，换成窗口坐标。
    static func point(in layer: NSView, x: CGFloat = 0.5, y: CGFloat = 0.5) -> NSPoint {
        layer.convert(NSPoint(x: layer.bounds.width * x, y: layer.bounds.height * y), to: nil)
    }

    /// 视图树里没有 SwiftUI 的落点（`.onDrop` / `.dropDestination` 挂的 `_PlatformDraggingDestinationView`）。
    static func assertNoSwiftUIDropTargets(in view: NSView, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(AppKitDropProbe.swiftUIDropTargetCount(in: view), 0,
                       "不能有 SwiftUI 的 `.onDrop`：它收下之后要再过约 300ms 才结束拖动，松手后卡片停在原地",
                       file: file, line: line)
    }

    /// 等到 `condition` 成立（拖放的结果多半在载荷异步取出来之后才落地）。
    static func wait(timeout: TimeInterval = 3, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    /// 一次拖放的结果（`AppKitDropProbe.Outcome` 的初始化在包外用不了，这里另起一个好比较的）。
    struct Result: Equatable {
        let operation: NSDragOperation
        let accepted: Bool
    }

    /// `AppKitDropProbe.drop`：交给系统会挑的那个落点、按系统顺序调一遍回调。落点不是 `expected` 时返回 nil。
    static func drop(in window: NSWindow, at location: NSPoint, pasteboard: NSPasteboard,
                     expecting expected: NSView? = nil) -> Result? {
        AppKitDropProbe.drop(in: window, at: location, pasteboard: pasteboard, expecting: expected)
            .map { Result(operation: $0.operation, accepted: $0.accepted) }
    }

    static func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
}
