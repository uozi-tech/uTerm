import AppKit
import CodeEditTextView
import SwiftUI
import XCTest
@testable import uTerm

/// 代码预览 / 编辑器（`CodeEditorView`，CodeEditTextView + tree-sitter）的主线程成本：打开、上色、打字、滚动。
///
/// 一份约 200 KB 的 Swift（全文都上色的那一档）和一份约 1.5 MB 的（只给可视区附近上色的那一档）。
/// 绝对毫秒只打印（Debug 是 `-Onone`，读数要用 `-O` 编的测试包看）。
@MainActor
final class CodeEditorCostTests: XCTestCase {
    private var windows: [NSWindow] = []

    private func closeAllWindows() {
        for window in windows {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        windows.removeAll()
    }

    static func source(bytes: Int) -> String {
        var parts: [String] = []
        var size = 0, index = 0
        while size < bytes {
            let part = """
                /// 第 \(index) 个处理函数。
                struct Handler\(index): Sendable {
                    let name: String = "handler-\(index)"
                    var count = \(index)

                    func run(_ input: [Int], limit: Int = \(index % 97)) async throws -> Int {
                        guard !input.isEmpty else { return 0 }
                        let total = input.prefix(limit).reduce(0, +) // 求和
                        return total > 10 ? total : count
                    }
                }


                """
            parts.append(part)
            size += part.utf8.count
            index += 1
        }
        return parts.joined()
    }

    private struct Fixture {
        let buffer: FileBuffer
        let host: NSHostingView<CodeEditorView>
        let scroll: NSScrollView
        let textView: TextView
        let controller: CodeEditorController
        let openMS: Double
    }

    private func mount(_ text: String) throws -> Fixture {
        let buffer = FileBuffer(remotePath: "/tmp/Probe.swift", kind: .code(language: "swift"))
        buffer.text = text
        let start = CACurrentMediaTime()
        let host = NSHostingView(rootView: CodeEditorView(buffer: buffer))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        windows.append(ProbeWindow.make(contentRect: host.frame, contentView: host, placement: .transparentOnScreen))
        ProbeWindow.isolateHostWindows(keeping: windows)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let openMS = (CACurrentMediaTime() - start) * 1000
        let scroll = try XCTUnwrap(host.firstScrollView())
        let textView = try XCTUnwrap(scroll.documentView as? TextView)
        let controller = try XCTUnwrap(textView.delegate as? CodeEditorController)
        return Fixture(buffer: buffer, host: host, scroll: scroll, textView: textView, controller: controller, openMS: openMS)
    }

    private func color(_ textView: TextView, at text: String) -> NSColor? {
        let range = (textView.string as NSString).range(of: text)
        guard range.location != NSNotFound else { return nil }
        return textView.textStorage?.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
    }

    /// 主线程这段时间里最长的一次停顿（毫秒）。
    private func longestStall(for duration: Double) async throws -> Double {
        var longest = 0.0
        let until = CACurrentMediaTime() + duration
        while CACurrentMediaTime() < until {
            let start = CACurrentMediaTime()
            try await Task.sleep(for: .milliseconds(1))
            longest = max(longest, (CACurrentMediaTime() - start) * 1000)
        }
        return longest
    }

    private func measure(bytes: Int) async throws {
        defer { closeAllWindows() }
        await CodeHighlighter.warmUp(language: "swift")
        let fixture = try mount(Self.source(bytes: bytes))
        let textView = fixture.textView
        // 打开后等上色：这段时间里主线程最长的一次停顿就是「铺颜色」。
        var openStall = 0.0
        let deadline = CACurrentMediaTime() + 20
        while color(textView, at: "struct") != EditorTheme.synKeyword, CACurrentMediaTime() < deadline {
            openStall = max(openStall, try await longestStall(for: 0.05))
        }
        XCTAssertEqual(color(textView, at: "struct"), EditorTheme.synKeyword, "开头的关键字要上色")
        try await Task.sleep(for: .milliseconds(200))

        // 打字：在第一屏的一行里一个一个插；按键本身，和停下来之后重新上色的那一次停顿。
        let at = (textView.string as NSString).range(of: "guard").location
        var keys: [Double] = [], stalls: [Double] = []
        for step in 0..<6 {
            for offset in 0..<4 {
                let start = CACurrentMediaTime()
                textView.replaceCharacters(in: NSRange(location: at + step * 4 + offset, length: 0), with: "a")
                fixture.host.layoutSubtreeIfNeeded()
                keys.append((CACurrentMediaTime() - start) * 1000)
                try await Task.sleep(for: .milliseconds(15))
            }
            stalls.append(try await longestStall(for: 0.6))
        }
        XCTAssertTrue(fixture.buffer.text.contains("aaaaaaaaguard") || fixture.buffer.text.contains("aguard"))

        // 滚：一步 60 点，把经过的行排出来。
        var steps: [Double] = []
        for step in 0..<200 {
            let start = CACurrentMediaTime()
            fixture.scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(step) * 60))
            fixture.scroll.reflectScrolledClipView(fixture.scroll.contentView)
            fixture.host.layoutSubtreeIfNeeded()
            fixture.host.displayIfNeeded()
            steps.append((CACurrentMediaTime() - start) * 1000)
            if step % 10 == 9 { try await Task.sleep(for: .milliseconds(4)) }
        }
        print(String(format: """
            [editor-cost] bytes=%d open=%.1fms open-stall=%.1fms key p50=%.2f p95=%.2fms recolor-stall p50=%.1f max=%.1fms \
            scroll p50=%.2f p95=%.2f max=%.2fms
            """, bytes, fixture.openMS, openStall, ProbeMetrics.percentile(keys, 0.5), ProbeMetrics.percentile(keys, 0.95),
            ProbeMetrics.percentile(stalls, 0.5), stalls.max() ?? 0, ProbeMetrics.percentile(steps, 0.5),
            ProbeMetrics.percentile(steps, 0.95), steps.max() ?? 0))
    }

    func testMediumFileCost() async throws { try await measure(bytes: 200_000) }
    func testLargeFileCost() async throws { try await measure(bytes: 1_500_000) }
}
