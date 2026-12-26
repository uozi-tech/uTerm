import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@preconcurrency import Network
@testable import uTerm

/// Mac 控 Mac 的屏幕标签：本机键鼠 → 远程输入的换算、本机剪贴板 → 粘贴内容，以及画布对着真实的
/// `RemoteHostServer`（合成采集 + 记录注入）端到端发出的输入。
@MainActor
final class RemoteMacDesktopTests: XCTestCase {

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    // MARK: - 换算

    func test_modifier_flags_map_to_remote_modifiers() {
        XCTAssertEqual(RemoteDesktopEventMapper.modifiers([.command, .shift]), [.command, .shift])
        XCTAssertEqual(RemoteDesktopEventMapper.modifiers([.option, .control, .capsLock, .function]),
                       [.option, .control, .capsLock, .function])
        XCTAssertEqual(RemoteDesktopEventMapper.modifiers([.numericPad]), [], "小键盘位不是修饰键")
    }

    func test_scroll_passes_precise_deltas_and_preserves_discrete_wheel_lines_and_timestamps() {
        XCTAssertEqual(RemoteDesktopEventMapper.scroll(dx: 1.5, dy: -12, precise: true, phase: .changed,
                                                       momentumPhase: [], timestampNanos: 42_000_000),
                       .scroll(dx: 1.5, dy: -12, phase: .changed, precise: true, timestampNanos: 42_000_000))
        XCTAssertEqual(RemoteDesktopEventMapper.scroll(dx: 0, dy: -0.1, precise: false, phase: [],
                                                       momentumPhase: [], timestampNanos: 88_000_000),
                       .scroll(dx: 0, dy: -0.1, phase: .none, precise: false, timestampNanos: 88_000_000),
                       "离散滚轮保留原生定点行数与时间戳，交给被控端按线单位合成")
        XCTAssertNil(RemoteDesktopEventMapper.scroll(dx: 0, dy: 0, precise: true, phase: .mayBegin, momentumPhase: []),
                     "手指刚碰到触控板不发")

        // 独立远程窗口代理（WindowProxy → Hub）同样必须透传 `precise` 与 `timestampNanos`，不能把离散行数当成像素吞掉。
        let proxyWheel = WindowProxyWire.InputEvent.scroll(
            dx: 0, dy: -0.1, precise: false, phaseRaw: 0, momentumRaw: 0, timestampNanos: 99_000_000)
        XCTAssertEqual(RemoteWindowProxyHub.toDesktopInput(proxyWheel),
                       .scroll(dx: 0, dy: -0.1, phase: .none, precise: false, timestampNanos: 99_000_000))
    }

    func test_scroll_phases_follow_gesture_then_momentum() {
        func phase(_ p: NSEvent.Phase, _ m: NSEvent.Phase) -> RemoteScrollPhase? {
            RemoteDesktopEventMapper.scrollPhase(phase: p, momentumPhase: m)
        }
        XCTAssertEqual(phase(.began, []), .began)
        XCTAssertEqual(phase(.changed, []), .changed)
        XCTAssertEqual(phase(.ended, []), .ended)
        XCTAssertEqual(phase(.cancelled, []), .ended)
        XCTAssertEqual(phase([], .began), .momentumBegan)
        XCTAssertEqual(phase([], .changed), .momentum)
        XCTAssertEqual(phase([], .ended), .momentumEnded)
        XCTAssertEqual(phase([], []), RemoteScrollPhase.none)
    }

    func test_flags_changed_becomes_modifier_key_down_and_up() {
        XCTAssertEqual(RemoteDesktopEventMapper.modifierKey(code: 0x38, flags: [.shift]),
                       [.key(code: 0x38, down: true, modifiers: [.shift])])
        XCTAssertEqual(RemoteDesktopEventMapper.modifierKey(code: 0x38, flags: []),
                       [.key(code: 0x38, down: false, modifiers: [])])
        XCTAssertEqual(RemoteDesktopEventMapper.modifierKey(code: 0x36, flags: [.command]),
                       [.key(code: 0x36, down: true, modifiers: [.command])], "右 ⌘")
        XCTAssertEqual(RemoteDesktopEventMapper.modifierKey(code: 0x39, flags: [.capsLock]),
                       [.key(code: 0x39, down: true, modifiers: [.capsLock]),
                        .key(code: 0x39, down: false, modifiers: [.capsLock])], "大写锁定每次完整按一下")
        XCTAssertEqual(RemoteDesktopEventMapper.modifierKey(code: 0x00, flags: [.shift]), [], "不是修饰键")
    }

    func test_only_plain_command_v_is_taken_over_as_paste() {
        XCTAssertTrue(RemoteDesktopEventMapper.isPasteShortcut(code: 0x09, flags: [.command]))
        XCTAssertTrue(RemoteDesktopEventMapper.isPasteShortcut(code: 0x09, flags: [.command, .capsLock]))
        XCTAssertFalse(RemoteDesktopEventMapper.isPasteShortcut(code: 0x09, flags: [.command, .shift, .option]),
                       "⌥⇧⌘V（粘贴并匹配样式）照常发过去")
        XCTAssertFalse(RemoteDesktopEventMapper.isPasteShortcut(code: 0x08, flags: [.command]))
        XCTAssertFalse(RemoteDesktopEventMapper.isPasteShortcut(code: 0x09, flags: []))
    }

    func test_pointer_on_letterbox_sticks_to_the_nearest_display_edge() {
        // 2:1 的屏幕放进 1000×600：上下各留 50 点黑边。
        let viewport = RemoteDesktopViewport(contentSize: CGSize(width: 2000, height: 1000),
                                             viewSize: CGSize(width: 1000, height: 600))
        let center = RemoteDesktopEventMapper.normalized(CGPoint(x: 500, y: 300), in: viewport)
        XCTAssertEqual(center.x, 0.5, accuracy: 0.0001)
        XCTAssertEqual(center.y, 0.5, accuracy: 0.0001)
        let top = RemoteDesktopEventMapper.normalized(CGPoint(x: 250, y: 10), in: viewport)
        XCTAssertEqual(top.x, 0.25, accuracy: 0.0001)
        XCTAssertEqual(top.y, 0)
        XCTAssertFalse(RemoteDesktopEventMapper.isOnDisplay(CGPoint(x: 250, y: 10), in: viewport))
        XCTAssertTrue(RemoteDesktopEventMapper.isOnDisplay(CGPoint(x: 250, y: 60), in: viewport))
    }

