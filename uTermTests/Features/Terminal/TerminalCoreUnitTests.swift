import AppKit
import Carbon.HIToolbox
import XCTest
@testable import uTerm

@MainActor
final class TerminalColorSchemeResolveTests: XCTestCase {
    private func luminance(_ c: NSColor) -> CGFloat {
        let s = c.usingColorSpace(.sRGB)!
        return 0.299 * s.redComponent + 0.587 * s.greenComponent + 0.114 * s.blueComponent
    }

    func test_resolve_dark_returns_dark_variant() {
        let dark = TerminalColorScheme.resolve(dark: true)
        XCTAssertEqual(dark.displayName, TerminalColorScheme.vscodeDark.displayName)
        XCTAssertLessThan(luminance(dark.backgroundColor), 0.4, "深色底应暗")
    }

    /// VS Code Dark 终端底 = 工作区内容卡的卡面色（`UD.panel` 暗夜值，见 `PanelColorReference`）：终端坐在卡内
    /// 凹槽里，与卡同色才不会成一块黑洞（曾为 #000，实机反馈「不用纯黑」后改）。
    func test_resolve_dark_background_matches_workspace_sidebar_background() {
        let n = TerminalColorScheme.resolve(dark: true).backgroundColor.usingColorSpace(.sRGB)!
        let panel = PanelColorReference.rgb(dark: true)
        XCTAssertEqual(Double(n.redComponent), panel.red, accuracy: 0.01)
        XCTAssertEqual(Double(n.greenComponent), panel.green, accuracy: 0.01)
        XCTAssertEqual(Double(n.blueComponent), panel.blue, accuracy: 0.01)
    }

    func test_resolve_light_returns_light_variant() {
        let light = TerminalColorScheme.resolve(dark: false)
        XCTAssertEqual(light.displayName, TerminalColorScheme.vscodeLight.displayName)
        XCTAssertGreaterThan(luminance(light.backgroundColor), 0.6, "浅色底应亮")
        XCTAssertLessThan(luminance(light.foregroundColor), 0.6, "浅色字应深，保证对比")
    }
}

@MainActor
final class TerminalCursorShapeTests: XCTestCase {
    func test_allCases_count_and_order() {
        XCTAssertEqual(TerminalCursorShape.allCases, [.block, .underline, .bar])
    }

    func test_rawValues() {
        XCTAssertEqual(TerminalCursorShape.block.rawValue,     "block")
        XCTAssertEqual(TerminalCursorShape.underline.rawValue, "underline")
        XCTAssertEqual(TerminalCursorShape.bar.rawValue,       "bar")
    }

    func test_localizedLabels() {
        XCTAssertEqual(TerminalCursorShape.block.localizedLabel,     "█ 块")
        XCTAssertEqual(TerminalCursorShape.underline.localizedLabel, "_ 下划线")
        XCTAssertEqual(TerminalCursorShape.bar.localizedLabel,       "| 竖线")
    }

    func test_decscusrParameter_steady() {
        XCTAssertEqual(TerminalCursorShape.block.decscusrParameter(blink: false),     2)
        XCTAssertEqual(TerminalCursorShape.underline.decscusrParameter(blink: false), 4)
        XCTAssertEqual(TerminalCursorShape.bar.decscusrParameter(blink: false),       6)
    }

    func test_decscusrParameter_blink() {
        XCTAssertEqual(TerminalCursorShape.block.decscusrParameter(blink: true),     1)
        XCTAssertEqual(TerminalCursorShape.underline.decscusrParameter(blink: true), 3)
        XCTAssertEqual(TerminalCursorShape.bar.decscusrParameter(blink: true),       5)
    }
}

