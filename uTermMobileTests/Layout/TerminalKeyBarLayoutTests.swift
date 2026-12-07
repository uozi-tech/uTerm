import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 终端键盘条改版（2026-12）：常驻行的顺序与分组、方向键并块、回车固定在最右且只在系统键盘收着时出现、
/// 滚动区渐隐；以及标签条上 AI / 分屏开关的落点。
///
/// 后半是真排版：把 `TerminalKeyBar` 挂进 402pt（iPhone 竖屏）与 382pt（Duo 外屏竖握扣掉侧列）宽的窗口，
/// 截图后沿键帽那一行扫出每枚键帽的左右边，读「第一屏」露出了什么。
@MainActor
final class TerminalKeyBarLayoutTests: XCTestCase {

    // MARK: - 顺序与分组

    private func labels(_ item: TerminalKeyCatalog.RowItem) -> [String] {
        switch item {
        case .key(let key): return [key.label]
        case .arrows: return ["←↑↓→"]
        case .control: return ["ctrl"]
        case .alt: return ["alt"]
        case .paste: return ["粘贴"]
        case .search: return ["查找"]
        }
    }

    func testRowOrderAndGroups() {
        let groups = TerminalKeyCatalog.row.map { $0.flatMap(labels) }
        XCTAssertEqual(groups, [
            ["esc", "tab"],
            ["←↑↓→"],
            ["ctrl", "alt", "^C"],
            ["⇧Tab", "粘贴", "查找"],
            ["/", "|", "~", "-"],
        ])
        XCTAssertEqual(TerminalKeyCatalog.arrows.map(\.label), ["←", "↑", "↓", "→"])
    }

    func testEnterIsPinnedInsteadOfScrolling() {
        XCTAssertFalse(TerminalKeyCatalog.rowKeys.contains(TerminalKeyCatalog.enter), "回车固定在最右，不在滚动行里")
        XCTAssertEqual(TerminalKeyCatalog.rowKeys.map(\.label),
                       ["esc", "tab", "←", "↑", "↓", "→", "^C", "⇧Tab", "/", "|", "~", "-"])
        XCTAssertTrue(TerminalKeyBarLayout.showsPinnedEnter(softKeyboardUp: false), "键盘收着 / 外接键盘：放回车")
        XCTAssertFalse(TerminalKeyBarLayout.showsPinnedEnter(softKeyboardUp: true), "系统键盘占着屏幕：它自己有回车")
    }

    /// 面板用的表不动。
    func testPanelTablesAreUnchanged() {
        XCTAssertEqual(TerminalKeyCatalog.agentKeys.map(\.label), ["1", "2", "3", "↵", "esc", "⇧Tab"])
        XCTAssertEqual(TerminalKeyCatalog.navigation.map(\.label),
                       ["home", "end", "pgUp", "pgDn", "del", "ins", "⌫", "⇧Tab"])
    }

    func testNoExtraGapAroundTheArrows() {
        let row = TerminalKeyCatalog.row
        XCTAssertEqual((0..<row.count).map { TerminalKeyBarLayout.gapBeforeGroup(at: $0) },
                       [false, false, false, true, true], "方向键块前后不多空，其余组之间多空一点")
        XCTAssertFalse(TerminalKeyBarLayout.gapBeforeGroup(at: row.count), "越界：不加")
    }

    func testArrowCellWidthTiers() {
        XCTAssertEqual(TerminalKeyBarLayout.arrowCellWidth(barWidth: 0), 33, "还没量到：按宽的排")
        XCTAssertEqual(TerminalKeyBarLayout.arrowCellWidth(barWidth: 402), 33, "iPhone 竖屏")
        XCTAssertEqual(TerminalKeyBarLayout.arrowCellWidth(barWidth: 820), 33)
        XCTAssertEqual(TerminalKeyBarLayout.arrowCellWidth(barWidth: 382), 30, "Duo 外屏竖握扣掉侧列")
        XCTAssertEqual(TerminalKeyBarLayout.arrowCellWidth(barWidth: 330), 30, "Duo 内屏分屏的一半")
    }

