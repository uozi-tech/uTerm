import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 底部安全区（Home 条那一截）不再整段空着（实机反馈：Duo 横握时 Code 标签页键盘条下面、会话列表下面
/// 各空出 34pt 一条）。
///
/// - 键盘条只在键帽下面留出够 Home 条用的一点，其余还给正文；
/// - 竖向列表照常滚进底部安全区（系统列表的样子），侧边那一列（Duo 的状态栏列）仍然裁掉。
@MainActor
final class MBottomSafeAreaTests: XCTestCase {
    /// 键盘条最下面那一行的下沿离窗口底边多远。
    private final class Probe {
        var rowFrame: CGRect = .zero
    }

    private struct KeyBarHarness: View {
        let probe: Probe
        /// 键盘条上面放一个输入框，用来弹真的系统键盘。
        var field: Binding<Bool>?

        var body: some View {
            VStack(spacing: 0) {
                if let field {
                    FocusField(focused: field)
                }
                Color.blue
                MKeyBar(panel: .constant(Int?.none), softKeyboardUp: .constant(false)) {
                    Color.red
                        .frame(width: MKeyCapMetrics.minWidth,
                               height: MKeyCapMetrics.height + 2 * MKeyCapMetrics.verticalHitInset)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { probe.rowFrame = $0 }
                } row: {
                    Color.green.frame(width: 40, height: MKeyCapMetrics.height)
                } trailing: {
                    Color.green.frame(width: 40, height: MKeyCapMetrics.height)
                } content: { _ in
                    EmptyView()
                }
            }
        }
    }

