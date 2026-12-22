import UIKit
import XCTest
@testable import uTermMobile

/// 并行执行的命令输出（iOS，`ParOutputHost`）：贴底、拷贝。
@MainActor
final class ParOutputViewTests: XCTestCase {
    private func lines(_ range: Range<Int>) -> [PLine] {
        range.map { PLine(kind: .out, text: "line \($0) of the output") }
    }

    private func apply(_ host: ParOutputHost, _ lines: [PLine]) {
        host.apply(lines: lines, accent: .systemBlue, font: .monospacedSystemFont(ofSize: 12.5, weight: .regular),
                   inset: UIEdgeInsets(top: 9, left: 12, bottom: 9, right: 12))
    }

    private func makeWindow(_ view: UIView, size: CGSize) throws -> UIWindow {
        let window = UIWindow(windowScene: try XCTUnwrap(MobileProbeWindow.activeScene()))
        window.frame = CGRect(origin: .zero, size: size)
        let controller = UIViewController()
        window.rootViewController = controller
        window.isHidden = false
        view.frame = CGRect(origin: .zero, size: size)
        controller.view.addSubview(view)
        return window
    }

    private func settle(_ window: UIWindow) {
        window.layoutIfNeeded()
        // 等攒着的行写进去。
        RunLoop.main.run(until: Date().addingTimeInterval(ParallelOutputPump.writeInterval * 3))
        window.layoutIfNeeded()
    }

    func testScrollingPaneStaysAtTheTail() throws {
        for (first, more) in [(8, 4), (200, 60)] {
            let host = ParOutputHost()
            let window = try makeWindow(host, size: CGSize(width: 390, height: 94))
            defer { window.isHidden = true }
            var all = lines(0..<first)
            apply(host, all)
            settle(window)
            func gap() -> CGFloat { host.textView.contentSize.height - host.textView.bounds.maxY }
            XCTAssertEqual(gap(), 0, accuracy: 2, "\(first) 行：进来就停在最后一行")
            all += lines(first..<(first + more))
            apply(host, all)
            settle(window)
            XCTAssertEqual(gap(), 0, accuracy: 2, "\(first) 行之后又来了 \(more) 行")
        }
    }

    func testCopyGivesTheOutputWithoutMarks() {
        let host = ParOutputHost()
        apply(host, [PLine(kind: .cmd, text: "echo a\necho b"), PLine(kind: .out, text: "a")])
        RunLoop.main.run(until: Date().addingTimeInterval(ParallelOutputPump.writeInterval * 3))
        host.textView.selectedRange = NSRange(location: 0, length: host.textView.textStorage.length)
        let text = ParallelOutputText.plainText(host.textView.textStorage.attributedSubstring(from: host.textView.selectedRange))
        XCTAssertEqual(text, "echo a\necho b\na")
    }
}
