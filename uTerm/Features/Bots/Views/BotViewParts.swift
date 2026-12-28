import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit

// bot 窗口与右侧面板还是 SwiftUI，这几样只有它们在用；迁成 AppKit 时一起去掉。

/// 图标按钮：悬停才有底。
struct WSIconButton: View {
    let systemName: String
    let help: String
    var selected = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13))
                .foregroundStyle(selected ? UD.accentInk : (hover ? UD.text : UD.text3))
                .frame(width: 28, height: 26)
                .background {
                    RoundedRectangle(cornerRadius: 6).fill(selected ? UD.accentTint : (hover ? UD.rowHover : .clear))
                }
        }
        .buttonStyle(.udPlain)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityLabel(Text(verbatim: help.split(separator: "（").first.map(String.init) ?? help))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// 两栏之间能拖的分隔线。
struct ColumnResizer: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    let sign: Double
    /// 松手。拖动中每个事件都写 `width`，持久化的那一份等这里再写。
    var onEnded: (() -> Void)? = nil

    @State private var startWidth: Double?
    @State private var hovering = false
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        let hot = hovering || startWidth != nil
        Rectangle().fill(UD.border).frame(width: 1)
            .overlay {
                Rectangle().fill(UD.accentInk).frame(width: 3).opacity(hot ? 1 : 0).animation(.easeOut(duration: 0.12), value: hot).allowsHitTesting(false)
            }
            .overlay {
                Rectangle()
                    .fill(Color.white.opacity(0.001))   // α>0 才接收鼠标
                    .frame(width: UD.Layout.dividerHitWidth)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .onHover { hovering = $0 }
                    // 全局坐标：分隔条自身随列宽移动，用 .local 会让列宽抖动。
                    .gesture(DragGesture(coordinateSpace: .global)
                        .onChanged { value in
                            if startWidth == nil { startWidth = width }
                            let delta = Double(value.translation.width) * sign * (layoutDirection == .rightToLeft ? -1 : 1)
                            width = min(range.upperBound, max(range.lowerBound, (startWidth ?? width) + delta))
                        }
                        .onEnded { _ in
                            startWidth = nil
                            onEnded?()
                        })
                    .accessibilityLabel(Text("调整列宽"))
                    .accessibilityAddTraits(.allowsDirectInteraction)
            }
            // 悬停的线与命中区都伸出布局的 1pt：提到兄弟视图之上，不被旁边带底色的栏盖掉半边。
            .zIndex(1)
    }
}

/// 表单里的一项：小标题在上。
struct FormField<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 11)).foregroundStyle(UD.text3)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 列表里选中那一行的底色。
enum AgentHistoryRowBackground {
    static var selected: Color { UD.fillSoft }
}

/// 输入框有焦点时截住 ⌘V：剪贴板上有文件 / 图片就交给 `onFiles`、不往输入框里粘；只有文字照常。
/// SwiftUI 的 `TextField` 自己处理粘贴（`onPasteCommand` 收不到），所以用本窗口的按键监听。
struct ConsolePasteAttachments: ViewModifier {
    let isActive: Bool
    let onFiles: ([URL]) -> Void
    @State private var monitor = Monitor()

    final class Monitor {
        var token: Any?
        var isActive = false
        var onFiles: ([URL]) -> Void = { _ in }
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                monitor.onFiles = onFiles
                guard monitor.token == nil else { return }
                let box = monitor
                box.token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    guard box.isActive,
                          event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                          event.charactersIgnoringModifiers?.lowercased() == "v",
                          let files = ConsolePasteboard.attachments(from: .general) else { return event }
                    box.onFiles(files)
                    return nil
                }
            }
            .onChange(of: isActive, initial: true) { _, active in monitor.isActive = active }
            .onDisappear {
                if let token = monitor.token { NSEvent.removeMonitor(token) }
                monitor.token = nil
            }
    }
}

/// 聊天上方的一行提示。
struct ConsoleBanner: View {
    let systemImage: String
    var tint: Color = UD.text3
    let text: String
    var actionTitle: String? = nil
    var action: () -> Void = {}
    /// 第二个按钮：不要。
    var otherTitle: String? = nil
    var other: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage).foregroundStyle(tint)
            Text(text).font(UD.caption).foregroundStyle(UD.text2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let otherTitle { UDButton(title: otherTitle, style: .secondary, height: 24, action: other) }
            if let actionTitle {
                UDButton(title: actionTitle, style: .secondary, height: 24, action: action)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        // 用分隔线和聊天分开，不铺灰底（2026-11-29 用户定：控制台里少用灰底，用线分区）。
        .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1) }
    }
}

private struct IconButtonHover: ViewModifier {
    let cornerRadius: CGFloat
    @State private var isHovering = false

    func body(content: Content) -> some View {
        content
            .foregroundStyle(isHovering ? UD.text : UD.text2)
            .background { RoundedRectangle(cornerRadius: cornerRadius).fill(isHovering ? UD.panelHover : .clear) }
            .onHover { isHovering = $0 }
    }
}

extension View {
    /// 小图标按钮：悬停时提亮图标、垫圆角底。
    func iconButtonHover(cornerRadius: CGFloat = 4) -> some View { modifier(IconButtonHover(cornerRadius: cornerRadius)) }
}
