import SwiftUI
import UDesignKit

/// 两端排版上的差别（同 `HostAvatar` 按平台取默认值）：标题与横条的字号、一栏两边留的空、图标与卡片的尺寸。
nonisolated struct AgentTranscriptStyle: Sendable {
    /// 比 Mac 大几号。
    var textBump: CGFloat
    /// 对话页标题行的标题。
    var titleSize: CGFloat
    /// 标题行下面的横条前面画图标、只排一行（Mac）；手机上不画图标、字多折两行。
    var bannerShowsIcon: Bool
    /// 一栏两边至少留的空。
    var columnPadding: CGFloat
    /// 可展开那一行的图标宽与图标后的间距；展开的内容缩进到标题文字下面（两者之和）。
    var iconWidth: CGFloat
    var lineSpacing: CGFloat
    var cardRadius: CGFloat
    /// 过程：收起来的一行、展开后的一步、子代理里面的一步、常驻条的标题和一行各多高。
    var foldHeight: CGFloat, stepHeight: CGFloat, innerStepHeight: CGFloat, barHeight: CGFloat, barRowHeight: CGFloat
    /// 横条的底色。
    var surface: Color

    var detailIndent: CGFloat { iconWidth + lineSpacing }

    /// 手机上跟着「文字大小」缩放（`Font.scaledSystem`），Mac 上同 `.system(size:)`。
    func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        #if os(macOS)
        // 常规字重的字（工具行、思考、提示）和正文一样细一档，见 `ReadingFont`。
        if weight == .regular { return ReadingFont.font(size: size + textBump) }
        #endif
        return .scaledSystem(size: size + textBump, weight: weight)
    }

    #if os(macOS)
    static let platform = AgentTranscriptStyle(textBump: 1, titleSize: 13, bannerShowsIcon: true, columnPadding: 28,
                                               iconWidth: 16, lineSpacing: 8, cardRadius: 12, foldHeight: 28, stepHeight: 26, innerStepHeight: 24,
                                               barHeight: 32, barRowHeight: 30, surface: UD.fillSoft)
    #else
    static let platform = AgentTranscriptStyle(textBump: 1, titleSize: 14.5, bannerShowsIcon: false, columnPadding: 16,
                                               iconWidth: 15, lineSpacing: 8, cardRadius: 10, foldHeight: 36, stepHeight: 34, innerStepHeight: 32,
                                               barHeight: 40, barRowHeight: 38, surface: UD.fillFaint)
    #endif
}
