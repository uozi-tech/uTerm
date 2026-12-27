import SwiftUI
import UIKit

/// 快捷面板上的一项。`hint` 是同一件事的快捷手势，用面板时顺带记住。
struct RemoteDesktopQuickItem: Identifiable {
    let id: String
    let symbol: String
    let title: LocalizedStringKey
    var hint: LocalizedStringKey?
    var active = false
    let action: () -> Void
}

/// 快捷面板此刻的样子：排着哪些功能，手指选中哪一项。
struct RemoteDesktopQuickPanelState {
    enum Outcome {
        case perform(RemoteDesktopQuickItem)
        case close
        /// 打开后没滑就松了手：留在屏幕上，改成点着选。
        case keep
    }

    let layout: RemoteQuickPanelLayout
    let items: [RemoteDesktopQuickItem]
    private(set) var selection: Int?
    /// 手指抬起了，面板留着点选。
    private(set) var pinned = false
    /// 选中过一项又滑回来的，抬手是取消；从来没选过的，抬手后面板留着。
    private var everSelected = false

    init(layout: RemoteQuickPanelLayout, items: [RemoteDesktopQuickItem]) {
        self.layout = layout
        self.items = items
    }

    /// 返回要不要震一下（换到了另一项）。
    mutating func move(to point: CGPoint) -> Bool {
        let next = layout.selection(at: point)
        guard !pinned, next != selection else { return false }
        selection = next
        if next != nil { everSelected = true }
        return next != nil
    }

    mutating func lift() -> Outcome {
        if let selection { return .perform(items[selection]) }
        guard !everSelected else { return .close }
        pinned = true
        return .keep
    }
}

/// 快捷面板：按住浮动胶囊呼出（2026-12-26 user 定只留这一种；试过双指往内，和别的手势混在一起，去掉了）。
/// 手指不离开屏幕，滑到哪一项哪一项亮起，抬手执行；没滑就松手则留在屏幕上点着选。
struct RemoteDesktopQuickPanel: View {
    let state: RemoteDesktopQuickPanelState
    let perform: (RemoteDesktopQuickItem) -> Void
    let close: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.32)
                .contentShape(Rectangle())
                .onTapGesture(perform: close)
                .accessibilityHidden(true)
            ForEach(Array(state.items.enumerated()), id: \.element.id) { index, item in
                let frame = state.layout.frame(index)
                row(item, selected: state.selection == index, direction: state.layout.direction, height: frame.height)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
            }
        }
        // 手指还按着时触摸归胶囊，面板只画；抬起了才接点按。
        .allowsHitTesting(state.pinned)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, close)
    }

    private func row(_ item: RemoteDesktopQuickItem, selected: Bool, direction: CGFloat, height: CGFloat) -> some View {
        let leading = direction > 0
        return Button { perform(item) } label: {
            HStack(spacing: 10) {
                if leading { icon(item, height: height) }
                VStack(alignment: leading ? .leading : .trailing, spacing: 1) {
                    Text(item.title).font(M.sans(14, weight: .semibold, upTo: M.barTextLimit)).foregroundStyle(.white)
                    if let hint = item.hint, height >= 40 {
                        Text(hint).font(M.sans(11, upTo: M.barTextLimit)).foregroundStyle(.white.opacity(0.75))
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, alignment: leading ? .leading : .trailing)
                if !leading { icon(item, height: height) }
            }
            .padding(.horizontal, 5)
            .padding(leading ? .trailing : .leading, 9)
            .frame(maxHeight: .infinity)
            .background { if selected { Capsule().fill(M.accent) } }
            .mRemoteGlass(in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(MPressStyle())
        .scaleEffect(selected ? 1.06 : 1, anchor: leading ? .leading : .trailing)
        .animation(.snappy(duration: 0.16), value: selected)
        .accessibilityAddTraits(item.active ? .isSelected : [])
    }

    private func icon(_ item: RemoteDesktopQuickItem, height: CGFloat) -> some View {
        let size = max(24, height - 10)
        return Image(systemName: item.symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(item.active ? AnyShapeStyle(M.accent) : AnyShapeStyle(.white.opacity(0.18)), in: Circle())
    }
}

/// 按住胶囊不动：到点报开始，之后手指走到哪、什么时候抬起。用系统的长按识别器：到点就取消胶囊上按钮的点按，
/// 一按下就滑走的归拖动。
struct RemoteDesktopHoldGesture: UIGestureRecognizerRepresentable {
    enum Phase { case began, moved, ended, cancelled }

    var isEnabled = true
    /// 位置是全局坐标。
    let onChange: (Phase, CGPoint) -> Void

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = 0.35
        recognizer.allowableMovement = 8
        recognizer.isEnabled = isEnabled
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    /// 按钮的点按、胶囊的拖动都等它判定失败再开始：松手快或一按就滑走时它当场失败，感觉不到等；
    /// 不这样排，里面的按钮和拖动总是先抢到触摸，按多久都呼不出来。
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { true }
    }

    func updateUIGestureRecognizer(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        // 正按着时不关：关掉会当场取消这次长按。
        if recognizer.isEnabled != isEnabled, isEnabled || recognizer.state == .possible { recognizer.isEnabled = isEnabled }
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        let point = context.converter.location(in: .global)
        switch recognizer.state {
        case .began: onChange(.began, point)
        case .changed: onChange(.moved, point)
        case .ended: onChange(.ended, point)
        case .cancelled, .failed: onChange(.cancelled, point)
        default: break
        }
    }
}
