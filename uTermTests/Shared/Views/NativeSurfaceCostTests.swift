import AppKit
import SwiftUI
import UDesignKit
import XCTest
@testable import uTerm

/// 选主机的弹窗列表（`HostPickerList`）与多行编辑框（`PlainTextEditor`）的成本，和换掉的 SwiftUI 写法同轮对照。
///
/// 读数是主线程 CPU 时间：SwiftUI 的更新分在几轮主循环里做，墙钟还会被机器上别的编译拉长。
/// 绝对值只打印；闸门是「不随主机数 / 全文长度涨」和「比原写法便宜」。
@MainActor
final class NativeSurfaceCostTests: XCTestCase {
    private var windows: [NSWindow] = []

    private func closeAllWindows() {
        for window in windows {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        windows.removeAll()
    }

    private func mount(_ view: some View, size: NSSize) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(view.frame(width: size.width, height: size.height, alignment: .top)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                                      contentView: host, key: true, placement: .transparentOnScreen)
        windows.append(window)
        return host
    }

    /// 做一件事、把它引起的主循环都转完，返回主线程 CPU 毫秒。
    private func cost(settle: Double = 0.05, _ action: () -> Void) -> Double {
        let start = ProbeMetrics.threadCPUSeconds()
        action()
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        return (ProbeMetrics.threadCPUSeconds() - start) * 1000
    }

    // MARK: - 选主机

    @Observable final class Picked { var ids: Set<UUID> = [] }

    private static func refs(_ count: Int) -> [QuickCommandHostRef] {
        (0..<count).map { i in
            QuickCommandHostRef(id: UUID(), name: "host-\(i)", group: "group-\(i % 8)", username: "deploy",
                                host: "10.0.\(i / 256).\(i % 256)", port: 22)
        }
    }