    /// 左端放一块 UIKit 视图当「键」：在视图树里找得到，能逐帧读它画在哪。
    private struct EndKeyMarker: UIViewRepresentable {
        static let tag = 4242
        var tag = EndKeyMarker.tag
        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.tag = tag
            view.backgroundColor = .red
            return view
        }
        func updateUIView(_ view: UIView, context: Context) {}
    }

    /// UIKit 的输入框：用例直接叫它成为 / 放弃第一响应者（终端视图就是这样弹、收键盘的；SwiftUI 的 `@FocusState`
    /// 收键盘时布局一步到位，量不出动画）。
    private struct UIKitField: UIViewRepresentable {
        static let tag = 4245
        func makeUIView(context: Context) -> UITextField {
            let field = UITextField()
            field.tag = Self.tag
            return field
        }
        func updateUIView(_ view: UITextField, context: Context) {}
    }

    /// 右端那枚键带着按压反馈（`MPressStyle` 的画面部分），`pressed` 由用例给：模拟「按着键盘钮、松手的同时键盘开始收」。
    private struct PressedEndKeyHarness: View {
        static let otherColor = Color(red: 1, green: 0, blue: 0)
        static let pressedColor = Color(red: 0, green: 0, blue: 1)
        static let insertedColor = Color(red: 0, green: 1, blue: 1)
        /// 键盘弹好后「按下」，键盘开始收的那一拍「松手」：和点键盘钮收键盘时一样，两件事落在同一次更新里。
        @State private var pressed = false
        @State private var softKeyboardUp = false

        var body: some View {
            VStack(spacing: 0) {
                UIKitField().frame(height: 44)
                    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                        pressed = true
                    }
                    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                        pressed = false
                    }
                Color.blue
                MKeyBar(panel: .constant(Int?.none), softKeyboardUp: $softKeyboardUp) {
                    // 两端都是 SwiftUI 自己画的色块（和真的键帽一样），按颜色在图层树里找。
                    Self.otherColor
                        .frame(width: MKeyCapMetrics.minWidth,
                               height: MKeyCapMetrics.height + 2 * MKeyCapMetrics.verticalHitInset)
                } row: {
                    Color.green.frame(width: 40, height: MKeyCapMetrics.height)
                } trailing: {
                    // 键盘收着时才有的那枚键（终端键盘条的固定回车）：键盘开始收的那一拍才出现。
                    if !softKeyboardUp {
                        Self.insertedColor
                            .frame(width: MKeyCapMetrics.minWidth,
                                   height: MKeyCapMetrics.height + 2 * MKeyCapMetrics.verticalHitInset)
                    }
                    Self.pressedColor
                        .frame(width: MKeyCapMetrics.minWidth,
                               height: MKeyCapMetrics.height + 2 * MKeyCapMetrics.verticalHitInset)
                        .modifier(MPressEffect(pressed: pressed))
                } content: { _ in
                    EmptyView()
                }
            }
        }
    }

    /// 和终端的键盘条一样：软键盘弹着时右端少一个固定键（回车），中间的滚动区跟着变宽。
    /// `rowWidth` 取在两者之间：那个键在时内容溢出（右边渐隐），键一没就放得下（不渐隐）——Duo 展开时终端的
    /// 键盘条正好是这样，渐隐的开关在键盘升起途中翻转。
    private struct RisingKeyBarHarness: View {
        var focused: Bool
        var rowWidth: CGFloat = 40
        @State private var softKeyboardUp = false

        var body: some View {
            VStack(spacing: 0) {
                FocusField(focused: .constant(focused))
                Color.blue
                MKeyBar(panel: .constant(Int?.none), softKeyboardUp: $softKeyboardUp) {
                    EndKeyMarker()
                        .frame(width: MKeyCapMetrics.minWidth,
                               height: MKeyCapMetrics.height + 2 * MKeyCapMetrics.verticalHitInset)
                } row: {
                    Color.green.frame(width: rowWidth, height: MKeyCapMetrics.height)
                } trailing: {
                    if !softKeyboardUp { Color.orange.frame(width: 40, height: MKeyCapMetrics.height) }
                    Color.green.frame(width: 40, height: MKeyCapMetrics.height)
                } content: { _ in
                    EmptyView()
                }
            }
        }
    }

    private struct FocusField: View {
        @Binding var focused: Bool
        @FocusState private var focus: Bool
        @State private var text = ""

        var body: some View {
            TextField("", text: $text)
                .focused($focus)
                .frame(height: 44)
                .onChange(of: focused, initial: true) { _, value in focus = value }
        }
    }

    private func keyBarBottomGap(bottomInset: CGFloat) async throws -> CGFloat {
        defer { MobileProbeWindow.closeAll() }
        let probe = Probe()
        let size = CGSize(width: 600, height: 400)
        let (window, hosting) = MobileProbeWindow.make(
            size: size, placement: .visibleOnScreen, isolateHost: true,
            rootView: KeyBarHarness(probe: probe))
        hosting.safeAreaRegions = .container
        hosting.additionalSafeAreaInsets.bottom = bottomInset - window.safeAreaInsets.bottom
        hosting.view.setNeedsLayout()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(hosting.view.safeAreaInsets.bottom, bottomInset, accuracy: 0.5, "没设上底部安全区")
        XCTAssertGreaterThan(probe.rowFrame.height, 0, "没量到键盘条")
        return size.height - probe.rowFrame.maxY
    }

    func testKeyBarReclaimsMostOfTheHomeIndicatorInset() async throws {
        let gap = try await keyBarBottomGap(bottomInset: 34)
        XCTAssertEqual(gap, MKeyBarBottomInset.kept, accuracy: 0.5,
                       "键盘条下面只留 \(MKeyBarBottomInset.kept)pt，实际 \(gap)pt")
    }

    func testKeyBarKeepsTheSmallerInsetAsIs() async throws {
        let gap = try await keyBarBottomGap(bottomInset: 6)
        XCTAssertEqual(gap, 6, accuracy: 0.5, "安全区比要留的还小时照安全区留")
    }

    // MARK: - 文件页底栏

    private struct FilesFooterHarness: View {
        let probe: Probe
        var body: some View {
            VStack(spacing: 0) {
                Color.blue
                FilesFooterBar(count: 38, onUpload: {}, onRowFrame: { probe.rowFrame = $0 })
            }
        }
    }

    /// 文件页底栏按钮那一行的下沿离窗口底边多远。
    private func filesFooterBottomGap(bottomInset: CGFloat) async throws -> CGFloat {
        defer { MobileProbeWindow.closeAll() }
        let probe = Probe()
        let size = CGSize(width: 600, height: 400)
        let (window, hosting) = MobileProbeWindow.make(
            size: size, placement: .visibleOnScreen, isolateHost: true,
            rootView: FilesFooterHarness(probe: probe).environment(\.mAccent, M.accent))
        hosting.safeAreaRegions = .container
        hosting.additionalSafeAreaInsets.bottom = bottomInset - window.safeAreaInsets.bottom
        hosting.view.setNeedsLayout()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(hosting.view.safeAreaInsets.bottom, bottomInset, accuracy: 0.5, "没设上底部安全区")
        XCTAssertGreaterThan(probe.rowFrame.height, 0, "没量到底栏")
        return size.height - probe.rowFrame.maxY
    }

    /// 2026-11-30 Duo 截图：文件页底栏下面空着 Home 条那一整截（键盘条早就收回了，底栏没有）。
    func testFilesFooterReclaimsMostOfTheHomeIndicatorInset() async throws {
        let gap = try await filesFooterBottomGap(bottomInset: 34)
        XCTAssertEqual(gap, FilesFooterBar.verticalPadding + MKeyBarBottomInset.kept, accuracy: 0.5,
                       "底栏按钮下面只留边距 + \(MKeyBarBottomInset.kept)pt，实际 \(gap)pt")
    }

    func testFilesFooterKeepsTheSmallerInsetAsIs() async throws {
        let gap = try await filesFooterBottomGap(bottomInset: 6)
        XCTAssertEqual(gap, FilesFooterBar.verticalPadding + 6, accuracy: 0.5, "安全区比要留的还小时照安全区留")
    }

    // MARK: - 快捷命令详情的底栏

    /// 2026-12-14 Duo 截图：快捷命令详情「并行运行」那一行下面空着 Home 条那一整截（标签栏在侧边，底下没有别的东西）。
    func testCommandDetailActionBarReclaimsMostOfTheHomeIndicatorInset() async throws {
        defer { MobileProbeWindow.closeAll() }
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        let cmd = try XCTUnwrap(try container.mainContext.fetch(FetchDescriptor<QuickCommand>()).first)
        let probe = Probe()
        let size = CGSize(width: 600, height: 400)
        let (window, hosting) = MobileProbeWindow.make(
            size: size, placement: .visibleOnScreen, isolateHost: true,
            rootView: QuickCommandDetailView(cmd: cmd, onActionRowFrame: { probe.rowFrame = $0 })
                .environment(MobileStore())
                .environment(\.mAccent, M.accent)
                .modelContainer(container))
        hosting.safeAreaRegions = .container
        hosting.additionalSafeAreaInsets.bottom = 34 - window.safeAreaInsets.bottom
        hosting.view.setNeedsLayout()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(hosting.view.safeAreaInsets.bottom, 34, accuracy: 0.5, "没设上底部安全区")
        XCTAssertGreaterThan(probe.rowFrame.height, 0, "没量到底栏")
        let gap = size.height - probe.rowFrame.maxY
        XCTAssertEqual(gap, 12 + MKeyBarBottomInset.kept, accuracy: 0.5,
                       "按钮下面只留边距 + \(MKeyBarBottomInset.kept)pt，实际 \(gap)pt")
    }

    /// 真弹系统键盘：键盘条整个在键盘上面（实机反馈：键盘弹起时键盘条躲到了键盘后面）。
    /// 模拟器接着硬件键盘时不弹，跳过（到真机上跑）。
    func testKeyBarStaysAboveTheSoftwareKeyboard() async throws {
        defer { MobileProbeWindow.closeAll() }
        final class KeyboardBox: @unchecked Sendable { var frame: CGRect = .zero }
        let keyboard = KeyboardBox()
        let observer = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
            keyboard.frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let probe = Probe()
        var focused = false
        let binding = Binding(get: { focused }, set: { focused = $0 })
        let (window, hosting) = MobileProbeWindow.make(placement: .visibleOnScreen, isolateHost: true,
                                                       rootView: KeyBarHarness(probe: probe, field: binding))
        hosting.safeAreaRegions = .all
        try await Task.sleep(for: .milliseconds(400))
        let restingGap = window.bounds.height - probe.rowFrame.maxY
        XCTAssertLessThan(restingGap, max(window.safeAreaInsets.bottom, MKeyBarBottomInset.kept) + 0.5,
                          "没键盘时照常往 Home 条那一截伸")
        hosting.rootView = KeyBarHarness(probe: probe, field: .constant(true))
        for _ in 0..<30 where keyboard.frame.height == 0 { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(900))
        let covered = keyboard.frame.intersection(window.screen.bounds)
        guard covered.height > 120 else { throw XCTSkip("没弹软键盘（模拟器接着硬件键盘）：到真机上跑") }
        let row = window.convert(probe.rowFrame, from: nil)
        print("KEYBAR-KEYBOARD keyboard=\(covered) row=\(row)")
        XCTAssertLessThanOrEqual(row.maxY, window.convert(covered, from: nil).minY + 0.5, "键盘条被键盘挡住了")
    }

    /// 键盘条跟着系统键盘升起时，中间能滚的那一排和两端固定的键一起动。
    /// 用户录屏（Duo，2026-12-07）：两端的键跟着键盘滑上去，中间那一排一步跳到了终点——滚动区上挂了 `.mask`
    /// 做边缘渐隐，带遮罩的滚动区不跟这段动画。逐帧读两者在屏幕上的位置（presentation layer），全程不能错开。
    func testScrollRowMovesInStepWithTheEndKeysAsTheKeyboardRises() async throws {
        try await assertScrollRowMovesInStep(rowWidth: 40)
    }

    /// 同上，但内容宽度卡在「固定键在时溢出、不在时放得下」之间：边缘渐隐在键盘升起途中由有变无。
    /// Duo 真机实测（2026-12-07）：真的终端键盘条里中间那一排第一帧就在终点（343），键盘条从 604 滑到 343。
    func testScrollRowMovesInStepWhenTheEdgeFadeFlipsMidway() async throws {
        // 两端各占约 61pt（边距 + 一个键 + 间距），多一个固定键再占 46pt。
        let width = UIScreen.main.bounds.width - 122 - 23
        try await assertScrollRowMovesInStep(rowWidth: width)
    }

    private func assertScrollRowMovesInStep(rowWidth: CGFloat) async throws {
        defer { MobileProbeWindow.closeAll() }
        final class KeyboardBox: @unchecked Sendable { var frame: CGRect = .zero }
        let keyboard = KeyboardBox()
        let observer = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
            keyboard.frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let (window, hosting) = MobileProbeWindow.make(placement: .visibleOnScreen, isolateHost: true,
                                                       rootView: RisingKeyBarHarness(focused: false, rowWidth: rowWidth))
        hosting.safeAreaRegions = .all
        try await Task.sleep(for: .milliseconds(500))

        func allViews(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(allViews) }
        /// 在屏幕上的位置：沿 presentation 树换算到窗口，动画中途读到的是此刻画出来的位置。
        func screenY(_ layer: CALayer) -> CGFloat {
            let from = layer.presentation() ?? layer
            return from.convert(CGPoint.zero, to: window.layer.presentation() ?? window.layer).y
        }
        let scroll = try XCTUnwrap(allViews(hosting.view).compactMap { $0 as? UIScrollView }.first, "没找到滚动区")
        let endKey = try XCTUnwrap(hosting.view.viewWithTag(EndKeyMarker.tag), "没找到左端的键").layer
        let restingOffset = screenY(scroll.layer) - screenY(endKey)
        let start = screenY(endKey)

        hosting.rootView = RisingKeyBarHarness(focused: true, rowWidth: rowWidth)
        var worst: CGFloat = 0
        var travelled: CGFloat = 0
        var samples: [String] = []
        var last = start
        for _ in 0..<220 {
            try await Task.sleep(for: .milliseconds(8))
            let end = screenY(endKey), middle = screenY(scroll.layer)
            worst = max(worst, abs(middle - end - restingOffset))
            travelled = max(travelled, start - end)
            if abs(end - last) > 0.5, samples.count < 60 {
                samples.append(String(format: "%.0f/%.0f", end, middle - restingOffset))
                last = end
            }
        }
        let covered = keyboard.frame.intersection(window.screen.bounds)
        guard covered.height > 120 else { throw XCTSkip("没弹软键盘（模拟器接着硬件键盘）：到真机上跑") }
        print("KEYBAR-RISE rowWidth=\(rowWidth) scroll=\(scroll.bounds.width)/\(scroll.contentSize.width) start=\(start) travelled=\(travelled) worstApart=\(worst) "
              + "end/middle=\(samples.joined(separator: " "))")
        XCTAssertGreaterThan(travelled, 120, "键盘条没跟着键盘上去")
        XCTAssertLessThan(worst, 8, "中间那一排和两端的键错开了 \(worst)pt：没有一起动")
    }

    /// 点键盘钮收起键盘：松手（按压反馈复位）和键盘开始收是同一拍，键盘钮要和别的键一起落下去。
    /// 用户实测（Duo，2026-12-07）：键盘收起时键盘钮比其他键降得慢——按压反馈的 `.animation(value:)` 把这一拍里
    /// 这枚键的位置变化也接了过去，走的是按压的弹簧而不是键盘那段动画。
    func testPressedEndKeyFallsInStepWithTheOthersAsTheKeyboardHides() async throws {
        defer { MobileProbeWindow.closeAll() }
        final class KeyboardBox: @unchecked Sendable { var frame: CGRect = .zero }
        let keyboard = KeyboardBox()
        let observer = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
            keyboard.frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let (window, hosting) = MobileProbeWindow.make(
            placement: .visibleOnScreen, isolateHost: true,
            rootView: PressedEndKeyHarness())
        hosting.safeAreaRegions = .all
        try await Task.sleep(for: .milliseconds(400))
        let field = try XCTUnwrap(hosting.view.viewWithTag(UIKitField.tag) as? UITextField, "没找到输入框")
        field.becomeFirstResponder()
        for _ in 0..<30 where keyboard.frame.height == 0 { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(900))
        guard keyboard.frame.intersection(window.screen.bounds).height > 120 else {
            throw XCTSkip("没弹软键盘（模拟器接着硬件键盘）：到真机上跑")
        }
        try await Task.sleep(for: .milliseconds(500))

        func screenY(_ layer: CALayer) -> CGFloat {
            let from = layer.presentation() ?? layer
            return from.convert(CGPoint.zero, to: window.layer.presentation() ?? window.layer).y
        }
        func allLayers(_ layer: CALayer) -> [CALayer] { [layer] + (layer.sublayers ?? []).flatMap(allLayers) }
        func layer(red: CGFloat, green: CGFloat = 0, blue: CGFloat) -> CALayer? {
            allLayers(hosting.view.layer).first { layer in
                guard abs(layer.bounds.width - MKeyCapMetrics.minWidth) < 1,
                      let c = layer.backgroundColor?.components, c.count >= 3 else { return false }
                return abs(c[0] - red) < 0.05 && abs(c[1] - green) < 0.05 && abs(c[2] - blue) < 0.05
            }
        }
        let other = try XCTUnwrap(layer(red: 1, blue: 0), "没找到左端的键")
        let pressedKey = try XCTUnwrap(layer(red: 0, blue: 1), "没找到右端的键")
        XCTAssertNil(layer(red: 0, green: 1, blue: 1), "键盘弹着时不该有那枚固定键")
        let resting = screenY(pressedKey) - screenY(other)
        let start = screenY(other)

        // 松手，同一拍键盘开始收。
        field.resignFirstResponder()
        var worst: CGFloat = 0
        var travelled: CGFloat = 0
        var samples: [String] = []
        var last = start
        // 新出现的那枚键：一出现就该在正往下走的键盘条里，不是先到终点等着（Duo 录屏：回车键一出现就在底下）。
        var insertedWorst: CGFloat = 0
        var insertedSeen = 0
        for _ in 0..<220 {
            try await Task.sleep(for: .milliseconds(8))
            let a = screenY(other), b = screenY(pressedKey)
            worst = max(worst, abs(b - a - resting))
            travelled = max(travelled, a - start)
            var c: CGFloat?
            if let inserted = layer(red: 0, green: 1, blue: 1) {
                c = screenY(inserted)
                insertedSeen += 1
                insertedWorst = max(insertedWorst, abs(c! - a))
            }
            if abs(a - last) > 0.5, samples.count < 60 {
                samples.append(String(format: "%.0f/%.0f/%@", a, b - resting, c.map { String(format: "%.0f", $0) } ?? "-"))
                last = a
            }
        }
        print("KEYBAR-FALL start=\(start) travelled=\(travelled) worstApart=\(worst) insertedWorst=\(insertedWorst) "
              + "other/pressed/inserted=\(samples.joined(separator: " "))")
        XCTAssertGreaterThan(travelled, 120, "键盘条没跟着键盘下去")
        XCTAssertLessThan(worst, 8, "按着的那枚键和别的键错开了 \(worst)pt：没有一起动")
        XCTAssertGreaterThan(insertedSeen, 0, "键盘收起后没出现那枚固定键")
        XCTAssertLessThan(insertedWorst, 8, "新出现的那枚键和别的键错开了 \(insertedWorst)pt：没跟着键盘条走")
    }

    func testReclaimRule() {
        func reclaimed(_ bottom: CGFloat, container: CGFloat? = nil) -> CGFloat {
            MKeyBarBottomInset.reclaimed(safeAreaBottom: bottom, containerBottom: container ?? bottom)
        }
        XCTAssertEqual(reclaimed(0), 0)
        XCTAssertEqual(reclaimed(34), 34 - MKeyBarBottomInset.kept)
        XCTAssertEqual(reclaimed(21), 21 - MKeyBarBottomInset.kept)
        XCTAssertEqual(reclaimed(4), 0)
        XCTAssertEqual(reclaimed(336, container: 34), 0, "软键盘弹着：不往键盘里伸")
        XCTAssertEqual(reclaimed(55, container: 34), 0, "外接键盘的快捷栏在下面：同样不伸")
    }

    // MARK: - 命中区

    /// 实机事故：命中区也换成上下伸出去的形状（`contentShape(MHorizontalClip())`）后，标签条、键盘条这类横向滚动区
    /// 接住了整屏上下所有的触摸，App 点不动、滚不动。
    ///
    /// 测试宿主里合成的触摸到不了 SwiftUI 的手势（全屏一个 `onTapGesture` 都不响应），UIKit 的 `hitTest` 又看不到
    /// SwiftUI 按命中形状分手势，所以这里守的是写法：`MHorizontalClip` 只许拿来裁画面。
    func testHorizontalClipIsNeverUsedAsHitShape() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("uTermMobile")
        // 真机上读不到 Mac 上的源码目录（#filePath 是编译时的路径）：在模拟器上守。
        guard FileManager.default.fileExists(atPath: root.path) else { throw XCTSkip("读不到源码目录（真机上跑）") }
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var scanned = 0
        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            scanned += 1
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = line.components(separatedBy: "//")[0]
                if code.contains("contentShape(MHorizontalClip") {
                    offenders.append("\(url.lastPathComponent):\(index + 1)")
                }
            }
        }
        XCTAssertGreaterThan(scanned, 50, "没扫到源码，路径可能不对：\(root.path)")
        XCTAssertEqual(offenders, [], "MHorizontalClip 上下伸出去 1 万点，拿它当命中区会吃掉整屏的触摸")
    }

    // MARK: - 竖向列表

    private struct ListHarness: View {
        var body: some View {
            ZStack {
                Color.white.ignoresSafeArea()
                ScrollView {
                    Color.red.frame(height: 3000)
                }
                .mKeepsScrollContentInSafeArea()
            }
        }
    }

    func testVerticalListScrollsIntoBottomInsetButStaysOutOfSideColumn() async throws {
        defer { MobileProbeWindow.closeAll() }
        let size = CGSize(width: 600, height: 400)
        let (window, hosting) = MobileProbeWindow.make(size: size, placement: .visibleOnScreen, isolateHost: true,
                                                       rootView: ListHarness())
        hosting.safeAreaRegions = .container
        hosting.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0,
                                                        bottom: 34 - window.safeAreaInsets.bottom,
                                                        right: 60 - window.safeAreaInsets.right)
        hosting.view.setNeedsLayout()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        let insets = hosting.view.safeAreaInsets
        XCTAssertEqual(insets.bottom, 34, accuracy: 0.5)
        XCTAssertEqual(insets.right, 60, accuracy: 0.5)

        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return format
        }()).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let homeStrip = try XCTUnwrap(redness(of: image, at: CGPoint(x: size.width / 3, y: size.height - 17)))
        let sideColumn = try XCTUnwrap(redness(of: image, at: CGPoint(x: size.width - 30, y: size.height / 2)))
        let body = try XCTUnwrap(redness(of: image, at: CGPoint(x: size.width / 3, y: size.height / 2)))
        XCTAssertTrue(body, "正文里该是列表内容")
        XCTAssertTrue(homeStrip, "列表内容该滚进底部安全区，不是空一条")
        XCTAssertFalse(sideColumn, "侧边那一列（Duo 的状态栏列）仍要裁掉")
    }

    /// 这一点是不是红的（列表内容）。
    private func redness(of image: UIImage, at point: CGPoint) -> Bool? {
        guard let cgImage = image.cgImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let x = Int(point.x * CGFloat(cgImage.width) / image.size.width)
        let y = Int(point.y * CGFloat(cgImage.height) / image.size.height)
        context.draw(cgImage, in: CGRect(x: -x, y: y - cgImage.height + 1, width: cgImage.width, height: cgImage.height))
        return pixel[0] > 200 && pixel[1] < 80 && pixel[2] < 80
    }
}