/// 查找栏的 ↩：输入法还在组字时不能当成「往上找」接走（2026-12-18 用户报：拼音候选出来后按 ↩ 没反应）。
@MainActor
final class TerminalFindBarTests: XCTestCase {
    func testMarkedTextCountsAsComposing() {
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 20))
        XCTAssertFalse(TerminalFindBar.isComposing(editor))

        editor.setMarkedText("sun li fe", selectedRange: NSRange(location: 9, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(TerminalFindBar.isComposing(editor), "组字中的 ↩ 要留给输入法")

        editor.insertText("孙俪分", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(TerminalFindBar.isComposing(editor), "上屏之后 ↩ 才是「往上找」")
    }

    func testNonTextRespondersAreNotComposing() {
        XCTAssertFalse(TerminalFindBar.isComposing(nil))
        XCTAssertFalse(TerminalFindBar.isComposing(NSView()))
    }
}

/// 原来核的是 `TerminalFlushPacing` / `TerminalFlushPacer` 的算法：旧引擎那条路径上，输出在主线程按拍喂进视图，
/// 每拍喂多少（预算 32 KiB 起、有积压且解析得快就翻倍到 512 KiB、解析慢就减半）、拍与拍之间隔多久（有积压时
/// 短间隔追赶、追久了退回正常节拍、后台不追赶）由它算。
///
/// 这两个类型随旧引擎一起删了，节拍和预算的概念不存在了：解析不在主线程上（输出泵的入站任务 + Ghostty 自己的
/// IO 线程），不需要「每拍只喂一点、别把主线程占满」；出帧由 Ghostty 的渲染线程按显示节拍做。对应的东西只有一样——
/// 画面解析不过来时不无限堆积：输出泵的闸门（高 / 低水位），核在 `TerminalOutputPumpTests`
/// （`testBacklogPausesIngressUntilTheSurfaceCatchesUp`、`testBacklogIsIgnoredWhileOnlyTheShadowIsFed`、
/// `testResetReleasesAnIngressParkedAtTheGate`）。
///
/// 下面逐条保留原来的用例名、标跳过；另加一条核闸门的常数。
final class TerminalFlushPacingTests: XCTestCase {
    private func skipPacing(_ what: String) throws {
        throw XCTSkip("TerminalFlushPacing 随旧引擎删除，没有「\(what)」这个概念了；对应物是输出泵的背压，见 TerminalOutputPumpTests")
    }

    func testDoublesWhileBacklogFeedsWellUnderTarget() throws { try skipPacing("有积压时预算翻倍") }
    func testHalvesWhenFeedExceedsTarget() throws { try skipPacing("解析慢时预算减半") }
    func testStaysPutWithoutBacklog() throws { try skipPacing("没有积压时预算不变") }
    func testStaysPutBetweenHalfTargetAndTarget() throws { try skipPacing("预算的保持区间") }
    func testBudgetIsClampedToBaseAndMax() throws { try skipPacing("预算的上下限") }
    func testTrickleIsNotBacklog() throws { try skipPacing("小流量不算积压") }
    func testBacklogUsesShortDelayAndIdleUsesInterval() throws { try skipPacing("积压时的短间隔") }
    func testLongBacklogFallsBackToInterval() throws { try skipPacing("追赶窗口") }
    func testNewBacklogRestartsCatchUpWindow() throws { try skipPacing("追赶窗口重新计时") }
    func testSlowFeedDoesNotCatchUp() throws { try skipPacing("解析慢时不追赶") }
    func testBackgroundNeverCatchesUp() throws { try skipPacing("后台节拍") }
    func testSwitchingPacingResetsBudget() throws { try skipPacing("换节拍重置预算") }

    /// 闸门的常数要自洽：低水位在高水位之下（否则一放行又立刻停）；切片不比低水位大（否则落回低水位后喂一片就又到
    /// 高水位）；高水位不大于 surface 自己「没建好时最多缓 1 MiB」的上限。
    func testBackpressureWaterMarksAreConsistent() {
        XCTAssertLessThan(TerminalOutputPump.lowWater, TerminalOutputPump.highWater)
        XCTAssertLessThanOrEqual(TerminalOutputPump.sliceBytes, TerminalOutputPump.lowWater)
        XCTAssertLessThanOrEqual(TerminalOutputPump.highWater, 1 << 20)
        XCTAssertGreaterThanOrEqual(TerminalOutputPump.sliceBytes, 16 << 10, "切得太碎每片的锁开销就显出来了")
    }
}

/// 终端窗口「＋」菜单里主机的排法：少的平铺，多了按分组收进子菜单。
final class TerminalNewTabMenuLayoutTests: XCTestCase {
    private typealias Host = TerminalNewTabMenuLayout.Host

    private func host(_ name: String, group: String? = nil, pinned: Bool = false, sftpOnly: Bool = false) -> Host {
        Host(id: UUID(), name: name, group: group, isPinned: pinned, sftpOnly: sftpOnly)
    }

    func testFewHostsAreListedFlatWithPinnedFirst() {
        let a = host("b-host"), b = host("a-host", group: "prod"), c = host("z-host", pinned: true)
        let sftp = host("files", sftpOnly: true)
        let layout = TerminalNewTabMenuLayout(hosts: [a, b, c, sftp])
        XCTAssertEqual(layout.topLevel, [c.id, b.id, a.id], "置顶在前，其余按名称；仅 SFTP 的不列")
        XCTAssertTrue(layout.groups.isEmpty)
        let reading = TerminalNewTabMenuLayout(hosts: [a, b, c, sftp], includesSFTPOnly: true)
        XCTAssertEqual(reading.topLevel, [c.id, b.id, a.id, sftp.id], "只读记录的地方（Code）仅 SFTP 的也列")
    }

    func testManyHostsAreGroupedIntoSubmenus() {
        let pinned = host("rainyun-sz", group: "cn", pinned: true)
        let prod = (1...4).map { host("prod-\($0)", group: "prod") }
        let cn = [host("uozi-sz", group: "cn"), host("uozi-hk", group: " cn ")]
        let loose = (1...5).map { host("mac-0\($0)") }
        let layout = TerminalNewTabMenuLayout(hosts: loose + prod + cn + [pinned])
        XCTAssertEqual(layout.topLevel, [pinned.id], "置顶的留在第一层")
        XCTAssertEqual(layout.groups.map(\.name), ["cn", "prod", nil], "分组按名称，未分组在最后；名字两端的空白不算")
        XCTAssertEqual(layout.groups[0].hostIDs, [cn[1].id, cn[0].id])
        XCTAssertEqual(layout.groups[1].hostIDs, prod.map(\.id))
        XCTAssertEqual(layout.groups[2].hostIDs, loose.map(\.id))
    }

    func testManyUngroupedHostsGoIntoOneSubmenu() {
        let loose = (1...12).map { host(String(format: "host-%02d", $0)) }
        let layout = TerminalNewTabMenuLayout(hosts: loose.reversed())
        XCTAssertTrue(layout.topLevel.isEmpty)
        XCTAssertEqual(layout.groups, [.init(name: nil, hostIDs: loose.map(\.id))])
    }
}

@MainActor
final class TerminalTabShortcutTests: XCTestCase {
    func testKeyMapping() {
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_1, modifiers: .command), .select(index: 0))
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_8, modifiers: .command), .select(index: 7))
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_9, modifiers: .command), .selectLast)
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_RightBracket, modifiers: [.command, .shift]), .next)
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_LeftBracket, modifiers: [.command, .shift]), .previous)
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_Tab, modifiers: .control), .next)
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_Tab, modifiers: [.control, .shift]), .previous)
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_W, modifiers: [.command, .shift]), .closeTab)
        // 大写锁、数字键盘这类无关的标志不影响。
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_2, modifiers: [.command, .capsLock]), .select(index: 1))
        XCTAssertNil(TerminalTabShortcut.action(keyCode: kVK_ANSI_W, modifiers: .command), "⌘W 归关当前格那一边")
        XCTAssertNil(TerminalTabShortcut.action(keyCode: kVK_ANSI_1, modifiers: [.command, .option]), "⌥⌘1 是别的命令")
        XCTAssertNil(TerminalTabShortcut.action(keyCode: kVK_ANSI_1, modifiers: []), "不带修饰键的数字留给终端")
    }

    func testShortcutsCountTheWholeStripAcrossKinds() throws {
        let window = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }))
        defer { window.dispose(registry: nil, windowID: nil) }
        window.ssh.openServer(profileID: UUID(), title: "web")
        window.local.addTab()
        window.ssh.openServer(profileID: UUID(), title: "db")
        let order = window.strip.order

        window.perform(.select(index: 1), window: nil)
        XCTAssertEqual(window.strip.activeID, order[1])
        XCTAssertEqual(window.activeKind, .local)
        window.perform(.next, window: nil)
        XCTAssertEqual(window.strip.activeID, order[2])
        window.perform(.next, window: nil)
        XCTAssertEqual(window.strip.activeID, order[0], "最后一个往后是第一个")
        window.perform(.selectLast, window: nil)
        XCTAssertEqual(window.strip.activeID, order[2])
        window.perform(.select(index: 6), window: nil)
        XCTAssertEqual(window.strip.activeID, order[2], "没有第 7 个：不动")
    }
}

