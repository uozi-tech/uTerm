import SwiftUI
import XCTest
@testable import uTerm

/// `BindingAdapters.swift` 里几种绑定转换：弹窗关掉时往回写 nil、写非 nil、源变了读到什么。
@MainActor
final class BindingAdaptersTests: XCTestCase {
    /// 绑定的源：一个可写的盒子。
    @MainActor final class Box<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
        var binding: Binding<Value> { Binding(get: { self.value }, set: { self.value = $0 }) }
    }

    private enum Tool: String { case claude, codex }

    // MARK: - only(where:)

    func testOnlyShowsValueToTheMatchingPresenterOnly() {
        let source = Box<Int?>(4)
        let even = source.binding.only { $0.isMultiple(of: 2) }
        let odd = source.binding.only { !$0.isMultiple(of: 2) }
        XCTAssertEqual(even.wrappedValue, 4)
        XCTAssertNil(odd.wrappedValue, "不满足条件的呈现点看不到它，不会同时弹两个")

        source.value = 5
        XCTAssertNil(even.wrappedValue, "读的是源此刻的值")
        XCTAssertEqual(odd.wrappedValue, 5)
    }

    func testOnlyDismissClearsTheSource() {
        let source = Box<Int?>(4)
        let even = source.binding.only { $0.isMultiple(of: 2) }
        even.wrappedValue = nil
        XCTAssertNil(source.value, "弹窗关掉写 nil，源跟着清空")
    }

    func testOnlyPassesWritesThroughEvenWhenHidden() {
        let source = Box<Int?>(nil)
        let odd = source.binding.only { !$0.isMultiple(of: 2) }
        odd.wrappedValue = 2
        XCTAssertEqual(source.value, 2, "写入原样落到源上，条件只管读")
        XCTAssertNil(odd.wrappedValue)
    }

    func testOnlyWithConditionOutsideTheValue() {
        let source = Box<String?>("a")
        let stripVisible = Box(false)
        let emptyState = source.binding.only { _ in !stripVisible.value }
        XCTAssertEqual(emptyState.wrappedValue, "a")
        stripVisible.value = true
        XCTAssertNil(emptyState.wrappedValue)
    }

    // MARK: - init(_:onDismiss:)

    func testReadOnlyValueReadsLiveAndClearsOnDismiss() {
        let model = Box<String?>(nil)
        let clears = Box(0)
        let binding = Binding(model.value, onDismiss: { clears.value += 1; model.value = nil })
        XCTAssertNil(binding.wrappedValue)

        model.value = "出错了"
        XCTAssertEqual(binding.wrappedValue, "出错了", "每次读都现取，不是建绑定时的快照")

        binding.wrappedValue = nil
        XCTAssertEqual(clears.value, 1, "写 nil = 关掉，调一次清除")
        XCTAssertNil(model.value)
    }

    func testReadOnlyValueIgnoresNonNilWrites() {
        let model = Box<String?>("旧")
        let clears = Box(0)
        let binding = Binding(model.value, onDismiss: { clears.value += 1 })
        binding.wrappedValue = "新"
        XCTAssertEqual(clears.value, 0)
        XCTAssertEqual(model.value, "旧", "只读的源不会被写")
    }

    // MARK: - resolved(_:)

    func testResolvedReadsResolvedValueAndWritesRawValue() {
        let stored = Box("bogus")
        let tool = stored.binding.resolved { Tool(rawValue: $0) ?? .claude }
        XCTAssertEqual(tool.wrappedValue, .claude, "认不出的存值按解析规则退回")

        tool.wrappedValue = .codex
        XCTAssertEqual(stored.value, "codex")
        XCTAssertEqual(tool.wrappedValue, .codex)
    }

    func testResolvedFollowsTheResolverEachRead() {
        let stored = Box(Tool.codex.rawValue)
        let available = Box<Set<Tool>>([.claude, .codex])
        let tool = stored.binding.resolved { raw in
            Tool(rawValue: raw).flatMap { available.value.contains($0) ? $0 : nil } ?? .claude
        }
        XCTAssertEqual(tool.wrappedValue, .codex)
        available.value = [.claude]
        XCTAssertEqual(tool.wrappedValue, .claude, "可选项变了，读到的跟着变；存着的值不动")
        XCTAssertEqual(stored.value, "codex")
    }

    // MARK: - Set[contains:]

    func testSetContainsSubscriptInsertsAndRemoves() {
        var set: Set<Int> = [1]
        XCTAssertTrue(set[contains: 1])
        XCTAssertFalse(set[contains: 2])
        set[contains: 2] = true
        XCTAssertEqual(set, [1, 2])
        set[contains: 2] = true
        XCTAssertEqual(set, [1, 2], "重复打开不变")
        set[contains: 1] = false
        set[contains: 3] = false
        XCTAssertEqual(set, [2], "关掉不在里面的不变")
    }

    func testSetContainsThroughBindingWritesBackWholeSet() {
        let source = Box<Set<String>>([])
        let toggle = source.binding[contains: "mac"]
        XCTAssertFalse(toggle.wrappedValue)
        toggle.wrappedValue = true
        XCTAssertEqual(source.value, ["mac"])
        toggle.wrappedValue = false
        XCTAssertEqual(source.value, [])
    }
}