    func test_window_is_resized_so_the_picture_has_no_letterbox() {
        // 窗口 1280×840，顶栏 38：画布 1280×802。那台是 16:9 → 画布要 1280×720，窗口高 758，上沿不动。
        let window = CGRect(x: 100, y: 100, width: 1280, height: 840)
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 945)
        let fitted = RemoteDesktopCanvasNSView.fittedFrame(window: window, canvas: CGSize(width: 1280, height: 802),
                                                           display: CGSize(width: 1920, height: 1080), visible: visible)
        XCTAssertEqual(fitted, CGRect(x: 100, y: 182, width: 1280, height: 758))
        // 竖屏的那台：按可见区高度封顶，宽度等比缩。
        let tall = RemoteDesktopCanvasNSView.fittedFrame(window: window, canvas: CGSize(width: 1280, height: 802),
                                                         display: CGSize(width: 1080, height: 1920), visible: visible)
        XCTAssertEqual(tall.maxY, window.maxY, "上沿不动")
        XCTAssertEqual(tall.minY, visible.minY)
        XCTAssertEqual(tall.height - 38, (tall.width * 1920 / 1080).rounded(), accuracy: 1)
    }

    func test_window_turns_with_the_screen_and_keeps_its_long_side() {
        // 竖着的 iOS 虚拟机（744×1133 点）：窗口 657×1038，顶栏 38，画布 657×1000。转成横屏后窗口跟着横过来，
        // 画布 1000×657，长边还是 1000；只按宽度对的话会缩成 657×431。
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 1100)
        let portrait = CGRect(x: 100, y: 50, width: 657, height: 1038)
        let turned = RemoteDesktopCanvasNSView.fittedFrame(window: portrait, canvas: CGSize(width: 657, height: 1000),
                                                           display: CGSize(width: 1133, height: 744), visible: visible,
                                                           turned: true)
        XCTAssertEqual(turned, CGRect(x: 100, y: 50 + 1038 - 695, width: 1000, height: 657 + 38))
        // 再转回竖屏：回到原来的大小。
        let back = RemoteDesktopCanvasNSView.fittedFrame(window: turned, canvas: CGSize(width: 1000, height: 657),
                                                         display: CGSize(width: 744, height: 1133), visible: visible,
                                                         turned: true)
        XCTAssertEqual(back.width, 657)
        XCTAssertEqual(back.height, 1038, accuracy: 1, "高度按比例取整，来回差不出一个点")
        XCTAssertEqual(back.maxY, turned.maxY, "上沿不动")

        // 贴着屏幕右边的窗口横过来会伸出去：往左挪回可见区里；比可见区还宽就缩到可见区。
        let atEdge = CGRect(x: 800, y: 50, width: 657, height: 1038)
        let moved = RemoteDesktopCanvasNSView.fittedFrame(window: atEdge, canvas: CGSize(width: 657, height: 1000),
                                                          display: CGSize(width: 1133, height: 744), visible: visible,
                                                          turned: true)
        XCTAssertEqual(moved.maxX, visible.maxX)
        XCTAssertEqual(moved.width, 1000)
        let small = CGRect(x: 0, y: 0, width: 900, height: 1100)
        let capped = RemoteDesktopCanvasNSView.fittedFrame(window: portrait, canvas: CGSize(width: 657, height: 1000),
                                                           display: CGSize(width: 1133, height: 744), visible: small,
                                                           turned: true)
        XCTAssertEqual(capped.width, 900)
        XCTAssertEqual(capped.minX, 0)

        XCTAssertTrue(RemoteDesktopCanvasNSView.isPortrait(CGSize(width: 744, height: 1133)))
        XCTAssertFalse(RemoteDesktopCanvasNSView.isPortrait(CGSize(width: 1133, height: 744)))
        // 没转向（同是横屏换了分辨率）：照旧只按宽度对。
        let same = RemoteDesktopCanvasNSView.fittedFrame(window: turned, canvas: CGSize(width: 1000, height: 657),
                                                         display: CGSize(width: 1600, height: 900), visible: visible)
        XCTAssertEqual(same.width, turned.width)
    }

    func test_shortcut_capture_only_while_this_window_has_the_keyboard() {
        func should(_ enabled: Bool = true, app: Bool = true, key: Bool = true, focused: Bool = true,
                    control: Bool = true, mouseInside: Bool = true) -> Bool {
            RemoteDesktopKeyboardCapture.shouldCapture(enabled: enabled, appActive: app, windowKey: key,
                                                       canvasFocused: focused, canControl: control,
                                                       mouseInside: mouseInside)
        }
        XCTAssertTrue(should())
        XCTAssertFalse(should(false), "开关关着")
        XCTAssertFalse(should(app: false), "切到别的 app：立刻放开整台机器的键盘")
        XCTAssertFalse(should(key: false), "切到本 app 的别的窗口")
        XCTAssertFalse(should(focused: false), "焦点在输入框（如锁屏密码）上")
        XCTAssertFalse(should(control: false), "只能查看")
        XCTAssertFalse(should(mouseInside: false), "鼠标移出远程画面：立刻把快捷键交回本机")
    }

    /// 「发送系统快捷键」关着时 ⌘Tab 切的是本机 App：进全屏、点 ⌘ 按钮都要说出来，别让人以为是没传过去
    /// （2026-12-20 user 反馈「本机已有的快捷键全被拦截」，实际是这个开关关着、界面上看不出来）。
    func test_notes_say_where_system_shortcuts_go() {
        let local = RemoteDesktopContent.fullScreenNote(shortcutsStayLocal: true)
        let sent = RemoteDesktopContent.fullScreenNote(shortcutsStayLocal: false)
        XCTAssertTrue(local.contains("⌘Tab"), local)
        XCTAssertFalse(sent.contains("⌘Tab"), "照常发过去时不用多说：\(sent)")
        for note in [local, sent] { XCTAssertTrue(note.contains("⌃⌥⌘F"), "两种提示都要说怎么退出：\(note)") }
        XCTAssertNotEqual(RemoteDesktopContent.systemShortcutsNote(sent: true),
                          RemoteDesktopContent.systemShortcutsNote(sent: false))
    }

    /// 逃生热键（⌃⌥⌘F 切换全屏、⌃⌥⌘Esc 紧急释放）永远由本机拦截，绝不发给远端。
    func test_escape_hotkeys_are_always_intercepted_locally() {
        let chord: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
        XCTAssertEqual(RemoteDesktopKeyboardCapture.escapeAction(keyCode: 0x03, flags: chord),
                       .toggleFullScreen, "⌃⌥⌘F 切换/退出独占全屏")
        XCTAssertEqual(RemoteDesktopKeyboardCapture.escapeAction(keyCode: 0x35, flags: chord),
                       .releaseInput, "⌃⌥⌘Esc 紧急释放键盘捕获")
        XCTAssertNil(RemoteDesktopKeyboardCapture.escapeAction(keyCode: 0x03, flags: chord.union(.maskShift)),
                     "带 ⇧ 的组合不算逃生热键")
        XCTAssertNil(RemoteDesktopKeyboardCapture.escapeAction(keyCode: 0x03, flags: [.maskControl, .maskCommand]),
                     "⌃⌘F 留给远端 Mac 自己切换应用全屏")
        XCTAssertNil(RemoteDesktopKeyboardCapture.escapeAction(keyCode: 0x35, flags: [.maskCommand, .maskAlternate]),
                     "⌥⌘Esc 留给远端强制退出面板")
        XCTAssertNil(RemoteDesktopKeyboardCapture.escapeAction(keyCode: 0x35, flags: []),
                     "单独 Esc 正常发给远端")
    }

    /// 截图快捷键留在本机（user 定，2026-11-08）；其它系统快捷键照旧发过去。
    func test_screenshot_shortcuts_stay_local_and_other_shortcuts_are_sent() {
        let cmdShift: CGEventFlags = [.maskCommand, .maskShift]
        for (code, name) in [(0x14, "⌘⇧3"), (0x15, "⌘⇧4"), (0x17, "⌘⇧5"), (0x16, "⌘⇧6")] {
            XCTAssertTrue(RemoteDesktopKeyboardCapture.staysLocal(keyCode: Int64(code), flags: cmdShift), name)
            XCTAssertTrue(RemoteDesktopKeyboardCapture.staysLocal(keyCode: Int64(code), flags: cmdShift.union(.maskControl)),
                          "⌃\(name)：存到剪贴板的变体")
        }
        XCTAssertFalse(RemoteDesktopKeyboardCapture.staysLocal(keyCode: 0x30, flags: .maskCommand), "⌘Tab")
        XCTAssertFalse(RemoteDesktopKeyboardCapture.staysLocal(keyCode: 0x31, flags: .maskCommand), "⌘空格")
        XCTAssertFalse(RemoteDesktopKeyboardCapture.staysLocal(keyCode: 0x0D, flags: .maskCommand), "⌘W")
        XCTAssertFalse(RemoteDesktopKeyboardCapture.staysLocal(keyCode: 0x15, flags: .maskCommand), "⌘4 不带 ⇧")
        XCTAssertFalse(RemoteDesktopKeyboardCapture.staysLocal(keyCode: 0x15, flags: .maskShift), "⇧4 是打字")
    }

    func test_switching_to_another_display_reopens_the_stream_on_it() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        rig.mac.hasSecondDisplay = true
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 1920, maxHeight: 1080)
        defer { session.stop() }
        await session.start()
        let first = try XCTUnwrap(session.info)
        XCTAssertEqual(first.displayID, 7, "不指定就看主显示器")
        XCTAssertEqual(first.displays?.map(\.id), [7, 9])
        XCTAssertEqual(first.displays?.first?.isMain, true)
        await session.switchDisplay(to: 9)
        XCTAssertEqual(session.state, .streaming)
        let second = try XCTUnwrap(session.info)
        XCTAssertEqual(second.displayID, 9)
        XCTAssertEqual(second.displayWidth, 1920)
        XCTAssertEqual(rig.mac.openedDisplays, [7, 9])
        XCTAssertEqual(rig.mac.preparedDisplays, 2, "每次开流前先整理显示器（无显示器换 2 倍）")
        await session.switchDisplay(to: 9)
        XCTAssertEqual(rig.mac.openedDisplays, [7, 9], "已经在看这块就不重开")
    }

    /// 叫醒显示器时它被换了号（无显示器的 Mac：睡着时放掉的虚拟屏醒来才撤，换回新号的占位屏）：
    /// 开流采醒来后的那块，不拿已经撤掉的号去采（2026-11-16 mini：采集报「找不到要采集的显示器」）。
    func test_stream_uses_the_display_that_replaced_the_woken_one() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        rig.mac.displayAfterWake = RemoteDesktopDisplay(id: 8, bounds: CGRect(x: 0, y: 0, width: 1280, height: 828),
                                                        pixelWidth: 2560, pixelHeight: 1656)
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 2560, maxHeight: 1656)
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(session.info?.displayID, 8)
        XCTAssertEqual(session.info?.displayWidth, 1280)
        XCTAssertEqual(rig.mac.openedDisplays, [8])
    }

    /// 无显示器的 Mac：能建虚拟屏就建（按看的设备像素来）；建不了时占位屏有同点数 2 倍模式就换过去。
    /// 接着真显示器、不止一块屏时不动。
    func test_headless_placeholder_becomes_hidpi() {
        typealias Display = RemoteHeadlessDisplay
        typealias Mode = RemoteHeadlessDisplay.Mode
        let oneX = Mode(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080)
        let twoX = Mode(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160)
        let modes = [Mode(width: 1440, height: 900, pixelWidth: 2880, pixelHeight: 1800), oneX,
                     Mode(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, usable: false), twoX]
        func plan(vendor: UInt32 = Display.placeholderVendor, model: UInt32 = Display.placeholderModel,
                  builtin: Bool = false, online: Int = 1, current: Mode = oneX, available: [Mode],
                  virtual: Bool = true) -> Display.Plan {
            Display.plan(vendor: vendor, model: model, builtin: builtin, onlineDisplays: online, current: current,
                         available: available, canCreateVirtual: virtual)
        }
        XCTAssertEqual(plan(available: [oneX]), .createVirtual, "真实的占位屏（unkn/virt）：建虚拟屏")
        XCTAssertEqual(plan(available: modes), .createVirtual, "带 2 倍模式也建：占位屏的 2 倍只有 16:9 一种")
        XCTAssertEqual(plan(available: modes, virtual: false), .switchMode(3), "建不了虚拟屏时换占位屏的 2 倍模式")
        XCTAssertEqual(plan(available: [oneX], virtual: false), .none)
        XCTAssertEqual(plan(current: twoX, available: modes, virtual: false), .none, "已经是 2 倍")
        XCTAssertEqual(plan(vendor: Display.screenSharingVendor, model: Display.screenSharingModel, available: modes),
                       .none, "「屏幕共享」的独占虚拟屏不是占位屏，不碰")
        XCTAssertEqual(plan(vendor: 0x10AC, available: [oneX]), .none, "真显示器")
        XCTAssertEqual(plan(online: 2, available: [oneX]), .none, "不止一块屏")
        XCTAssertEqual(plan(builtin: true, available: [oneX]), .none, "内建屏")
        XCTAssertEqual(plan(vendor: Display.virtualVendor, model: Display.virtualModel, available: [oneX]), .adoptOrphan,
                       "上一个远控进程留下的虚拟屏：接着用，不另建一块")
        XCTAssertEqual(plan(vendor: Display.virtualVendor, model: Display.virtualModel, online: 2, available: [oneX]),
                       .none, "不止一块屏时不碰")

        let ours: CGDirectDisplayID = 7
        XCTAssertFalse(Display.realDisplayAppeared(ours: ours, online: [(ours, 0x7554, 1)]), "只有虚拟屏")
        XCTAssertFalse(Display.realDisplayAppeared(
            ours: ours, online: [(9, Display.screenSharingVendor, Display.screenSharingModel)]),
                       "「屏幕共享」的独占屏走了会把虚拟屏接回来，不拆")
        XCTAssertTrue(Display.realDisplayAppeared(ours: ours, online: [(ours, 0x7554, 1), (3, 0x10AC, 0xA0C5)]),
                      "接上真显示器：拆掉虚拟屏")
        XCTAssertFalse(Display.realDisplayAppeared(ours: ours, online: [(ours, 0x7554, 1), (16, 0x7554, 1)]),
                       "上一个远控进程留下的虚拟屏不是真显示器，不拆自己这块")
    }

    /// 建好的虚拟屏系统可能默认挑同像素的 1 倍模式（2026-11-16 mini：要 1280×828 点给了 2560×1656 点的 1 倍）：
    /// 找出要切到的 2 倍模式；已经是它、或者没有能用的就不切。
    func test_virtual_display_switches_to_its_hidpi_mode() {
        typealias Display = RemoteHeadlessDisplay
        typealias Mode = RemoteHeadlessDisplay.Mode
        let size = RemoteHeadlessDisplay.VirtualSize(width: 1280, height: 828)
        let oneX = Mode(width: 2560, height: 1656, pixelWidth: 2560, pixelHeight: 1656)
        let twoX = Mode(width: 1280, height: 828, pixelWidth: 2560, pixelHeight: 1656)
        // 实测的模式表（节选）：同点数的 1 倍、不可用的 2 倍、缩放模式都在里面。
        let modes = [Mode(width: 800, height: 518, pixelWidth: 800, pixelHeight: 518),
                     Mode(width: 1280, height: 828, pixelWidth: 1280, pixelHeight: 828),
                     Mode(width: 1280, height: 828, pixelWidth: 2560, pixelHeight: 1656, usable: false),
                     twoX, oneX,
                     Mode(width: 640, height: 414, pixelWidth: 1280, pixelHeight: 828, usable: false)]
        XCTAssertEqual(Display.hiDPIMode(for: size, current: oneX, available: modes), 3)
        XCTAssertNil(Display.hiDPIMode(for: size, current: twoX, available: modes), "已经是 2 倍")
        XCTAssertNil(Display.hiDPIMode(for: size, current: oneX, available: [oneX]), "没有 2 倍模式：不切")

        // 高刷会话（全屏无头虚拟屏与窗口模式扩展虚拟屏共用）：同时存在 60Hz 与 120Hz 2 倍模式时优先切 120Hz。
        let twoX60 = Mode(width: 1280, height: 828, pixelWidth: 2560, pixelHeight: 1656, refreshRate: 60)
        let twoX120 = Mode(width: 1280, height: 828, pixelWidth: 2560, pixelHeight: 1656, refreshRate: 120)
        XCTAssertEqual(Display.hiDPIMode(for: size, preferredRefreshRate: 120, current: twoX60,
                                         available: [oneX, twoX60, twoX120]), 2)
        XCTAssertNil(Display.hiDPIMode(for: size, preferredRefreshRate: 120, current: twoX120,
                                       available: [oneX, twoX60, twoX120]), "已经是 120Hz 2 倍")
        let state60 = Display.VirtualState(size: size, maxPixelWidth: 5120, maxPixelHeight: 2880, refreshRate: 60)
        XCTAssertEqual(Display.change(from: state60, to: size, refreshRate: 120), .switchMode, "刷新率升级：原地换模式")
    }

    /// 报了像素倍数的主控端：虚拟屏的点数就是那台设备自己的点数，太小的等比放大到 1280×800 的下限。
    func test_virtual_display_matches_the_viewer_points() {
        typealias Display = RemoteHeadlessDisplay
        typealias Size = RemoteHeadlessDisplay.VirtualSize
        // 和自己的屏幕一样大：视网膜 MacBook、5K、普通 1 倍外接屏、iPad 13。
        XCTAssertEqual(Display.virtualSize(viewerPixels: (3024, 1964), pointScale: 2), Size(width: 1512, height: 982))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (5120, 2880), pointScale: 2), Size(width: 2560, height: 1440))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (2560, 1440), pointScale: 1), Size(width: 2560, height: 1440))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (1920, 1080), pointScale: 1), Size(width: 1920, height: 1080))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (2916, 2064), pointScale: 2), Size(width: 1458, height: 1032))
        // 太小的放大到下限，宽高比照旧：Duo 内屏的画布（原先 1920×1241）、iPhone 横屏的画布（原先 2728×1080）。
        XCTAssertEqual(Display.virtualSize(viewerPixels: (2176, 1407), pointScale: 2), Size(width: 1280, height: 828))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (3046, 1206), pointScale: 3), Size(width: 2021, height: 800))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (1206, 3046), pointScale: 3), Size(width: 2021, height: 800), "与方向无关")
        // 倍数不像话的夹在 1–4；上限照旧。
        XCTAssertEqual(Display.virtualSize(viewerPixels: (2560, 1440), pointScale: 0), Size(width: 2560, height: 1440))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (2560, 1600), pointScale: .nan), Size(width: 1280, height: 800))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (16000, 9000), pointScale: 2), Size(width: 3840, height: 2160))
        // 常见设备互相换着看只换模式：都在建屏时的像素上限之内。
        let duo = Display.virtualSize(viewerPixels: (2176, 1407), pointScale: 2)
        let limit = Display.maxPixels(for: duo)
        let state = Display.VirtualState(size: duo, maxPixelWidth: limit.width, maxPixelHeight: limit.height)
        for other in [((3046, 1206), 3.0), ((2916, 2064), 2.0), ((3024, 1964), 2.0), ((5120, 2880), 2.0), ((2560, 1440), 1.0)] {
            XCTAssertEqual(Display.change(from: state, to: Display.virtualSize(viewerPixels: other.0, pointScale: other.1)),
                           .switchMode, "\(other)")
        }
    }

    /// 原生 HiDPI 界面文字缩放（125% / 150%）：按倍率缩小虚拟屏逻辑点数（2× 渲染不变），并允许下探到 1024×640。
    func test_virtual_display_text_scale_enlarges_hidpi_ui_without_changing_default() {
        typealias Display = RemoteHeadlessDisplay
        typealias Size = RemoteHeadlessDisplay.VirtualSize
        XCTAssertEqual(Display.virtualSize(viewerPixels: (5120, 2880), pointScale: 2, textScale: 1.0), Size(width: 2560, height: 1440))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (5120, 2880), pointScale: 2, textScale: 1.25), Size(width: 2048, height: 1152))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (5120, 2880), pointScale: 2, textScale: 1.5), Size(width: 1707, height: 960))
        // Duo 画布（2670×1876 @ pointScale 2）：100% 保持 1335×938，125% -> 1068×750，150% 触及 1024 下限 -> 1024×719。
        XCTAssertEqual(Display.virtualSize(viewerPixels: (2670, 1876), pointScale: 2, textScale: 1.0), Size(width: 1335, height: 938))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (2670, 1876), pointScale: 2, textScale: 1.25), Size(width: 1068, height: 750))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (2670, 1876), pointScale: 2, textScale: 1.5), Size(width: 1024, height: 719))
        // 1.0 / nil 必须与既有规则逐像素一致。
        XCTAssertEqual(Display.virtualSize(viewerPixels: (3046, 1206), pointScale: 3, textScale: nil), Size(width: 2021, height: 800))
        XCTAssertEqual(Display.virtualSize(viewerPixels: (3046, 1206), pointScale: 3, textScale: 1.0), Size(width: 2021, height: 800))
    }

    /// Mac 主控端报的像素倍数取像素最多的那块屏的。
    func test_mac_viewer_reports_the_scale_of_its_largest_screen() {
        let retina = RemoteDesktopWindowModel.requestedPixels(screens: [(CGSize(width: 1512, height: 982), 2)])
        XCTAssertTrue(retina == (3024, 1964, 2))
        let external = RemoteDesktopWindowModel.requestedPixels(
            screens: [(CGSize(width: 1512, height: 982), 2), (CGSize(width: 3840, height: 2160), 1)])
        XCTAssertTrue(external == (3840, 2160, 1))
        let builtInLargest = RemoteDesktopWindowModel.requestedPixels(
            screens: [(CGSize(width: 1920, height: 1080), 1), (CGSize(width: 1512, height: 982), 2)])
        XCTAssertTrue(builtInLargest == (3024, 1964, 2))
    }

    /// 老的主控端不报像素倍数，规则照旧：
    /// 虚拟屏按看的设备的宽高比来（长边做宽），点数是像素的一半；不到 1920×1080 点的整体等比放大到下限。
    /// 换一台设备来看：没超过建屏时的像素上限就只换模式，超了才重建。
    func test_virtual_display_follows_viewer_pixels() {
        typealias Display = RemoteHeadlessDisplay
        typealias Size = RemoteHeadlessDisplay.VirtualSize
        XCTAssertEqual(Display.virtualSize(viewerPixels: (5120, 2880)), Size(width: 2560, height: 1440), "够大：像素正好等于要的")
        XCTAssertEqual(Display.virtualSize(viewerPixels: (3840, 2160)), Size(width: 1920, height: 1080), "正好是下限")
        XCTAssertEqual(Display.virtualSize(viewerPixels: (3024, 1964)), Size(width: 1920, height: 1247),
                       "MacBook Pro 14：宽不到下限，等比放大")
        XCTAssertEqual(Display.virtualSize(viewerPixels: (2868, 1320)), Size(width: 2347, height: 1080),
                       "iPhone 横屏：短边抬到 1080，长边跟着放大，不拉变形")
        XCTAssertEqual(Display.virtualSize(viewerPixels: (1320, 2868)), Size(width: 2347, height: 1080), "与方向无关")
        XCTAssertEqual(Display.virtualSize(viewerPixels: (2752, 2064)), Size(width: 1920, height: 1440), "iPad 13（4:3）")
        XCTAssertEqual(Display.virtualSize(viewerPixels: nil), Size(width: 1920, height: 1080), "老客户端：与占位屏同大")
        XCTAssertEqual(Display.virtualSize(viewerPixels: (16000, 9000)), Size(width: 3840, height: 2160), "上限")
        for viewer in [(3024, 1964), (2868, 1320), (2752, 2064), (1920, 1080), (6000, 1000)] {
            let size = Display.virtualSize(viewerPixels: viewer)
            XCTAssertGreaterThanOrEqual(size.width, 1920, "\(viewer)")
            XCTAssertGreaterThanOrEqual(size.height, 1080, "\(viewer)")
        }

        let mbp = Display.virtualSize(viewerPixels: (3024, 1964))
        let limit = Display.maxPixels(for: mbp)
        XCTAssertEqual(limit.width, 5120, "上限至少 5120×2880：之后换别的常见设备只换模式")
        XCTAssertEqual(limit.height, 2880)
        let state = Display.VirtualState(size: mbp, maxPixelWidth: limit.width, maxPixelHeight: limit.height)
        XCTAssertEqual(Display.change(from: state, to: mbp), .keep)
        for other in [(2868, 1320), (2752, 2064), (3456, 2234), (5120, 2880)] {
            XCTAssertEqual(Display.change(from: state, to: Display.virtualSize(viewerPixels: other)), .switchMode,
                           "\(other)")
        }
        XCTAssertEqual(Display.change(from: state, to: Size(width: 3008, height: 1692)), .rebuild, "6K 超了上限")
        let big = Display.maxPixels(for: Size(width: 3008, height: 1692))
        XCTAssertEqual(big.width, 6016, "要的比 5120×2880 大就按要的")
        XCTAssertEqual(big.height, 3384)
    }

    /// 开流前把看的设备要的像素交给「整理显示器」；有人开始看、看完了都通知（虚拟屏据此留着或过一会儿拆）。
    func test_prepare_displays_gets_viewer_pixels_and_viewer_presence() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 3024, maxHeight: 1964, pointScale: 2)
        await session.start()
        XCTAssertEqual(rig.mac.preparedViewerPixels.map { [$0.width, $0.height] }, [[3024, 1964]])
        XCTAssertEqual(rig.mac.preparedPointScales, [2])
        XCTAssertEqual(rig.mac.displayUse, [true])
        session.stop()
        let released = await waitUntil { rig.mac.displayUse == [true, false] }
        XCTAssertTrue(released, "\(rig.mac.displayUse)")
    }

    func test_old_mac_without_display_list_and_single_display_get_no_menu_data() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 1920, maxHeight: 1080)
        defer { session.stop() }
        await session.start()
        XCTAssertNil(session.info?.displays, "只有一块（或老 Mac）时不报")
        let main = RemoteDesktopDisplaySummary(id: 1, name: "内建视网膜显示器", width: 1512, height: 982, isMain: true)
        XCTAssertEqual(main.menuTitle, "内建视网膜显示器（主显示器，1512×982）")
        XCTAssertEqual(main.menuDetail, "主显示器 · 1512×982")
        let side = RemoteDesktopDisplaySummary(id: 2, name: "DELL U2725QE", width: 2304, height: 1296, isMain: false)
        XCTAssertEqual(side.menuDetail, "2304×1296")
    }

        private func shape(_ seed: UInt8, hot: Double) -> RemoteDesktopCursorImage {
        let png = image(width: 8 + Int(seed), height: 16, noise: false, type: .png)
        return RemoteDesktopCursorImage(png: png, width: 8 + Double(seed) / 2, height: 8, hotX: hot, hotY: hot)
    }

    func test_cursor_shape_is_sent_only_when_asked_and_only_when_it_changes() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        let arrow = shape(0, hot: 1), beam = shape(4, hot: 3)
        rig.mac.cursorShape = arrow
        let phone = RemoteDesktopSession(client: rig.client, maxWidth: 1920, maxHeight: 1080)
        await phone.start()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(phone.cursorImage, "手机不要形状，Mac 就不发")
        XCTAssertEqual(rig.mac.cursorImageReads, 0)
        phone.stop()

        let mac = RemoteDesktopSession(client: rig.client, maxWidth: 1920, maxHeight: 1080, cursorImages: true)
        defer { mac.stop() }
        await mac.start()
        let first = await waitUntil { mac.cursorImage == arrow }
        XCTAssertTrue(first, "开流就发一次当前形状")
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(rig.mac.cursorImageReads, 1, "形状没变就不再取图、不再发")
        rig.mac.cursorShape = beam
        let changed = await waitUntil { mac.cursorImage == beam }
        XCTAssertTrue(changed)
        XCTAssertEqual(rig.mac.cursorImageReads, 2)
    }

    func test_cursor_image_becomes_a_local_cursor_with_its_size_and_hotspot() throws {
        let image = shape(4, hot: 3)
        let cursor = try XCTUnwrap(RemoteDesktopCanvasNSView.cursor(from: image))
        XCTAssertEqual(cursor.image.size, NSSize(width: 10, height: 8), "按点算，不按像素")
        XCTAssertEqual(cursor.hotSpot, NSPoint(x: 3, y: 3))
        XCTAssertNil(RemoteDesktopCanvasNSView.cursor(from: RemoteDesktopCursorImage(png: Data([1, 2]), width: 8, height: 8,
                                                                                     hotX: 0, hotY: 0)))
    }

    func test_system_cursor_sampler_produces_a_decodable_image() throws {
        guard let signature = RemoteSystemCursor.signature(), let image = RemoteSystemCursor.image() else {
            throw XCTSkip("这个进程拿不到系统光标")
        }
        XCTAssertEqual(signature, RemoteSystemCursor.signature(), "光标没变，指纹稳定")
        XCTAssertGreaterThan(image.width, 0)
        XCTAssertNotNil(NSImage(data: image.png))
        XCTAssertTrue(image.png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

        // MARK: - 本机剪贴板

    private func image(width: Int, height: Int, noise: Bool, type: UTType) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        if noise {
            var generator = SystemRandomNumberGenerator()
            let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
            for i in 0..<(context.bytesPerRow * height) { pixels[i] = UInt8.random(in: 0...255, using: &generator) }
        } else {
            context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    func test_png_and_jpeg_pass_through_and_tiff_is_reencoded() async throws {
        let png = image(width: 40, height: 30, noise: false, type: .png)
        let pastedPNG = try await RemoteDesktopPasteEncoding.image(data: png)
        XCTAssertEqual(pastedPNG, .png(png), "截图原样发，字保持锐利")
        let jpeg = image(width: 40, height: 30, noise: false, type: .jpeg)
        let pastedJPEG = try await RemoteDesktopPasteEncoding.image(data: jpeg)
        XCTAssertEqual(pastedJPEG, .jpeg(jpeg))
        let tiff = image(width: 40, height: 30, noise: false, type: .tiff)
        guard case .png(let reencoded) = try await RemoteDesktopPasteEncoding.image(data: tiff) else {
            return XCTFail("TIFF 应转成 PNG（不少 app 读不了剪贴板里的 TIFF 以外格式时也认 PNG）")
        }
        XCTAssertTrue(reencoded.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

    func test_oversized_image_is_compressed_under_the_limit() async throws {
        let png = image(width: 800, height: 800, noise: true, type: .png)
        let limit = 60_000
        XCTAssertGreaterThan(png.count, limit)
        guard case .jpeg(let jpeg) = try await RemoteDesktopPasteEncoding.image(data: png, limit: limit) else {
            return XCTFail("太大的图应转 JPEG")
        }
        XCTAssertLessThanOrEqual(jpeg.count, limit)
    }

    func test_reading_the_pasteboard_prefers_images_skips_files_and_returns_nil_when_empty() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let empty = try await RemoteDesktopMacPasteSource.read(board)
        XCTAssertNil(empty)

        board.clearContents()
        board.setString("拷贝的字", forType: .string)
        let text = try await RemoteDesktopMacPasteSource.read(board)
        XCTAssertEqual(text, .text("拷贝的字"))

        let png = image(width: 8, height: 8, noise: false, type: .png)
        board.clearContents()
        board.setData(png, forType: .png)
        let pasted = try await RemoteDesktopMacPasteSource.read(board)
        XCTAssertEqual(pasted, .png(png))

        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/tmp/a.txt") as NSURL])
        let file = try await RemoteDesktopMacPasteSource.read(board)
        XCTAssertNil(file, "拷贝的是文件：⌘V 照常发过去，不接管")
    }

    func test_text_copied_on_the_remote_mac_lands_in_the_local_pasteboard() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let note = RemoteDesktopMacPasteSource.receive(.text("远端拷贝"), into: board)
        XCTAssertEqual(board.string(forType: .string), "远端拷贝")
        XCTAssertFalse(note.isEmpty)
        let previous = board.changeCount
        RemoteDesktopMacPasteSource.receive(.tooLarge(bytes: 5_000_000), into: board)
        XCTAssertEqual(board.changeCount, previous, "太大没传过来时不动本机剪贴板")
    }

    // MARK: - 窗口里的屏幕标签 + 画布（对着真实服务端）

    private struct Rig {
        let server: RemoteHostServer
        let mac: FakeDesktopMac
        let client: RemoteMacClient
        let endpoint: NWEndpoint
        let identity: RemoteIdentityStore
    }

    private func makeRig() async throws -> Rig {
        let mac = FakeDesktopMac()
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "远程 Mac", localID: UUID(), advertises: false,
                                      localFeatures: RemoteConstants.localFeatures, desktopEnvironment: mac.environment())
        server.start()
        addTeardownBlock { @MainActor in server.stop() }
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "这台 Mac",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date(),
                                    platform: RemoteDevicePlatform.mac.rawValue))
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: try XCTUnwrap(server.port)))
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        let client = RemoteMacClient(macName: "远程 Mac", endpoint: endpoint, identity: identity)
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        return Rig(server: server, mac: mac, client: client, endpoint: endpoint, identity: identity)
    }

    /// 看过屏幕的设备再连上来：按它上次要的尺寸先把显示器准备好，准备完没人开流就照常排上拆屏。
    /// 头一次连（没看过）和正有人在看时都不动。
    func test_reconnecting_viewer_prewarms_the_display_at_its_last_size() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        XCTAssertTrue(rig.mac.prewarmedViewerPixels.isEmpty, "没看过屏幕，不知道要多大")
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 2560, maxHeight: 1656)
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        session.stop()
        _ = await waitUntil { rig.mac.displayUse.last == false }
        rig.client.disconnect()
        _ = await waitUntil { rig.client.state != .connected }
        let usesBefore = rig.mac.displayUse.count
        await rig.client.connect()
        XCTAssertEqual(rig.client.state, .connected)
        let prewarmed = await waitUntil { !rig.mac.prewarmedViewerPixels.isEmpty }
        XCTAssertTrue(prewarmed)
        XCTAssertEqual(rig.mac.prewarmedViewerPixels.first?.width, 2560)
        XCTAssertEqual(rig.mac.prewarmedViewerPixels.first?.height, 1656)
        let released = await waitUntil { rig.mac.displayUse.count > usesBefore }
        XCTAssertTrue(released)
        XCTAssertEqual(rig.mac.displayUse.last, false, "预建完没人开流：照常排上拆屏")

        // 正在看的时候又来一条连接（同一台设备换了条路）：不动正在用的屏。
        let watching = RemoteDesktopSession(client: rig.client, maxWidth: 2560, maxHeight: 1656)
        await watching.start()
        defer { watching.stop() }
        let count = rig.mac.prewarmedViewerPixels.count
        let second = RemoteMacClient(macName: "远程 Mac", endpoint: rig.endpoint, identity: rig.identity)
        await second.connect()
        defer { second.disconnect() }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(rig.mac.prewarmedViewerPixels.count, count, "有人在看时不预建")
    }

    /// 只是看一眼系统监控：不为它叫醒显示器、建虚拟屏。之后人点开的那次照常预备。
    func test_quiet_connection_does_not_prewarm_the_display() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 2560, maxHeight: 1656)
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        session.stop()
        _ = await waitUntil { rig.mac.displayUse.last == false }
        for quietly in [true, false] {
            rig.client.disconnect()
            _ = await waitUntil { rig.client.state != .connected }
            await rig.client.connect(quietly: quietly)
            XCTAssertEqual(rig.client.state, .connected)
        }
        let prewarmed = await waitUntil { !rig.mac.prewarmedViewerPixels.isEmpty }
        XCTAssertTrue(prewarmed)
        XCTAssertEqual(rig.mac.prewarmedViewerPixels.count, 1, "只有人点开的那次")
    }

    func test_screen_window_connects_then_streams_and_stops_the_stream_on_close() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        rig.client.disconnect()
        _ = await waitUntil { rig.client.state != .connected }
        let model = RemoteDesktopWindowModel(
            client: rig.client, session: RemoteDesktopSession(client: rig.client, maxWidth: 1920, maxHeight: 1080))
        await model.start()
        XCTAssertEqual(rig.client.state, .connected, "开窗口时没连着就先连")
        XCTAssertEqual(model.session.state, .streaming)
        await model.start()
        XCTAssertEqual(rig.mac.sources.count, 1, "已经在放就不重开")
        model.close()
        XCTAssertEqual(model.session.state, .idle, "关窗口停掉画面")
        XCTAssertEqual(rig.client.state, .connected, "连接由目录按窗口计数决定，窗口自己不断")
        await model.startStreamIfConnected()
        XCTAssertEqual(model.session.state, .idle, "关掉之后连接状态再变也不自己重开")
    }

    func test_shared_connection_is_dropped_only_when_the_last_window_lets_go() async throws {
        let rig = try await makeRig()
        rig.client.disconnect()
        let suite = "RemoteMacDesktopTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try rig.server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "这台 Mac",
                                        publicKey: try identity.localIdentity().publicKey.rawRepresentation,
                                        pairedAt: Date()))
        let directory = RemoteMacDirectory(identity: identity, defaults: defaults, adoptsRelayAsDefault: false)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: try XCTUnwrap(rig.server.port)))
        let mac = RemoteMacDirectory.Mac(id: "mini", deviceID: nil, name: "远程 Mac", publicKey: nil, source: .debug,
                                         endpoint: .hostPort(host: "127.0.0.1", port: port))
        let terminals = directory.acquireClient(for: mac)
        let screen = directory.acquireClient(for: mac)
        XCTAssertTrue(terminals === screen, "终端窗口与屏幕窗口共用一条连接")
        await screen.connect()
        XCTAssertEqual(screen.state, .connected)
        directory.releaseClient(macID: mac.id)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(terminals.state, .connected, "关掉一扇窗口，另一扇照常连着")
        directory.releaseClient(macID: mac.id)
        let dropped = await waitUntil { terminals.state != .connected }
        XCTAssertTrue(dropped, "最后一扇窗口关掉才断开")
        directory.releaseClient(macID: mac.id)
    }

    func test_canvas_sends_absolute_clicks_keys_and_releases_held_keys_on_focus_loss() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 1920, maxHeight: 1080)
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        let info = try XCTUnwrap(session.info)
        XCTAssertTrue(info.canControl)

        let canvas = RemoteDesktopCanvasNSView(session: session)
        defer { canvas.teardown() }
        // 窗口与那台 Mac 的屏幕同比例：整块正好铺满，没有黑边。
        let size = CGSize(width: info.displayWidth / 2, height: info.displayHeight / 2)
        // 放进屏幕可见区里：画布第一次拿到尺寸会把窗口对上那台的比例，比例已经对上就不动。
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: visible.minX + 10, y: visible.minY + 10), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = canvas
        canvas.update(displaySize: CGSize(width: info.displayWidth, height: info.displayHeight))
        window.layoutIfNeeded()
        canvas.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(canvas))

        // 窗口坐标原点在左下：画布左上 1/4 处。
        let point = CGPoint(x: size.width / 4, y: size.height * 3 / 4)
        func mouse(_ type: NSEvent.EventType, clicks: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: clicks,
                               pressure: 1)!
        }
        func key(_ type: NSEvent.EventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: window.windowNumber, context: nil, characters: "c",
                             charactersIgnoringModifiers: "c", isARepeat: false, keyCode: code)!
        }
        canvas.mouseDown(with: mouse(.leftMouseDown, clicks: 2))
        canvas.mouseUp(with: mouse(.leftMouseUp, clicks: 2))
        XCTAssertTrue(canvas.performKeyEquivalent(with: key(.keyDown, 0x08, [.command])), "⌘C 不进本机菜单")
        canvas.keyUp(with: key(.keyUp, 0x08, [.command]))
        canvas.keyDown(with: key(.keyDown, 0x00, []))
        _ = canvas.resignFirstResponder()

        let expected: [RemoteDesktopInput] = [
            .button(.left, down: true, clickCount: 2, x: 0.25, y: 0.25, modifiers: []),
            .button(.left, down: false, clickCount: 2, x: 0.25, y: 0.25, modifiers: []),
            .key(code: 0x08, down: true, modifiers: [.command]),
            .key(code: 0x08, down: false, modifiers: [.command]),
            .key(code: 0x00, down: true, modifiers: []),
            .key(code: 0x00, down: false, modifiers: []),
        ]
        let arrived = await waitUntil { rig.mac.injector.all.count >= expected.count }
        XCTAssertTrue(arrived, "\(rig.mac.injector.all)")
        XCTAssertEqual(rig.mac.injector.all, expected, "失焦时补抬起还按着的 A 键")
    }

    /// 显示器重配回调由 CoreGraphics 调，不保证在主线程：不能带主线程隔离（否则一进来就崩）。
    func test_headless_display_reconfiguration_callback_runs_off_the_main_thread() async {
        let done = expectation(description: "后台线程上调完")
        DispatchQueue.global(qos: .utility).async {
            // 不含接上 / 启用的标志，或仅处于 beginConfiguration 预通知阶段：回调直接返回，不去碰虚拟屏。
            RemoteHeadlessDisplay.reconfigured(0, CGDisplayChangeSummaryFlags(rawValue: 0), nil)
            RemoteHeadlessDisplay.reconfigured(0, [.beginConfigurationFlag, .addFlag], nil)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
    }

    /// 休眠外接显示器被唤醒上线时，正在启动或采集中的虚拟屏不能被重配回调当场抽走；
    /// 待最后一个观看者断开后再立即拆掉，避免采集中途断流也不留幽灵扩展屏。
    func test_headless_display_defers_teardown_while_stream_starting_or_active() {
        typealias Display = RemoteHeadlessDisplay
        XCTAssertEqual(
            Display.realDisplayAction(ownsVirtualDisplay: false, realDisplayPresent: true,
                                      inUse: false, inStartupProtection: false),
            .ignore, "未持有虚拟屏时忽略")
        XCTAssertEqual(
            Display.realDisplayAction(ownsVirtualDisplay: true, realDisplayPresent: false,
                                      inUse: false, inStartupProtection: false),
            .ignore, "未检测到真显示器时忽略")
        XCTAssertEqual(
            Display.realDisplayAction(ownsVirtualDisplay: true, realDisplayPresent: true,
                                      inUse: true, inStartupProtection: false),
            .deferUntilRelease, "桌面采集进行中看到外接屏唤醒：延后到会话结束再拆，不能抽走正在采的虚拟屏")
        XCTAssertEqual(
            Display.realDisplayAction(ownsVirtualDisplay: true, realDisplayPresent: true,
                                      inUse: false, inStartupProtection: true),
            .deferUntilRelease, "开流准备/RDMA 协商保护期内看到外接屏唤醒：同样延后拆屏")
        XCTAssertEqual(
            Display.realDisplayAction(ownsVirtualDisplay: true, realDisplayPresent: true,
                                      inUse: false, inStartupProtection: false),
            .debounceDrop, "完全空闲时看到真显示器上线：走防抖确认后拆屏")

        XCTAssertEqual(
            Display.releaseScheduleAction(ownsVirtualDisplay: false, isPreparingForStream: false,
                                          inStartupProtection: false, realDisplayPresent: true),
            .skip, "未持有虚拟屏时跳过")
        XCTAssertEqual(
            Display.releaseScheduleAction(ownsVirtualDisplay: true, isPreparingForStream: true,
                                          inStartupProtection: false, realDisplayPresent: true),
            .skip, "正式开流正在准备时，prewarm 收尾触发的 scheduleRelease 不得拆屏")
        XCTAssertEqual(
            Display.releaseScheduleAction(ownsVirtualDisplay: true, isPreparingForStream: false,
                                          inStartupProtection: true, realDisplayPresent: true),
            .skip, "正式开流处于启动保护期时，prewarm 收尾触发的 scheduleRelease 不得拆屏")
        XCTAssertEqual(
            Display.releaseScheduleAction(ownsVirtualDisplay: true, isPreparingForStream: false,
                                          inStartupProtection: false, realDisplayPresent: true),
            .dropImmediately, "最后一个观看者断开且真显示器已在线：立即拆掉虚拟屏")
        XCTAssertEqual(
            Display.releaseScheduleAction(ownsVirtualDisplay: true, isPreparingForStream: false,
                                          inStartupProtection: false, realDisplayPresent: false),
            .scheduleGrace, "真正无显示器的 Mac 断开后：沿用常规宽限期拆屏")
    }

    // MARK: - 快捷键捕获修饰位跟踪与画布免点击自动聚焦回归

    /// 回归：`.cghidEventTap` 首部吞掉 `.flagsChanged` 后，`WindowServer` 给后续修饰键与主键事件的 `flags` 会漏掉前序修饰位，
    /// `ModifierTracker` 必须把仍在按住的物理修饰位完整补回，确保单修饰键（⌘C）、多修饰键（⌃⌥⌘F / ⌘⇧4）、方向键（⌃←）与左右双侧修饰键全部准确。
    func test_keyboard_capture_modifier_tracker_preserves_swallowed_modifiers_across_chords() {
        var tracker = RemoteDesktopKeyboardCapture.ModifierTracker()

        // 1. 挂钩子前已按住左 ⌘（例如 ⌘Tab 切进窗口后继续按 ⌘T）：seed 立刻收入。
        tracker.seed { code in code == 0x37 }
        XCTAssertEqual(tracker.effectiveKeyFlags(rawFlags: []), [.maskCommand])

        // 2. 松开左 ⌘：状态清空。
        XCTAssertEqual(tracker.handleFlagsChanged(keyCode: 0x37, rawFlags: []), [])
        XCTAssertEqual(tracker.effectiveKeyFlags(rawFlags: []), [])

        // 3. 多修饰键组合（⌃ → ⌥ → ⌘ → F）：模拟 `.cghidEventTap` 吞掉前序 `.flagsChanged` 后系统只报当前单键修饰位、主键 rawFlags 为空。
        let afterCtrl = tracker.handleFlagsChanged(keyCode: 0x3B, rawFlags: .maskControl)
        XCTAssertEqual(afterCtrl, [.maskControl])
        let afterOpt = tracker.handleFlagsChanged(keyCode: 0x3A, rawFlags: .maskAlternate)
        XCTAssertEqual(afterOpt, [.maskControl, .maskAlternate])
        let afterCmd = tracker.handleFlagsChanged(keyCode: 0x37, rawFlags: .maskCommand)
        XCTAssertEqual(afterCmd, [.maskControl, .maskAlternate, .maskCommand])

        let fKeyFlags = tracker.effectiveKeyFlags(rawFlags: [])
        XCTAssertEqual(RemoteDesktopKeyboardCapture.escapeAction(keyCode: 0x03, flags: fKeyFlags), .toggleFullScreen,
                       "补齐修饰位后 ⌃⌥⌘F 逃生热键不再因前序 flagsChanged 被吞而失效")

        // 4. 方向键自带 fn + numericPad，补齐后保留固有标志并叠加修饰位。
        tracker.reset()
        _ = tracker.handleFlagsChanged(keyCode: 0x3B, rawFlags: .maskControl)
        let arrowFlags = tracker.effectiveKeyFlags(rawFlags: [.maskSecondaryFn, .maskNumericPad])
        XCTAssertEqual(arrowFlags, [.maskControl, .maskSecondaryFn, .maskNumericPad])

        // 5. 左右两个 ⌘ 同时按住（0x37 + 0x36），先松开左 ⌘（rawFlags 仍带 .maskCommand），右 ⌘ 仍在；再松开右 ⌘ 才彻底清掉。
        tracker.reset()
        _ = tracker.handleFlagsChanged(keyCode: 0x37, rawFlags: .maskCommand)
        _ = tracker.handleFlagsChanged(keyCode: 0x36, rawFlags: .maskCommand)
        XCTAssertEqual(tracker.heldKeyCodes, [0x37, 0x36])
        let oneReleased = tracker.handleFlagsChanged(keyCode: 0x37, rawFlags: .maskCommand)
        XCTAssertTrue(oneReleased.contains(.maskCommand))
        XCTAssertEqual(tracker.heldKeyCodes, [0x36])
        let allReleased = tracker.handleFlagsChanged(keyCode: 0x36, rawFlags: [])
        XCTAssertFalse(allReleased.contains(.maskCommand))
        XCTAssertTrue(tracker.heldKeyCodes.isEmpty)
    }

    /// 回归：刚打开远程桌面 / 远程窗口尚未点按画布（`firstResponder` 停在 `NSWindow`）时按快捷键（如 ⌘C / ⌘W），
    /// 画布在窗口为 key 且焦点不在 `NSTextView` 输入框上时应自动接手焦点并把快捷键发往远端；焦点在输入框上或按了 `⌃⌥⌘Esc` 时绝不抢焦点。
    func test_canvas_forwards_shortcuts_without_prior_click_and_yields_to_text_fields() async throws {
        final class KeyTestWindow: NSWindow {
            var forcedKey = true
            override var canBecomeKey: Bool { true }
            override var isKeyWindow: Bool { forcedKey }
        }

        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 1920, maxHeight: 1080)
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        let info = try XCTUnwrap(session.info)

        let canvas = RemoteDesktopCanvasNSView(session: session)
        defer { canvas.teardown() }
        let size = CGSize(width: info.displayWidth / 2, height: info.displayHeight / 2)
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let window = KeyTestWindow(contentRect: CGRect(origin: CGPoint(x: visible.minX + 10, y: visible.minY + 10), size: size),
                                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let root = NSView(frame: CGRect(origin: .zero, size: size))
        canvas.frame = root.bounds
        let textView = NSTextView(frame: CGRect(x: 0, y: 0, width: 120, height: 24))
        root.addSubview(canvas)
        root.addSubview(textView)
        window.contentView = root
        canvas.update(displaySize: CGSize(width: info.displayWidth, height: info.displayHeight))
        window.layoutIfNeeded()

        // 模拟窗口刚打开、尚未点击画布（firstResponder 落在 window 本身）：
        window.makeFirstResponder(nil)
        XCTAssertFalse(window.firstResponder === canvas)
        XCTAssertTrue(RemoteDesktopCanvasNSView.activeCanvas(in: window) === canvas)
        XCTAssertTrue(canvas.interceptsCloseShortcut)

        func key(_ code: UInt16, _ char: String, _ flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: window.windowNumber, context: nil, characters: char,
                             charactersIgnoringModifiers: char, isARepeat: false, keyCode: code)!
        }

        XCTAssertTrue(canvas.performKeyEquivalent(with: key(0x08, "c", [.command])),
                      "未先点击画布也应自动接手 firstResponder 并把 ⌘C 发给被控端")
        XCTAssertTrue(window.firstResponder === canvas)

        let arrived = await waitUntil {
            rig.mac.injector.all == [
                .key(code: 0x08, down: true, modifiers: [.command]),
                .key(code: 0x08, down: false, modifiers: [.command])
            ]
        }
        XCTAssertTrue(arrived, "\(rig.mac.injector.all)")

        // 焦点切到本地输入框（密码框 / 搜索框）时，画布绝不能抢走 ⌘A / ⌘W：
        XCTAssertTrue(window.makeFirstResponder(textView))
        XCTAssertNil(RemoteDesktopCanvasNSView.activeCanvas(in: window))
        XCTAssertFalse(canvas.performKeyEquivalent(with: key(0x00, "a", [.command])))

        // 焦点回到画布后按 ⌃⌥⌘Esc 临时释放捕获：在重新点进画布前不再自动抢回快捷键，⌘W 也交回本机窗口。
        XCTAssertTrue(window.makeFirstResponder(canvas))
        XCTAssertTrue(canvas.performKeyEquivalent(with: key(0x35, "\u{1b}", [.control, .option, .command])))
        XCTAssertFalse(canvas.interceptsCloseShortcut)
        XCTAssertFalse(canvas.performKeyEquivalent(with: key(0x0D, "w", [.command])))
    }

    func test_window_proxy_hub_maps_all_modifier_bits_including_capslock_and_function() {
        let allBits: UInt16 = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 5)
        XCTAssertEqual(
            RemoteWindowProxyHub.toDesktopInput(.key(code: 0x7B, down: true, modifiersRaw: allBits)),
            .key(code: 0x7B, down: true, modifiers: [.shift, .control, .option, .command, .capsLock, .function])
        )
    }
}
