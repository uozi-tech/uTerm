import UDesignKit
// uTerm/Editor/Find/FindReplaceBar.swift
import SwiftUI

/// 悬浮在 editor 右上角的工具栏。spec §4.3。
struct FindReplaceBar: View {
    @Bindable var controller: FindReplaceController
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    controller.isReplaceShown.toggle()
                } label: {
                    Image(systemName: controller.isReplaceShown ? "chevron.down" : "chevron.forward")
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.udPlain)
                .udHelp(controller.isReplaceShown ? String(localized: "隐藏替换") : String(localized: "显示替换"))

                queryField
                toggleStrip
                matchCounter
                Button(action: onClose) {
                    Image(systemName: "xmark").frame(width: 16, height: 16)
                }
                .buttonStyle(.udPlain)
                .help("关闭（esc）")
                .accessibilityLabel("关闭")
                .keyboardShortcut(.escape, modifiers: [])
            }
            if controller.isReplaceShown {
                replaceRow
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(width: 360)
        .modifier(FindBarSurface())
    }

    private var queryField: some View {
        TextField("查找", text: $controller.query)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced))
            .padding(6)
            // 玻璃查找栏上的可编辑输入：overlay（浅色纯白 / 深色不透明深面），不透明保证
            // 默认无边框时字段轮廓仍清晰（inputBg 的微透白在玻璃上会糊掉）。
            .background { RoundedRectangle(cornerRadius: 3).fill(UD.overlay) }
            .overlay {
                RoundedRectangle(cornerRadius: 3)
                    .stroke(controller.errorMessage == nil ? Color.clear : UD.danger,
                            lineWidth: 1)
            }
            .help(controller.errorMessage ?? "")
            .onSubmit { controller.next() }
    }

    private var toggleStrip: some View {
        HStack(spacing: 2) {
            toggleButton(label: "Aa", name: String(localized: "区分大小写"), isOn: controller.options.caseSensitive) {
                let o = controller.options
                controller.options = .init(caseSensitive: !o.caseSensitive, regex: o.regex, wholeWord: o.wholeWord)
            }
            toggleButton(label: ".*", name: String(localized: "正则表达式"), isOn: controller.options.regex) {
                let o = controller.options
                controller.options = .init(caseSensitive: o.caseSensitive, regex: !o.regex, wholeWord: o.wholeWord)
            }
            toggleButton(label: "W", name: String(localized: "全词匹配"), isOn: controller.options.wholeWord) {
                let o = controller.options
                controller.options = .init(caseSensitive: o.caseSensitive, regex: o.regex, wholeWord: !o.wholeWord)
            }
        }
    }

    /// `label` 是按钮上的符号（不翻译），`name` 是读屏与悬停提示用的名字；开关状态经 `.isToggle` 报出去。
    private func toggleButton(label: String, name: String, isOn: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: label).font(.system(size: 11, weight: .medium))
                .frame(width: 22, height: 18)
                .foregroundStyle(isOn ? UD.accentInk : UD.text3)
                .background {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(isOn ? UD.accentTint : Color.clear)
                }
        }
        .buttonStyle(.udPlain)
        .udHelp(name)
        .accessibilityAddTraits(isOn ? [.isToggle, .isSelected] : .isToggle)
    }

    private var matchCounter: some View {
        Text(matchCounterText)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(UD.text3)
            .frame(minWidth: 60, alignment: .trailing)
    }

    private var matchCounterText: String {
        if controller.matches.isEmpty { return String(localized: "无结果") }
        return "\(controller.activeIndex + 1) / \(controller.matches.count)"
    }

    private var replaceRow: some View {
        HStack(spacing: 6) {
            Spacer().frame(width: 22)  // align with chevron column
            TextField("替换", text: $controller.replacement)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .padding(6)
                .background { RoundedRectangle(cornerRadius: 3).fill(UD.overlay) }
            Button {
                controller.replaceCurrent()
            } label: {
                Image(systemName: "arrow.turn.up.left").frame(width: 22, height: 18)
            }.buttonStyle(.udPlain).udHelp(String(localized: "替换"))
            Button {
                controller.replaceAll()
            } label: {
                Image(systemName: "text.badge.checkmark").frame(width: 22, height: 18)
            }.buttonStyle(.udPlain).help("全部替换（⌘↩）").accessibilityLabel("全部替换")
        }
    }
}

/// 工具栏的底：macOS 26 起是液态玻璃，macOS 15 上退回系统材质。
private struct FindBarSurface: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(in: .rect(cornerRadius: 4))
        } else {
            content.background(.regularMaterial, in: .rect(cornerRadius: 4))
        }
    }
}