/// 两端共用的 OSC 0 / 2 标题规整。
final class TerminalTitleTests: XCTestCase {
    func test_trims_surrounding_whitespace() {
        XCTAssertEqual(TerminalTitle.normalize("  vim main.swift \n"), "vim main.swift")
    }

    func test_empty_or_blank_title_means_cleared() {
        XCTAssertNil(TerminalTitle.normalize(""))
        XCTAssertNil(TerminalTitle.normalize(" \t\n"))
    }

    func test_inner_whitespace_is_kept() {
        XCTAssertEqual(TerminalTitle.normalize("user@host: ~/a b"), "user@host: ~/a b")
    }

    /// 标签上已有状态圆点，程序画在标题开头的状态符号去掉，免得和别的标签对不齐。
    func test_leading_status_glyph_is_stripped() {
        XCTAssertEqual(TerminalTitle.normalize("◐ 多 Agent 进度统筹"), "多 Agent 进度统筹")
        XCTAssertEqual(TerminalTitle.normalize("✳ Claude Code"), "Claude Code")
        XCTAssertEqual(TerminalTitle.normalize("⠋ codex"), "codex")
    }

    /// 只有一个符号、后面没有文字：不是状态前缀，原样留着。
    func test_lone_glyph_is_kept() {
        XCTAssertEqual(TerminalTitle.normalize("◐ "), "◐")
    }

    func test_other_leading_characters_are_kept() {
        XCTAssertEqual(TerminalTitle.normalize("◐build"), "◐build")
        XCTAssertEqual(TerminalTitle.normalize("vim ◐ x"), "vim ◐ x")
        XCTAssertEqual(TerminalTitle.normalize("~ /tmp"), "~ /tmp")
    }
}
