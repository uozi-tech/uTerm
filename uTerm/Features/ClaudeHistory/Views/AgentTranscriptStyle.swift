import SwiftUI
import UDesignKit

/// 两端排版上的差别（同 `HostAvatar` 按平台取默认值）：手机上字大一号、留够点按的高度、没有悬停（展开箭头常显）、
/// 长行横着滚（窄屏折行读不了日志）、只有气泡能长按拷贝（长按别的行会和滚动、选字打架）。
nonisolated struct AgentTranscriptStyle: Sendable {
    /// 比 Mac 大几号。
    var textBump: CGFloat
    /// 对话页标题行的标题。
    var titleSize: CGFloat
    /// 标题行下面的横条前面画图标、只排一行（Mac）；手机上不画图标、字多折两行。
    var bannerShowsIcon: Bool
    var columnPadding: CGFloat
    var topPadding: CGFloat
    var bottomAnchorHeight: CGFloat
    /// 可展开那一行的图标宽与图标后的间距；展开的内容缩进到标题文字下面（两者之和）。
    var iconWidth: CGFloat
    var lineSpacing: CGFloat
    var lineMinHeight: CGFloat?
    /// 行与行之间的空（工具调用、思考这些单行之间）。
    var rowSpacing: CGFloat
    /// 回答正文上下再多留的空：大段文字和夹在中间的工具调用行拉开，不贴着。
    var proseInset: CGFloat
    /// 换了说话的一方（你 ↔ Agent）时上面多空的。
    var turnGap: CGFloat
    /// 你说的话、回答的正文字号；nil = 跟外面的 `.font`（手机上是跟着「文字大小」的正文）。
    var proseFont: Font?
    /// 展开箭头只在悬停时出现（Mac）；手机上常显。
    var revealsChevronOnHover: Bool
    var bubbleInset: CGFloat
    var bubbleRadius: CGFloat
    var cardRadius: CGFloat
    /// 气泡、展开卡片的底色。
    var surface: Color
    /// 气泡、展开卡片只描一圈边、不垫灰底（Mac；2026-12-11 用户定：记录里的内容块不用灰底，用边框）。
    var outlinesBlocks: Bool
    /// 工具结果、命令输出的长行折行（Mac）；手机上横着滚。
    var wrapsLongLines: Bool
    /// 每一行（含工具组）都能右键拷贝（Mac）；手机上只有气泡长按拷贝。
    var copiesEveryRow: Bool
    var noticeLineLimit: Int
    /// 内容变高时（往后读了一页、新消息）读到末尾的就贴着底。手机上一直没设，靠 `AgentTranscriptTailFollow` 补滚。
    var anchorsGrowthToEnd: Bool

    var detailIndent: CGFloat { iconWidth + lineSpacing }

    /// 手机上跟着「文字大小」缩放（`Font.scaledSystem`），Mac 上同 `.system(size:)`。
    func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        #if os(macOS)
        // 常规字重的字（工具行、思考、提示）和正文一样细一档，见 `ReadingFont`。
        if weight == .regular { return ReadingFont.font(size: size + textBump) }
        #endif
        return .scaledSystem(size: size + textBump, weight: weight)
    }

    func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .scaledSystem(size: size + textBump, weight: weight, design: .monospaced)
    }

    #if os(macOS)
    // 正文 14（行高 21，见 `MarkdownStyle.transcript`）：照 Claude Code Desktop 的正文档（2026-12-12 用户定），
    // 拉丁字母的字重同它细一档（`ReadingFont`：SF 380，中文苹方常规；同日用户报偏粗，细体又太轻）。
    // 之前 13 读长回答太小、15 又显得大、14.5 偏松（2026-12-11 用户先后报）。工具行、思考大一号。
    // 圆角都放大一档（卡片 12、气泡 18），记录里的块不显得方正。
    static let platform = AgentTranscriptStyle(
        textBump: 1, titleSize: 13, bannerShowsIcon: true, columnPadding: 28, topPadding: 18, bottomAnchorHeight: 4,
        iconWidth: 16, lineSpacing: 8, lineMinHeight: nil, rowSpacing: 12, proseInset: 6, turnGap: 18,
        proseFont: ReadingFont.font(size: 14), revealsChevronOnHover: true,
        bubbleInset: 64, bubbleRadius: 18, cardRadius: 12, surface: UD.fillSoft, outlinesBlocks: true,
        wrapsLongLines: true, copiesEveryRow: true, noticeLineLimit: 2, anchorsGrowthToEnd: true)
    #else
    // 可展开那一行：最小高度 36 加上下各 4 的内边距，点按区 44pt。
    static let platform = AgentTranscriptStyle(
        textBump: 1, titleSize: 14.5, bannerShowsIcon: false, columnPadding: 16, topPadding: 14, bottomAnchorHeight: 2,
        iconWidth: 15, lineSpacing: 8, lineMinHeight: 36, rowSpacing: 8, proseInset: 0, turnGap: 12, proseFont: nil,
        revealsChevronOnHover: false,
        bubbleInset: 40, bubbleRadius: 16, cardRadius: 10, surface: UD.fillFaint, outlinesBlocks: false,
        wrapsLongLines: false, copiesEveryRow: false, noticeLineLimit: 3, anchorsGrowthToEnd: false)
    #endif
}
