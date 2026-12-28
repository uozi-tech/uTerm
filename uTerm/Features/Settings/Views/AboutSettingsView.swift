import AppKit
import SwiftUI
import UDesignKit

/// 设置 · 关于 tab。
///
/// 布局：
/// - 居中：ULogo(96) + "uTerm" wordmark (`u` 主色 + `Term` accent) + 版本字符串
/// - 底部：版权（年份自动取当年）
///
/// 版本号读 Info.plist 的 CFBundleShortVersionString + CFBundleVersion；
/// **读不到不回退**——以 Info.plist 为唯一来源，缺字段拼空串（"v ()"）。
struct AboutSettingsView: View {
    var body: some View { AppKitHost { AboutSettingsPage() } }

    // ─── 静态/纯函数：拼装版本与版权字符串 ───────────────────
    // 接受 [String: Any]? / Date 入参以便测试，无回退（spec 决定）。

    static var versionString: String {
        versionString(from: Bundle.main.infoDictionary)
    }

    static func versionString(from info: [String: Any]?) -> String {
        let short = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return "v\(short) (\(build))"
    }

    static var copyrightString: String {
        copyrightString(now: Date())
    }

    static func copyrightString(now: Date) -> String {
        let year = Calendar.current.component(.year, from: now)
        return String(localized: "© \(String(year)) 柚子星云科技（深圳）有限公司")
    }
}

private final class AboutSettingsPage: NSView {
    private let wordmark = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        let logo = NSHostingView(rootView: ULogo(size: 96))
        let version = UDLabel(AboutSettingsView.versionString, style: .code, color: UDNSColor.text3, lines: 1)
        let copyright = UDLabel(AboutSettingsView.copyrightString, style: .label, color: UDNSColor.text3.withAlphaComponent(0.7), lines: 1)
        let stack = NSStackView(views: [logo, wordmark, version])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.setCustomSpacing(20, after: logo)
        for view in [stack, copyright] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true
            view.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -64).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            copyright.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -56),
        ])
        // 强调色会变。
        observation = UDObservation { [weak self] in
            let font = UDNSFont.font(24, weight: .light)
            let text = NSMutableAttributedString(string: "u", attributes: [.font: font, .kern: -0.5, .foregroundColor: UDNSColor.text])
            text.append(NSAttributedString(string: "Term", attributes: [.font: font, .kern: -0.5, .foregroundColor: UDNSColor.accentInk]))
            self?.wordmark.attributedStringValue = text
        }
    }

    private var observation: UDObservation?

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
