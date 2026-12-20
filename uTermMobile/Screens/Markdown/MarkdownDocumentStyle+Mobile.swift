import SwiftUI
import UIKit

// 只有 iOS 用的几种样子，别的在共享的 `MarkdownDocumentStyle+Uses.swift`。

extension MarkdownDocumentStyle {
    /// 终端标签里的 Agent：正文 15 跟着「文字大小」放缩、行高 1.4 倍、一栏最宽 680、两边留 16。
    static var mobileAgent: Self {
        Self(bodySize: .scaled(15), lineHeight: 1.4, columnWidth: M.readableWidth, pagePadding: 16,
             headingScale: [24, 20, 18, 16, 15, 15].map { $0 / 15 }, colors: .document(on: UIColor(M.surface)))
    }

    /// 控制台计划卡片里的一段字（说明、详情、要发出的内容、Claude 的备注）。
    static func consoleCard(secondary: Bool = false) -> Self { transcript.inCard(secondary: secondary) }
}
