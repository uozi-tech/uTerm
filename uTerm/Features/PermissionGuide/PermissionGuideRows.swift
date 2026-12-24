import AppKit
import SwiftUI
import UDesignKit

// 授权引导窗口（`PermissionGuideView`）的零件：分组、行、就地展开的步骤、标题栏与窗口定高。

enum PermissionGuideMetrics {
    static let windowWidth: CGFloat = 780
    /// 卡内左右边距。
    static let inset: CGFloat = 20
    static let columnSpacing: CGFloat = 32
    /// 总开关的下级项往里缩这么多。
    static let nestedInset: CGFloat = 14
    /// 行内按钮比标准 32 矮一档，行高由文字决定，不被按钮撑高。
    static let buttonHeight: CGFloat = 26
}

/// 一组：小标题 + 若干行。
struct PermissionGuideSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(UD.text3)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 16)
                .padding(.bottom, 2)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 一行：名称、可选的一句说明，右侧是开关、按钮或状态。
struct PermissionGuideRow<Trailing: View>: View {
    let title: String
    var hint: String?
    var nested = false
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(UD.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let hint {
                    Text(hint)
                        .font(.system(size: 11.5))
                        .foregroundStyle(UD.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .frame(minHeight: PermissionGuideMetrics.buttonHeight)
        .padding(.leading, nested ? PermissionGuideMetrics.nestedInset : 0)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// 行右侧的文字状态。检测中也只写字：本地网络在断网时会一直停在检测中，转圈会让整窗每帧重绘。
struct PermissionStateLabel: View {
    let text: String
    var isGranted = false

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(isGranted ? UD.success : UD.text3)
            .fixedSize()
    }
}

/// 某一行下面就地展开的说明与操作。
struct PermissionGuideNote<Content: View>: View {
    enum Tone { case muted, warning }
    var tone: Tone = .muted
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .font(.system(size: 12))
            .foregroundStyle(UD.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tone == .warning ? UD.caution.opacity(0.1) : UD.fillFaint)
            }
            .padding(.leading, PermissionGuideMetrics.nestedInset)
            .padding(.bottom, 6)
    }
}

/// 步骤里的一条：序号对齐，换行后文字不缩到序号下面。
struct PermissionGuideStep: View {
    let number: Int
    let text: LocalizedStringKey

    init(_ number: Int, _ text: LocalizedStringKey) {
        self.number = number
        self.text = text
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: "\(number).")
                .foregroundStyle(UD.text3)
                .monospacedDigit()
            Text(text)
        }
    }
}

extension PermissionKind {
    var title: String {
        switch self {
        case .notifications: String(localized: "通知", comment: "系统权限名称")
        case .localNetwork: String(localized: "本地网络", comment: "系统权限名称")
        case .screenCapture: String(localized: "屏幕录制", comment: "系统权限名称")
        case .control: String(localized: "键盘与鼠标", comment: "授权引导：允许远程操作这台 Mac 的键盘和鼠标")
        }
    }
}

extension View {
    /// 自绘标题栏、窗口高度随内容（`.windowResizability(.contentSize)`）时代替 `.ignoresSafeArea(.container, edges: .top)`。
    ///
    /// 窗口按「内容 + 顶部安全区」定高，内容却顶进了安全区，底下就会空出一条安全区高的白边（实测 32pt）。
    /// 把这段高度从底部扣回来，窗口正好等于内容。
    func contentSizedUnderTitleBar() -> some View {
        modifier(ContentSizedUnderTitleBar())
    }
}

/// 窗口底边低于可用区域时该挪到的 y；不用挪时为 nil。比可用区域还高时保住标题栏，不再往上顶。
nonisolated func contentSizedWindowOriginY(frame: NSRect, visible: NSRect) -> CGFloat? {
    guard frame.minY < visible.minY else { return nil }
    let y = min(visible.minY, visible.maxY - frame.height)
    return y > frame.minY ? y : nil
}

private struct ContentSizedUnderTitleBar: ViewModifier {
    @State private var topInset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .padding(.bottom, -topInset)
            .ignoresSafeArea(.container, edges: .top)
            .background { TitleBarHeightReader { topInset = $0 } }
    }
}

/// 从窗口读标题栏高度（`frame` 减 `contentLayoutRect`），不从 SwiftUI 几何量。
///
/// 在这个视图上量 `safeAreaInsets.top` 是自指的：底部扣回 t 之后量到的是 (标题栏 + t) / 2，
/// 每轮只把误差减半，要约 55 轮才收敛到 32；窗口一改尺寸读数又归零重来。真窗口里它一直收敛不完，
/// 主线程 100% 卡在 SwiftUI 更新里（授权引导窗口启动即弹，整个 app 卡死）。窗口的标题栏高度与内容无关，
/// 读一次就是终值。
private struct TitleBarHeightReader: NSViewRepresentable {
    let onChange: (CGFloat) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView(onChange: onChange) }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onChange = onChange
    }

    final class ReaderView: NSView {
        var onChange: (CGFloat) -> Void
        private var reported: CGFloat?
        private var observers: [NSObjectProtocol] = []

        init(onChange: @escaping (CGFloat) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            guard let window else { return }
            let names: [Notification.Name] = [
                NSWindow.didResizeNotification,
                NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
            ]
            observers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                }
            }
            report()
        }

        /// 内容变高（展开步骤、打开总开关）时窗口往下长，小屏上底栏会伸到程序坞下面：整窗上移到刚好露全。
        private func keepBottomVisible(_ window: NSWindow) {
            guard let visible = window.screen?.visibleFrame,
                  let y = contentSizedWindowOriginY(frame: window.frame, visible: visible) else { return }
            window.setFrameOrigin(NSPoint(x: window.frame.minX, y: y))
        }

        private func report() {
            guard let window else { return }
            if window.isVisible { DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window else { return }
                self.keepBottomVisible(window)
            } }
            let height = window.frame.height - window.contentLayoutRect.height
            guard height != reported else { return }
            reported = height
            // 不在 AppKit / SwiftUI 布局过程中改 SwiftUI 状态。
            DispatchQueue.main.async { [onChange] in onChange(height) }
        }
    }
}


/// 标题栏直接画在画布上：不铺底色、不画分隔线（分区方案 v3.3），和下面的内容卡靠底色差分开。
struct PermissionGuideTitleBar: View {
    var body: some View {
        Text("授权引导")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(UD.text)
            // 纯展示，不参与命中测试：否则会截走标题栏空白处的双击（缩放）/ 拖动。
            .allowsHitTesting(false)
            .frame(height: 38)
            .frame(maxWidth: .infinity)
            .background { WindowDragHandle(fill: WS.canvasNSColor) }
    }
}