    func testScrollFadeOnlyWhereThereIsMore() {
        func edges(_ minX: CGFloat, _ width: CGFloat, _ content: CGFloat) -> MKeyBarScrollFade.Edges {
            MKeyBarScrollFade.edges(visible: CGRect(x: minX, y: 0, width: width, height: 48), contentWidth: content)
        }
        XCTAssertEqual(edges(0, 240, 800), .init(leading: false, trailing: true), "停在开头：只有右边渐隐")
        XCTAssertEqual(edges(200, 240, 800), .init(leading: true, trailing: true), "中间：两边都渐隐")
        XCTAssertEqual(edges(560, 240, 800), .init(leading: true, trailing: false), "滚到头：只有左边渐隐")
        XCTAssertEqual(edges(0, 800, 700), .init(leading: false, trailing: false), "放得下：不渐隐")
    }

    // MARK: - 标签条上的开关放在哪

    func testControlPlacementWithoutSideColumn() {
        typealias P = WorkspaceControlPlacement
        XCTAssertEqual(P.strip(paneIndex: 0, paneCount: 1, hasSideColumn: false),
                       .init(back: true, agent: true, split: true), "一格：返回、AI、分屏都在这一条")
        XCTAssertEqual(P.strip(paneIndex: 0, paneCount: 2, hasSideColumn: false),
                       .init(back: true, agent: true, split: false), "分屏第一格：返回 + 这一格的 AI")
        XCTAssertEqual(P.strip(paneIndex: 1, paneCount: 2, hasSideColumn: false),
                       .init(back: false, agent: true, split: true), "分屏最后一格：这一格的 AI + 分屏钮")
        XCTAssertNil(P.side(hasSideColumn: false))
    }

    func testControlPlacementWithSideColumn() {
        typealias P = WorkspaceControlPlacement
        for (index, count) in [(0, 1), (0, 2), (1, 2)] {
            let strip = P.strip(paneIndex: index, paneCount: count, hasSideColumn: true)
            XCTAssertFalse(strip.agent, "有侧列：AI 不在标签条尾（\(index)/\(count)）")
            XCTAssertFalse(strip.split, "有侧列：分屏不在标签条尾（\(index)/\(count)）")
            XCTAssertEqual(strip.back, index == 0, "返回仍只在第一格")
        }
        XCTAssertEqual(P.side(hasSideColumn: true), .init(agent: true, split: true))
    }

    // MARK: - 玻璃胶囊的大小

    private final class SizeBox { var size: CGSize = .zero }

    private func measureControls(axis: WorkspaceGlassControls.Axis, agentOn: Bool?, splitOn: Bool?) async throws -> CGSize {
        let box = SizeBox()
        let view = WorkspaceGlassControls(axis: axis, agentOn: agentOn, splitOn: splitOn, onAgent: {}, onToggleSplit: {})
            .onGeometryChange(for: CGSize.self) { $0.size } action: { box.size = $0 }
            .fixedSize()
        _ = MobileProbeWindow.make(size: CGSize(width: 300, height: 300), rootView: view)
        try await Task.sleep(for: .milliseconds(150))
        return box.size
    }

    func testGlassControlsSizes() async throws {
        defer { MobileProbeWindow.closeAll() }
        let both = try await measureControls(axis: .horizontal, agentOn: false, splitOn: false)
        XCTAssertEqual(both, CGSize(width: 88, height: 38), "条尾两格：每格 44 × 38")
        let agentOnly = try await measureControls(axis: .horizontal, agentOn: true, splitOn: nil)
        XCTAssertEqual(agentOnly, CGSize(width: 44, height: 38), "只有 AI：单格")
        let splitOnly = try await measureControls(axis: .horizontal, agentOn: nil, splitOn: true)
        XCTAssertEqual(splitOnly, CGSize(width: 44, height: 38), "只有分屏（远控标签）：单格")
        let side = try await measureControls(axis: .vertical, agentOn: true, splitOn: false)
        XCTAssertEqual(side, CGSize(width: 44, height: 84), "侧列竖排两格：每格 44 × 42")
        let none = try await measureControls(axis: .horizontal, agentOn: nil, splitOn: nil)
        XCTAssertEqual(none, .zero, "两格都没有：什么也不画")
    }