    /// 改前快捷命令表单里那一段的拷贝：分组、行都是按钮，不懒。
    private struct LegacyChecklist: View {
        let refs: [QuickCommandHostRef]
        @Bindable var picked: Picked

        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(QuickCommandLogic.grouped(refs), id: \.group) { group in
                        let state = QuickCommandLogic.groupState(group.hosts, selected: picked.ids)
                        VStack(alignment: .leading, spacing: 0) {
                            Button {} label: {
                                HStack(spacing: 9) {
                                    box(state.some)
                                    Text(group.group.uppercased()).font(.system(size: 10.5, weight: .semibold))
                                    Spacer()
                                    Text(state.all ? "取消整组" : "选择整组").font(.system(size: 10.5))
                                }
                                .padding(.horizontal, 8).padding(.vertical, 6).contentShape(Rectangle())
                            }
                            .buttonStyle(.udPlain)
                            ForEach(group.hosts) { row($0) }
                        }
                    }
                }
                .padding(4)
            }
            .frame(maxHeight: 240)
        }

        private func box(_ on: Bool) -> some View {
            RoundedRectangle(cornerRadius: 4, style: .continuous).fill(on ? UD.accent : UD.fillMed)
                .overlay { if on { Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white) } }
                .frame(width: 16, height: 16)
        }

        private func row(_ host: QuickCommandHostRef) -> some View {
            let on = picked.ids.contains(host.id)
            return Button { picked.ids.formSymmetricDifference([host.id]) } label: {
                HStack(spacing: 10) {
                    box(on)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(host.name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(UD.text).lineLimit(1)
                        Text(host.endpoint).font(.system(size: 11, design: .monospaced)).foregroundStyle(UD.text4)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 7)
                .background { RoundedRectangle(cornerRadius: 6, style: .continuous).fill(on ? UD.accentSoft : .clear) }
                .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)
            .accessibilityAddTraits(on ? [.isSelected] : [])
        }
    }

    private struct NativeChecklist: View {
        let refs: [QuickCommandHostRef]
        @Bindable var picked: Picked
        var body: some View {
            HostPickerList(rows: HostPickerList.Row.grouped(refs, selectsGroups: true), kind: .multiple,
                           selected: picked.ids, maxHeight: 240,
                           onPick: { picked.ids.formSymmetricDifference([$0]) },
                           onToggleGroup: { picked.ids.formUnion($0) })
        }
    }

    private func pickerReading(_ label: String, refs: [QuickCommandHostRef], _ view: (Picked) -> AnyView) -> (open: Double, toggle: Double) {
        let picked = Picked()
        let host = mount(Color.clear, size: NSSize(width: 300, height: 260))
        _ = cost(settle: 0.2) {}
        let open = cost(settle: 0.2) { host.rootView = AnyView(view(picked).frame(width: 300)) }
        var toggles: [Double] = []
        for i in 0..<10 { toggles.append(cost { picked.ids.formSymmetricDifference([refs[i].id]) }) }
        let toggle = ProbeMetrics.percentile(toggles, 0.5)
        print(String(format: "[host-picker] %@ hosts=%d open-cpu=%.1fms toggle-cpu=%.2fms", label, refs.count, open, toggle))
        closeAllWindows()
        return (open, toggle)
    }

    func testHostPickerDoesNotScaleWithHosts() {
        defer { closeAllWindows() }
        var native: [Int: (open: Double, toggle: Double)] = [:]
        var legacy: [Int: (open: Double, toggle: Double)] = [:]
        _ = pickerReading("warmup", refs: Self.refs(10)) { AnyView(NativeChecklist(refs: Self.refs(10), picked: $0)) }
        for count in [20, 100, 500, 2_000] {
            let refs = Self.refs(count)
            legacy[count] = pickerReading("swiftui", refs: refs) { AnyView(LegacyChecklist(refs: refs, picked: $0)) }
            native[count] = pickerReading("native", refs: refs) { AnyView(NativeChecklist(refs: refs, picked: $0)) }
        }
        XCTAssertLessThan(native[2_000]!.open, legacy[2_000]!.open / 4)
        XCTAssertLessThan(native[2_000]!.toggle, legacy[2_000]!.toggle / 2)
    }

    // MARK: - 编辑框

    @Observable final class Draft { var text = "" }

    private struct LegacyEditor: View {
        @Bindable var draft: Draft
        var body: some View { TextEditor(text: $draft.text).font(.system(size: 13)).scrollContentBackground(.hidden) }
    }

    private struct LegacyGrowing: View {
        @Bindable var draft: Draft
        var body: some View {
            TextField("", text: $draft.text, axis: .vertical).textFieldStyle(.plain).font(.system(size: 12.5)).lineLimit(1...8)
        }
    }

    private struct NativeEditor: View {
        @Bindable var draft: Draft
        var lines: ClosedRange<Int>?
        var body: some View { PlainTextEditor(text: $draft.text, font: .systemFont(ofSize: 13), textColor: UD.text, lines: lines) }
    }

    private func script(_ bytes: Int) -> String {
        var text = ""
        var line = 0
        while text.utf8.count < bytes {
            text += "echo \"step \(line)\" && systemctl restart worker-\(line)@prod.service || exit 1\n"
            line += 1
        }
        return String(text.prefix(bytes))
    }

    private func keystroke(_ label: String, bytes: Int, _ view: (Draft) -> AnyView) throws -> Double {
        let draft = Draft()
        draft.text = script(bytes)
        let host = mount(view(draft), size: NSSize(width: 360, height: 220))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let window = try XCTUnwrap(host.window)
        let target = try XCTUnwrap(Self.first(in: host) { $0 is NSTextView || ($0 as? NSTextField)?.isEditable == true })
        window.makeFirstResponder(target)
        let editor = try XCTUnwrap((target as? NSTextView) ?? (target as? NSTextField)?.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        var samples: [Double] = []
        for _ in 0..<12 { samples.append(cost { editor.insertText("a", replacementRange: editor.selectedRange()) }) }
        XCTAssertEqual(draft.text.utf8.count, bytes + 12, "\(label)：按键没回到绑定")
        let p50 = ProbeMetrics.percentile(samples, 0.5)
        print(String(format: "[mac-key] %@ bytes=%d cpu-p50=%.2fms", label, bytes, p50))
        closeAllWindows()
        return p50
    }

    private static func first(in root: NSView, where match: (NSView) -> Bool) -> NSView? {
        if match(root) { return root }
        for child in root.subviews { if let found = first(in: child, where: match) { return found } }
        return nil
    }

    func testKeystrokeDoesNotScaleWithTextLength() throws {
        defer { closeAllWindows() }
        var legacy = 0.0
        var native = 0.0
        for bytes in [200, 10_000, 100_000] {
            legacy = try keystroke("TextEditor", bytes: bytes) { AnyView(LegacyEditor(draft: $0)) }
            native = try keystroke("native", bytes: bytes) { AnyView(NativeEditor(draft: $0)) }
            _ = try keystroke("TextField-vertical", bytes: bytes) { AnyView(LegacyGrowing(draft: $0)) }
            _ = try keystroke("native-growing", bytes: bytes) { AnyView(NativeEditor(draft: $0, lines: 1...8)) }
        }
        XCTAssertLessThan(native, legacy / 2, "100 KB 时一键要比 TextEditor 便宜得多")
    }

    // MARK: - 行为

    /// 外面改绑定写得回去；自己打的字不写回（否则光标会跳）；随内容长高到上限为止。
    func testEditorSyncsAndGrows() throws {
        defer { closeAllWindows() }
        let draft = Draft()
        draft.text = "one"
        let host = mount(NativeEditor(draft: draft, lines: 1...4), size: NSSize(width: 300, height: 300))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let editor = try XCTUnwrap(Self.first(in: host) { $0 is NSTextView } as? NSTextView)
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        XCTAssertEqual(editor.string, "one")
        let line = TextHeadMeasure.lineHeight(.systemFont(ofSize: 13))
        XCTAssertEqual(scroll.frame.height, line, accuracy: 1)

        editor.setSelectedRange(NSRange(location: 1, length: 0))
        editor.insertText("X", replacementRange: editor.selectedRange())
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(draft.text, "oXne")
        XCTAssertEqual(editor.selectedRange().location, 2, "自己打的字不能让光标跳走")

        draft.text = (0..<40).map { "line \($0)" }.joined(separator: "\n")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(editor.string, draft.text)
        XCTAssertEqual(scroll.frame.height, line * 4, accuracy: 1)
    }

    /// 选中状态、整组、键盘与读屏都落在同一套动作上。
    func testHostPickerActions() throws {
        defer { closeAllWindows() }
        let refs = Self.refs(16)
        var picked: [UUID] = []
        var groups: [[UUID]] = []
        let host = mount(HostPickerList(rows: HostPickerList.Row.grouped(refs, selectsGroups: true), kind: .multiple,
                                        selected: [refs[0].id], maxHeight: 240,
                                        onPick: { picked.append($0) }, onToggleGroup: { groups.append($0) }),
                         size: NSSize(width: 300, height: 260))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let table = try XCTUnwrap(Self.first(in: host) { $0 is HostPickerTableView } as? HostPickerTableView)
        XCTAssertEqual(table.numberOfRows, 8 + 16)

        let group = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? HostPickerCell)
        let first = try XCTUnwrap(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? HostPickerCell)
        XCTAssertEqual(first.accessibilityRole(), .button)
        XCTAssertTrue(first.isAccessibilitySelected())
        XCTAssertFalse(group.isAccessibilitySelected(), "只选了一台，整组不算选中")
        XCTAssertTrue(first.accessibilityLabel()?.contains("deploy@10.0.0.0:22") == true)
        XCTAssertTrue(first.accessibilityPerformPress())
        XCTAssertTrue(group.accessibilityPerformPress())
        XCTAssertEqual(picked, [refs[0].id])
        XCTAssertEqual(groups, [[refs[0].id, refs[8].id]])

        let window = try XCTUnwrap(host.window)
        XCTAssertTrue(window.makeFirstResponder(table))
        XCTAssertEqual(table.selectedRow, 0)
        func press(_ characters: String, code: UInt16) throws {
            table.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
        try press(String(UnicodeScalar(NSDownArrowFunctionKey)!), code: 125)
        try press(String(UnicodeScalar(NSDownArrowFunctionKey)!), code: 125)
        try press(" ", code: 49)
        XCTAssertEqual(picked.last, refs[8].id)
    }
}
