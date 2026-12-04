import XCTest
import AppKit
import Carbon.HIToolbox
@testable import uTerm

/// ⌘W 关远程标签前的探测提前到按下 ⌘ 时：终端没变就复用，变了（键入、来了输出、换了连接）重新探。
@MainActor
final class TerminalActivityPrefetchTests: XCTestCase {

    private typealias Stamp = TerminalActivityPrefetch.Stamp

    // MARK: 缓存规则

    func test_activity_reuses_prefetched_result_for_same_stamp() async {
        let prefetch = TerminalActivityPrefetch()
        var probes = 0
        let stamp = Stamp(writes: 3, outputBytes: 100, connection: 1)
        prefetch.prefetch(stamp) { probes += 1; return .running("vim") }
        let activity = await prefetch.activity(stamp) { probes += 1; return .idle }
        XCTAssertEqual(activity, .running("vim"))
        XCTAssertEqual(probes, 1)
    }

    func test_activity_probes_again_when_terminal_changed() async {
        let prefetch = TerminalActivityPrefetch()
        var probes = 0
        prefetch.prefetch(Stamp(writes: 3, outputBytes: 100, connection: 1)) { probes += 1; return .idle }
        await Task.yield()
        let typed = await prefetch.activity(Stamp(writes: 4, outputBytes: 100, connection: 1)) {
            probes += 1
            return .running("make")
        }
        XCTAssertEqual(typed, .running("make"))
        let printed = await prefetch.activity(Stamp(writes: 4, outputBytes: 180, connection: 1)) {
            probes += 1
            return .idle
        }
        XCTAssertEqual(printed, .idle)
        let reconnected = await prefetch.activity(Stamp(writes: 4, outputBytes: 180, connection: 2)) {
            probes += 1
            return .unknown
        }
        XCTAssertEqual(reconnected, .unknown)
        XCTAssertEqual(probes, 4, "预探一次，之后每变一样重探一次")
    }

    /// 还在路上的那一趟不叠第二趟；⌘W 来了就等它。
    func test_prefetch_while_probing_does_not_stack_and_close_waits_for_it() async {
        let prefetch = TerminalActivityPrefetch()
        let (gate, open) = AsyncStream<Void>.makeStream()
        var probes = 0
        let stamp = Stamp(writes: 1, outputBytes: 10, connection: 1)
        prefetch.prefetch(stamp) {
            probes += 1
            for await _ in gate { break }
            return .running("top")
        }
        prefetch.prefetch(Stamp(writes: 1, outputBytes: 20, connection: 1)) { probes += 1; return .idle }
        let closing = Task { await prefetch.activity(stamp) { probes += 1; return .idle } }
        await Task.yield()
        open.yield()
        let activity = await closing.value
        XCTAssertEqual(activity, .running("top"))
        XCTAssertEqual(probes, 1)
    }

    // MARK: 会话

    func test_session_close_uses_prefetched_probe() async {
        let (session, backend) = await connectedSession()
        await backend.setForegroundActivity(.idle)
        session.prefetchForegroundActivity()
        let activity = await session.foregroundActivity()
        XCTAssertEqual(activity, .idle)
        let calls = await backend.foregroundActivityCalls
        XCTAssertEqual(calls, 1, "按 ⌘ 时探过、终端没变：⌘W 不再问远端")
        session.dispose()
    }

    func test_session_reprobes_after_typing() async {
        let (session, backend) = await connectedSession()
        await backend.setForegroundActivity(.idle)
        session.prefetchForegroundActivity()
        _ = await session.foregroundActivity()
        session.sendHostBytes(Data("sleep 100\r".utf8))
        await backend.setForegroundActivity(.running("sleep"))
        let activity = await session.foregroundActivity()
        XCTAssertEqual(activity, .running("sleep"))
        let calls = await backend.foregroundActivityCalls
        XCTAssertEqual(calls, 2)
        session.dispose()
    }

    func test_session_reprobes_after_output() async {
        let (session, backend) = await connectedSession()
        await backend.setForegroundActivity(.running("sleep"))
        session.prefetchForegroundActivity()
        _ = await session.foregroundActivity()
        session.feedOutput(text: "$ ")
        await backend.setForegroundActivity(.idle)
        let activity = await session.foregroundActivity()
        XCTAssertEqual(activity, .idle, "程序退出、shell 打印了提示符：不能还用「在跑」的旧结果")
        let calls = await backend.foregroundActivityCalls
        XCTAssertEqual(calls, 2)
        session.dispose()
    }

    func test_disconnected_session_is_idle_without_prefetch() async {
        let session = TerminalSession()
        session.prefetchForegroundActivity()
        let activity = await session.foregroundActivity()
        XCTAssertEqual(activity, .idle)
    }

    // MARK: ⌘ 按下

    func test_command_key_down_in_focused_terminal_prefetches() async {
        let (session, backend) = await connectedSession()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = session.ghostty.view
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        window.contentView?.addSubview(view)
        window.makeFirstResponder(view)
        defer {
            session.dispose()
            window.orderOut(nil)
        }

        view.flagsChanged(with: flagsEvent(keyCode: kVK_Shift, flags: .shift, window: window))
        view.flagsChanged(with: flagsEvent(keyCode: kVK_Command, flags: [], window: window))
        try? await Task.sleep(for: .milliseconds(50))
        var calls = await backend.foregroundActivityCalls
        XCTAssertEqual(calls, 0, "别的修饰键、⌘ 抬起都不探")

        view.flagsChanged(with: flagsEvent(keyCode: kVK_Command, flags: .command, window: window))
        let deadline = Date().addingTimeInterval(2)
        while calls == 0, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
            calls = await backend.foregroundActivityCalls
        }
        XCTAssertEqual(calls, 1)
        _ = await session.foregroundActivity()
        calls = await backend.foregroundActivityCalls
        XCTAssertEqual(calls, 1)
    }

    // MARK: 夹具

    private func connectedSession() async -> (TerminalSession, MockBackend) {
        let session = TerminalSession()
        let backend = MockBackend()
        session.attentionSink = { _ in }
        await session.connect(using: backend)
        XCTAssertEqual(session.connectionState, .connected)
        return (session, backend)
    }

    private func flagsEvent(keyCode: Int, flags: NSEvent.ModifierFlags, window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: window.windowNumber, context: nil, characters: "",
                         charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(keyCode))!
    }
}