    /// 标签条的尺寸照系统导航栏（iOS 26 起 54pt 高、按钮 44pt）。用户实测：48pt 的条、30pt 的胶囊偏矮。
    func testTabStripSizesFollowTheSystemBar() {
        XCTAssertEqual(WorkspaceTabStrip.height, 54)
        XCTAssertEqual(WorkspaceTabStrip.chipHeight, 36)
        XCTAssertEqual(WorkspaceTabStrip.glassHeight, 38)
        // 命中区（44pt）放得进条里，看得见的那块不超过命中区。
        XCTAssertGreaterThanOrEqual(WorkspaceTabStrip.height, M.minTarget)
        XCTAssertLessThanOrEqual(WorkspaceTabStrip.glassHeight, M.minTarget)
        XCTAssertLessThanOrEqual(WorkspaceTabStrip.chipHeight, WorkspaceTabStrip.glassHeight)
    }

    /// 标签条上的玻璃不用 `.interactive()`：按住时系统把玻璃放大一圈，贴着屏幕边的返回钮伸出屏幕、又被下面的正文
    /// 盖掉一截（用户实测：长按返回钮膨胀后被截断）。放大是系统画的，量不到，这里核源码（真机上读不到源码，跳过）。
    func testWorkspaceGlassDoesNotInflateOnPress() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("uTermMobile/Screens/Workspace/WorkspaceTabStrip.swift")
        guard let text = try? String(contentsOf: source, encoding: .utf8) else {
            throw XCTSkip("读不到源码（真机）")
        }
        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line) }
        XCTAssertTrue(code.contains { $0.contains("glassEffect(") }, "没找到玻璃效果，核对文件是不是挪了")
        XCTAssertFalse(code.contains { $0.contains(".interactive()") }, "标签条的玻璃不能带 .interactive()")
    }

    /// 键盘条里的键都用 `MKeyPressStyle`（挡掉松手那一拍继承来的动画），不直接用 `MPressStyle`。
    /// 用户录屏（Duo，2026-12-07）：点面板钮开面板，面板钮从面板顶上慢慢滑到按键行；收键盘时键盘钮比别的键落得慢。
    /// 这段动画是系统在真手指松开时给被按的按钮加的，用例里合成不了触摸（模拟器里真点按、录屏核过），这里守写法；
    /// 真机上读不到源码，跳过。
    func testKeyBarButtonsUseTheKeyPressStyle() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var checked = 0
        for path in ["uTermMobile/DesignKit/MKeyBar.swift", "uTermMobile/Screens/Terminal/TerminalKeyBar.swift",
                     "uTermMobile/Screens/Remote/RemoteDesktopKeyBar.swift"] {
            guard let text = try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) else { continue }
            checked += 1
            let code = text.split(separator: "\n", omittingEmptySubsequences: false)
                .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line) }
            let offenders = code.enumerated().filter { $0.element.contains(".buttonStyle(MPressStyle())") }
            XCTAssertTrue(offenders.isEmpty, "\(path) 第 \(offenders.map { $0.offset + 1 }) 行直接用了 MPressStyle")
        }
        try XCTSkipIf(checked == 0, "读不到源码（真机）")
        XCTAssertEqual(checked, 3, "有文件挪了位置，核对路径")
    }

    // MARK: - 跟着键盘升起

    /// 键盘条上面那一块（终端的位置）：UIKit 视图，下沿就是键盘条的上沿，能逐帧读它画在哪。
    private struct BodyMarker: UIViewRepresentable {
        static let tag = 4243
        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.tag = Self.tag
            return view
        }
        func updateUIView(_ view: UIView, context: Context) {}
    }

    private struct RiseField: View {
        var focused: Bool
        @FocusState private var focus: Bool
        @State private var text = ""

        var body: some View {
            TextField("", text: $text)
                .focused($focus)
                .frame(height: 44)
                .onChange(of: focused, initial: true) { _, value in focus = value }
        }
    }

    private struct RiseHarness: View {
        let controller: MobileTerminalController
        var focused: Bool

        var body: some View {
            VStack(spacing: 0) {
                RiseField(focused: focused)
                BodyMarker()
                TerminalKeyBar(controller: controller)
            }
            .background(Color.white)
            .environment(\.colorScheme, .light)
            .environment(\.mAccent, M.accent)
        }
    }

    /// 真的终端键盘条跟着系统键盘升起：中间能滚的那一排全程贴着键盘条的上沿，不先跳到终点。
    /// 用户录屏（Duo，2026-12-07）：两端的键跟着键盘滑上去，中间那一排一步到位。Duo 展开横屏真机读数：
    /// 键盘条 604 → 343 一路滑，中间那一排第一帧就在 343。只有 Duo 这个宽度会红（回车键在时内容刚好溢出、
    /// 不在时刚好放得下，边缘渐隐半路翻转）；别的机型上的同一个条件由 `MBottomSafeAreaTests` 里的夹具造。
    func testScrollRowRisesWithTheKeyboardWithoutJumpingAhead() async throws {
        defer { MobileProbeWindow.closeAll() }
        final class KeyboardBox: @unchecked Sendable { var frame: CGRect = .zero }
        let keyboard = KeyboardBox()
        let observer = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
            keyboard.frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let (controller, _) = MobileFakeTerminal.controller(.idle)
        let (window, host) = MobileProbeWindow.make(placement: .visibleOnScreen, isolateHost: true,
                                                    rootView: RiseHarness(controller: controller, focused: false))
        host.safeAreaRegions = .all
        window.overrideUserInterfaceStyle = .light
        try await Task.sleep(for: .milliseconds(800))

        let scroll = try XCTUnwrap(findHorizontalScrollView(in: host.view), "没找到键盘条的滚动区")
        let body = try XCTUnwrap(host.view.viewWithTag(BodyMarker.tag), "没找到键盘条上面那一块")
        let root = window.layer
        /// 此刻画出来的位置（沿 presentation 树换算到窗口）。
        func scrollOrigin() -> CGPoint {
            let layer = scroll.layer.presentation() ?? scroll.layer
            return layer.convert(CGPoint.zero, to: root.presentation() ?? root)
        }
        func scrollTop() -> CGFloat { scrollOrigin().y }
        func barTop() -> CGFloat {
            let layer = body.layer.presentation() ?? body.layer
            return layer.convert(CGPoint(x: 0, y: layer.bounds.height), to: root.presentation() ?? root).y
        }
        let resting = scrollTop() - barTop()
        let start = barTop()

        host.rootView = RiseHarness(controller: controller, focused: true)
        var worst: CGFloat = 0
        var travelled: CGFloat = 0
        var samples: [String] = []
        var last = start
        for _ in 0..<220 {
            try await Task.sleep(for: .milliseconds(8))
            let bar = barTop(), row = scrollTop()
            worst = max(worst, abs(row - bar - resting))
            travelled = max(travelled, start - bar)
            if abs(bar - last) > 0.5, samples.count < 60 {
                samples.append(String(format: "%.0f/%.0f@%.0f", bar, row - resting, scrollOrigin().x))
                last = bar
            }
        }
        let covered = keyboard.frame.intersection(window.screen.bounds)
        guard covered.height > 120 else { throw XCTSkip("没弹软键盘（模拟器接着硬件键盘）：到真机上跑") }
        print("KEYBAR-RISE-REAL window=\(window.bounds.size) start=\(start) "
              + "travelled=\(travelled) worstApart=\(worst) resting=\(resting) "
              + "bar/row=\(samples.joined(separator: " "))")
        XCTAssertGreaterThan(travelled, 120, "键盘条没跟着键盘上去")
        XCTAssertLessThan(worst, 8, "中间那一排和键盘条错开了 \(worst)pt：没有一起动")
    }

    /// UIKit 的输入框：用例直接叫它成为 / 放弃第一响应者（终端视图就是这样弹、收键盘的）。
    private struct FallField: UIViewRepresentable {
        static let tag = 4246
        func makeUIView(context: Context) -> UITextField {
            let field = UITextField()
            field.tag = Self.tag
            return field
        }
        func updateUIView(_ view: UITextField, context: Context) {}
    }

    private struct FallHarness: View {
        let controller: MobileTerminalController

        var body: some View {
            VStack(spacing: 0) {
                FallField().frame(height: 44)
                BodyMarker()
                TerminalKeyBar(controller: controller)
            }
            .background(Color.white)
            .environment(\.colorScheme, .light)
            .environment(\.mAccent, M.accent)
        }
    }

    /// 键盘收起时，键盘条两端的键（左端的面板钮、右端的键盘钮）一起落下去。
    /// 用户实测（Duo，2026-12-07）：键盘收起时键盘钮比其他键降得慢。
    func testEndKeysFallTogetherAsTheKeyboardHides() async throws {
        defer { MobileProbeWindow.closeAll() }
        final class KeyboardBox: @unchecked Sendable { var frame: CGRect = .zero }
        let keyboard = KeyboardBox()
        let observer = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
            keyboard.frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let (controller, _) = MobileFakeTerminal.controller(.idle)
        let (window, host) = MobileProbeWindow.make(placement: .visibleOnScreen, isolateHost: true,
                                                    rootView: FallHarness(controller: controller))
        host.safeAreaRegions = .all
        window.overrideUserInterfaceStyle = .light
        try await Task.sleep(for: .milliseconds(800))
        let field = try XCTUnwrap(host.view.viewWithTag(FallField.tag) as? UITextField, "没找到输入框")
        field.becomeFirstResponder()
        controller.keyboardFocusChanged(true)   // 键盘钮换成「收起」的图标，同真机
        for _ in 0..<30 where keyboard.frame.height == 0 { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(900))
        guard keyboard.frame.intersection(window.screen.bounds).height > 120 else {
            throw XCTSkip("没弹软键盘（模拟器接着硬件键盘）：到真机上跑")
        }

        let root = window.layer
        func allLayers(_ layer: CALayer) -> [CALayer] { [layer] + (layer.sublayers ?? []).flatMap(allLayers) }
        func origin(_ layer: CALayer) -> CGPoint {
            let from = layer.presentation() ?? layer
            return from.convert(CGPoint.zero, to: root.presentation() ?? root)
        }
        /// 键帽大小（40 × 38）的图层里最左、最右的两个：面板钮与键盘钮。
        func endCaps() -> (left: CALayer, right: CALayer)? {
            let caps = allLayers(host.view.layer).filter {
                abs($0.bounds.width - MKeyCapMetrics.minWidth) < 0.6 && abs($0.bounds.height - MKeyCapMetrics.height) < 0.6
            }
            guard let left = caps.min(by: { origin($0).x < origin($1).x }),
                  let right = caps.max(by: { origin($0).x < origin($1).x }), left !== right else { return nil }
            return (left, right)
        }
        let caps = try XCTUnwrap(endCaps(), "没找到两端的键帽")
        let start = origin(caps.left).y
        XCTAssertEqual(origin(caps.right).y, start, accuracy: 1, "两端的键没在同一行")

        field.resignFirstResponder()
        controller.keyboardFocusChanged(false)
        var worst: CGFloat = 0
        var travelled: CGFloat = 0
        var samples: [String] = []
        var last = start
        for _ in 0..<220 {
            try await Task.sleep(for: .milliseconds(8))
            // 收起时右端多出回车键、图标也换了：每拍重新认一次两端。
            guard let now = endCaps() else { continue }
            let a = origin(now.left).y, b = origin(now.right).y
            worst = max(worst, abs(b - a))
            travelled = max(travelled, a - start)
            if abs(a - last) > 0.5 || abs(b - a) > 0.5, samples.count < 60 {
                samples.append(String(format: "%.0f/%.0f", a, b))
                last = a
            }
        }
        print("KEYBAR-FALL-REAL window=\(window.bounds.size) start=\(start) travelled=\(travelled) worstApart=\(worst) "
              + "left/right=\(samples.joined(separator: " "))")
        XCTAssertGreaterThan(travelled, 120, "键盘条没跟着键盘下去")
        XCTAssertLessThan(worst, 8, "键盘钮和面板钮错开了 \(worst)pt：没有一起落")
    }

    // MARK: - 真排版：第一屏

    private struct FirstScreen: CustomStringConvertible {
        /// 滚动区在窗口里的左右边。
        var scroll: ClosedRange<CGFloat>
        /// 滚动区里扫出来的键帽（左右边，渐隐的那一段可能读短几点）。
        var inScroll: [ClosedRange<CGFloat>]
        /// 滚动区右边固定的键（回车、键盘钮）。
        var pinnedTrailing: [ClosedRange<CGFloat>]
        var cellWidth: CGFloat
        /// 方向键块后面有没有多空的那一点（窄的一档没有）。
        var gapAfterArrows: Bool
        /// 键盘条那一行的下沿离窗口底边多远。
        var rowBottomGap: CGFloat

        /// 方向键块（滚动区里第三枚）按格宽算出来的右边。
        var arrowsEnd: CGFloat? { inScroll.count >= 3 ? inScroll[2].lowerBound + 4 * cellWidth : nil }
        /// 方向键块之后那枚（ctrl）的左边：块尾 + 间距 6（多空的话再加 4 + 6）。
        var ctrlStart: CGFloat? { arrowsEnd.map { $0 + (gapAfterArrows ? 16 : 6) } }

        var description: String {
            func r(_ range: ClosedRange<CGFloat>) -> String { "\(Int(range.lowerBound.rounded()))–\(Int(range.upperBound.rounded()))" }
            return "scroll=\(r(scroll)) keys=\(inScroll.map(r)) pinned=\(pinnedTrailing.map(r)) cell=\(cellWidth) "
                + "rowBottomGap=\(Int(rowBottomGap.rounded())) "
                + "arrowsEnd=\(arrowsEnd.map { String(format: "%.1f", $0) } ?? "-") "
                + "ctrlVisible=\(ctrlStart.map { String(format: "%.1f", scroll.upperBound - $0) } ?? "-")"
        }
    }

    private func findHorizontalScrollView(in view: UIView) -> UIScrollView? {
        // 滚动区的框会往下伸进底部安全区（键盘条不往下伸时有 34pt），只按「横着滚、不太高」认。
        if let scroll = view as? UIScrollView, scroll.bounds.height < 140, scroll.bounds.height > 30,
           scroll.contentSize.width > scroll.contentSize.height { return scroll }
        for sub in view.subviews { if let found = findHorizontalScrollView(in: sub) { return found } }
        return nil
    }

    /// `width` 为 nil：整块屏幕、开着安全区（键盘条贴底、让 Home 条与屏幕圆角，同真机）；否则是没有安全区、
    /// 没有屏幕圆角的探针窗口（只核键本身的排法）。
    private func firstScreen(width: CGFloat?, keyboardUp: Bool) async throws -> FirstScreen {
        let (controller, _) = MobileFakeTerminal.controller(.idle)
        let root = VStack(spacing: 0) {
            Color.clear
            TerminalKeyBar(controller: controller)
        }
        .background(Color.white)
        .environment(\.colorScheme, .light)
        .environment(\.mAccent, M.accent)
        let (window, host) = width.map {
            MobileProbeWindow.make(size: CGSize(width: $0, height: 400), rootView: root)
        } ?? MobileProbeWindow.make(placement: .visibleOnScreen, rootView: root)
        if width == nil { host.safeAreaRegions = .all }
        window.overrideUserInterfaceStyle = .light
        try await Task.sleep(for: .milliseconds(width == nil ? 800 : 300))
        if keyboardUp {
            // 键盘条只认「占屏的系统键盘」：按通知里的终点矩形判断（`MKeyBarKeyboard.coversScreen`）。
            let screen = window.screen
            let frame = CGRect(x: 0, y: screen.bounds.height - 336, width: screen.bounds.width, height: 336)
            NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: screen,
                                            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: frame])
        }
        try await Task.sleep(for: .milliseconds(300))
        host.view.layoutIfNeeded()
        CATransaction.flush()

        guard let scrollView = findHorizontalScrollView(in: host.view) else {
            func dump(_ view: UIView, _ depth: Int) -> [String] {
                let line = String(repeating: " ", count: depth) + "\(type(of: view)) \(view.convert(view.bounds, to: host.view))"
                return [line] + view.subviews.flatMap { dump($0, depth + 1) }
            }
            XCTFail("没找到键盘条的滚动区；窗口 \(window.bounds) 安全区 \(window.safeAreaInsets)\n"
                    + dump(host.view, 0).prefix(60).joined(separator: "\n"))
            throw XCTSkip("没找到滚动区")
        }
        let scrollFrame = scrollView.convert(scrollView.bounds, to: host.view)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        if let dir = ProcessInfo.processInfo.environment["UTERM_KEYBAR_SHOTS_DIR"], !dir.isEmpty {
            try image.pngData()?.write(to: URL(fileURLWithPath: dir)
                .appendingPathComponent("keybar-\(width.map { String(Int($0)) } ?? "screen")-\(keyboardUp ? "up" : "down").png"))
        }
        // 扫键帽上沿往下几点那一行：避开字（字形边缘在截图里有比底板还亮的像素，会把一枚键帽切成几段），
        // 也躲开圆角（圆角半径 9，往下 7 点时只往里收 0.2 点）。
        // 键帽那一行贴着滚动区的上沿（滚动区的框可能往下伸进了安全区，不能取它的中线）。
        let rowTop = scrollFrame.minY
        let rowHeight = MKeyCapMetrics.height + 2 * MKeyCapMetrics.verticalHitInset
        let runs = try darkRuns(in: image, y: rowTop + MKeyCapMetrics.verticalHitInset + 7)
        let inScroll = runs.filter { $0.lowerBound >= scrollFrame.minX - 0.5 && $0.lowerBound < scrollFrame.maxX }
        let pinned = runs.filter { $0.lowerBound >= scrollFrame.maxX }
        let barWidth = width ?? window.bounds.width - window.safeAreaInsets.left - window.safeAreaInsets.right
        return FirstScreen(scroll: scrollFrame.minX...scrollFrame.maxX, inScroll: inScroll, pinnedTrailing: pinned,
                           cellWidth: TerminalKeyBarLayout.arrowCellWidth(barWidth: barWidth),
                           gapAfterArrows: TerminalKeyBarLayout.gapBeforeGroup(at: 2),
                           rowBottomGap: host.view.bounds.height - (rowTop + rowHeight))
    }

    /// 沿第 y 行扫出和底色不同的连续段（键帽底板、键帽上的字都算）。
    private func darkRuns(in image: UIImage, y: CGFloat) throws -> [ClosedRange<CGFloat>] {
        let cg = try XCTUnwrap(image.cgImage)
        let width = cg.width
        var pixels = [UInt8](repeating: 0, count: width * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: &pixels, width: width, height: 1, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let row = Int(y.rounded(.down))
        // 只画第 row 行：整张图往下挪，让那一行落在 1 像素高的画布上。
        context.draw(cg, in: CGRect(x: 0, y: -(cg.height - 1 - row), width: cg.width, height: cg.height))
        var runs: [ClosedRange<CGFloat>] = []
        var start: Int?
        // 底色取这一行最左边那一点（键盘条的左边距里，是工作面的底色）；键帽底板只比它深几级灰。
        let background = (Int(pixels[0]), Int(pixels[1]), Int(pixels[2]))
        for x in 0..<width {
            let i = x * 4
            let dark = abs(Int(pixels[i]) - background.0) + abs(Int(pixels[i + 1]) - background.1)
                + abs(Int(pixels[i + 2]) - background.2) >= 4
            if dark, start == nil { start = x }
            if !dark, let s = start { runs.append(CGFloat(s)...CGFloat(x)); start = nil }
        }
        if let s = start { runs.append(CGFloat(s)...CGFloat(width)) }
        return runs
    }

    /// 402pt 宽、两端只留 10pt（探针窗口没有屏幕圆角）、键盘收着：第一屏正好是 esc、tab 与整块方向键，右边固定回车与键盘钮。
    /// 真机上贴着屏幕底边时两端还要让圆角，见 `testFirstScreenOnThisSimulatorScreenKeyboardDown`。
    func testIPhonePortraitKeyboardDownShowsAllArrows() async throws {
        defer { MobileProbeWindow.closeAll() }
        let screen = try await firstScreen(width: 402, keyboardUp: false)
        print("KEYBAR-FIRST-SCREEN width=402 keyboard=down \(screen)")
        XCTAssertEqual(screen.pinnedTrailing.count, 2, "回车 + 键盘钮")
        XCTAssertGreaterThanOrEqual(screen.inScroll.count, 3, "esc、tab、方向键块")
        let arrowsEnd = try XCTUnwrap(screen.arrowsEnd)
        XCTAssertLessThanOrEqual(arrowsEnd, screen.scroll.upperBound + 0.5, "第四个方向键要整个露出来")
    }

    /// 键盘弹着：不放回车，ctrl 露出大半。
    func testIPhonePortraitKeyboardUpHidesEnter() async throws {
        defer { MobileProbeWindow.closeAll() }
        let screen = try await firstScreen(width: 402, keyboardUp: true)
        print("KEYBAR-FIRST-SCREEN width=402 keyboard=up \(screen)")
        XCTAssertEqual(screen.pinnedTrailing.count, 1, "只剩键盘钮")
        let ctrlStart = try XCTUnwrap(screen.ctrlStart)
        XCTAssertGreaterThan(screen.scroll.upperBound - ctrlStart, 25, "ctrl 露出大半")
    }

    /// Duo 外屏竖握扣掉侧列（382pt）、键盘收着：方向键收到每格 30，整块露出来。
    func testDuoCoverKeyboardDownNarrowsArrows() async throws {
        defer { MobileProbeWindow.closeAll() }
        let screen = try await firstScreen(width: 382, keyboardUp: false)
        print("KEYBAR-FIRST-SCREEN width=382 keyboard=down \(screen)")
        XCTAssertEqual(screen.cellWidth, 30)
        XCTAssertFalse(screen.gapAfterArrows)
        XCTAssertEqual(screen.pinnedTrailing.count, 2, "回车 + 键盘钮")
        XCTAssertEqual(screen.inScroll[2].lowerBound - screen.inScroll[1].upperBound, 6, accuracy: 1,
                       "方向键块前面只有平常的间距")
        let arrowsEnd = try XCTUnwrap(screen.arrowsEnd)
        XCTAssertLessThanOrEqual(arrowsEnd, screen.scroll.upperBound + 0.5, "第四个方向键要整个露出来")
    }

    /// 整块屏幕、开着安全区（同真机）：键盘条两端还要让开屏幕下面两个圆角（`MKeyBarCornerClearance`），
    /// 比探针窗口里的第一屏短一截。只记读数，不设闸门：读数随模拟器机型变。
    /// 键盘弹着时键盘条在键盘上面、不贴屏幕圆角，两端只留平时的 10pt，读数同上面的探针窗口，所以只量收着的这一档。
    /// 键盘收着时键盘条只往下伸到两端不用额外让圆角为止（`MKeyBarBottomInset`）。iPhone 18 Pro（屏幕圆角 62、
    /// 底部安全区 34）一点都伸不了，两端仍让到 13pt；方向键块前后不多空，整块照样露出来。
    func testFirstScreenOnThisSimulatorScreenKeyboardDown() async throws {
        defer { MobileProbeWindow.closeAll() }
        let screen = try await firstScreen(width: nil, keyboardUp: false)
        let bounds = UIScreen.main.bounds
        print("KEYBAR-FIRST-SCREEN screen=\(Int(bounds.width))x\(Int(bounds.height)) keyboard=down \(screen)")
        XCTAssertEqual(screen.pinnedTrailing.count, 2, "回车 + 键盘钮")
        let arrowsEnd = try XCTUnwrap(screen.arrowsEnd)
        XCTAssertLessThanOrEqual(arrowsEnd, screen.scroll.upperBound + 0.5, "第四个方向键要整个露出来")
    }

    func testDuoCoverKeyboardUp() async throws {
        defer { MobileProbeWindow.closeAll() }
        let screen = try await firstScreen(width: 382, keyboardUp: true)
        print("KEYBAR-FIRST-SCREEN width=382 keyboard=up \(screen)")
        XCTAssertEqual(screen.pinnedTrailing.count, 1, "只剩键盘钮")
        let arrowsEnd = try XCTUnwrap(screen.arrowsEnd)
        XCTAssertLessThanOrEqual(arrowsEnd, screen.scroll.upperBound + 0.5, "方向键整块露出来")
    }
}
