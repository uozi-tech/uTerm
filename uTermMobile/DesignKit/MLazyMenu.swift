import SwiftUI
import UIKit

/// 点开那一刻才建菜单项的下拉菜单，给菜单项可能很多的地方用。
///
/// SwiftUI 的 `Menu`（`MMenu`）一挂上就把每一项连同图标都建好，不等点开：Code 页切换主机的菜单列着 100 台主机时，
/// 打开 Code 页最长一拍从 70 ms 变成 130 ms 以上（`WorkspaceCloseToHostsProbeTests`）。项少的菜单照旧用 `MMenu`。
struct MLazyMenu<MenuLabel: View>: View {
    /// 读屏念的名字与当前值。
    let title: String
    var value: String? = nil
    let items: @MainActor () -> [UIMenuElement]
    @ViewBuilder var label: MenuLabel
    @State private var pressed = false

    var body: some View {
        label
            .opacity(pressed ? 0.5 : 1)
            .accessibilityHidden(true)
            .overlay { MLazyMenuButton(title: title, value: value, items: items) { pressed = $0 } }
    }
}

/// 盖在标签上的透明按钮，菜单由它弹。
private struct MLazyMenuButton: UIViewRepresentable {
    let title: String
    let value: String?
    let items: @MainActor () -> [UIMenuElement]
    let onPress: (Bool) -> Void

    func makeUIView(context: Context) -> MLazyMenuUIButton { MLazyMenuUIButton() }

    func updateUIView(_ button: MLazyMenuUIButton, context: Context) {
        button.items = items
        button.onPress = onPress
        button.accessibilityLabel = title
        button.accessibilityValue = value
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MLazyMenuUIButton, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

final class MLazyMenuUIButton: UIButton {
    var items: @MainActor () -> [UIMenuElement] = { [] }
    var onPress: (Bool) -> Void = { _ in }

    init() {
        super.init(frame: .zero)
        showsMenuAsPrimaryAction = true
        isPointerInteractionEnabled = true
        // 往上弹时系统默认把顺序倒过来：固定成写的顺序。
        preferredMenuElementOrder = .fixed
        // `uncached`：每次点开都重新建，列的总是此刻的。
        menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in done(self?.items() ?? []) }])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { onPress(isHighlighted) } }
    }
}
