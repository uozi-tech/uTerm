import AppKit
import UDesignKit

/// 设置窗口里一页：页头加各分组。接线见 `SettingsSectionView`。
class SettingsPage: SettingsSectionView {
    private let pageTitle: String
    private let pageSubtitle: String?
    private var page: UDSettingsPageView?

    init(title: String, subtitle: String? = nil) {
        pageTitle = title
        pageSubtitle = subtitle
        super.init()
    }

    override func install(_ sections: [NSView]) {
        let page = UDSettingsPageView(title: pageTitle, subtitle: pageSubtitle, sections: sections)
        self.page = page
        addSubview(page)
    }

    override func layout() {
        super.layout()
        page?.place(bounds)
    }
}

/// 常用控件与偏好、模型的接线。
extension SettingsSectionView {
    final func toggle(_ preference: Preference<Bool>) -> UDToggleView {
        toggle(get: { preference.value }, set: { preference.value = $0 })
    }

    final func toggle(get: @escaping @MainActor () -> Bool, set: @escaping @MainActor (Bool) -> Void) -> UDToggleView {
        let view = UDToggleView(isOn: get())
        // 拨完先按模型的值摆：要先验证身份、或注册失败的开关，没成之前留在原处。
        view.onChange = { [weak view] in
            set($0)
            view?.isOn = get()
        }
        observe { [weak view] in view?.isOn = get() }
        return view
    }

    final func segmented<Value: Hashable>(_ preference: Preference<Value>, _ options: [(value: Value, label: String)]) -> UDSegmentedView<Value> {
        let view = UDSegmentedView(selection: preference.value, options: options) { preference.value = $0 }
        observe { [weak view] in view?.selection = preference.value }
        return view
    }

    final func picker<Value: Hashable>(_ preference: Preference<Value>, _ options: [(value: Value, label: String)],
                                 menuWidth: CGFloat = 200) -> UDPickerView<Value> {
        let view = UDPickerView(selection: preference.value, options: options, menuWidth: menuWidth, menuAlignment: .trailing) {
            preference.value = $0
        }
        observe { [weak view] in view?.selection = preference.value }
        return view
    }

    final func number(_ preference: Preference<Int>, in range: ClosedRange<Int>, width: CGFloat, suffix: String) -> UDNumberFieldView {
        let view = UDNumberFieldView(value: preference.value, in: range, width: width, suffix: suffix) { preference.value = $0 }
        observe { [weak view] in view?.value = preference.value }
        return view
    }
}

extension UDButtonView {
    /// 点一下拷贝、两秒内显示「已拷贝」。
    static func copy(title: String = String(localized: "拷贝", comment: "拷贝到剪贴板的按钮"), style: Style = .secondary,
                     systemImage: String? = nil, _ text: @escaping @MainActor () -> String) -> UDButtonView {
        let button = UDButtonView(title, style: style, systemImage: systemImage)
        var reset: Task<Void, Never>?
        button.onPress = { [weak button] in
            Pasteboard.copy(text())
            button?.title = String(localized: "已拷贝")
            reset?.cancel()
            reset = Task {
                guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
                button?.title = title
            }
        }
        return button
    }
}

/// 卡片内居中展开的一块（二维码、核对码、确认），下面可带一句说明。
final class SettingsCenteredBlockView: NSView {
    init(_ views: [NSView], caption: String? = nil) {
        super.init(frame: .zero)
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.spacing = 10
        if let caption {
            let label = UDLabel(caption, style: .note, color: UDNSColor.text3, yieldsWidth: true)
            stack.addArrangedSubview(label)
        }
        for case let label as UDLabel in stack.arrangedSubviews { label.alignment = .center }
        fill(with: stack, insets: NSEdgeInsets(top: 16, left: UDSettingsMetrics.rowInset, bottom: 16, right: UDSettingsMetrics.rowInset))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

extension SettingsTone {
    var udTone: UDSettingsTone {
        switch self {
        case .muted: .muted
        case .neutral: .neutral
        case .active: .active
        case .warning: .warning
        case .success: .success
        case .danger: .danger
        }
    }
}
