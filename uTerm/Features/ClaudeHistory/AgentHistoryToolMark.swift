import SwiftUI

/// 列表一行前面的工具标记：小圆角方块里一个字母（或一个系统图标），每种工具一种颜色。
/// 自己画，不用各家的商标图。两端共用这张表，各自画。
nonisolated struct AgentHistoryToolMark: Equatable, Sendable {
    nonisolated enum Glyph: Equatable, Sendable {
        case letter(String)
        case symbol(String)
    }

    let glyph: Glyph
    /// 方块的底色（sRGB）。字是白的：几种颜色都挑得够深，浅色、深色外观下白字都看得清。
    let red: Double
    let green: Double
    let blue: Double

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue) }

    static func of(_ tool: AgentHistoryTool) -> AgentHistoryToolMark {
        switch tool {
        case .claude: return AgentHistoryToolMark(glyph: .letter("C"), red: 0.80, green: 0.42, blue: 0.29)
        case .codex: return AgentHistoryToolMark(glyph: .letter("X"), red: 0.13, green: 0.50, blue: 0.40)
        case .antigravity: return AgentHistoryToolMark(glyph: .letter("A"), red: 0.33, green: 0.38, blue: 0.85)
        }
    }
}

/// 工具标记的位图缓存：共 3 种工具 × 2~3 个固定尺寸，底色（固定 sRGB）与白色字形不随深浅外观变化。
/// 滚动时每行复用缓存的 3× `CGImage`，免去每滚动进一行就新建连续圆角路径 + CoreText 文本节点 + 无障碍包装层。
@MainActor
private enum AgentHistoryToolBadgeCache {
    private struct Key: Hashable {
        let tool: AgentHistoryTool
        /// 量化到 0.5pt，避免浮点噪声产生重复条目。
        let halfPoints: Int
    }

    static let scale: CGFloat = 3
    private static var images: [Key: CGImage] = [:]

    static func image(for tool: AgentHistoryTool, size: CGFloat) -> CGImage? {
        guard size > 0 else { return nil }
        let key = Key(tool: tool, halfPoints: Int((size * 2).rounded()))
        if let cached = images[key] { return cached }
        let mark = AgentHistoryToolMark.of(tool)
        let content = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(mark.color)
            .frame(width: size, height: size)
            .overlay {
                switch mark.glyph {
                case .letter(let letter):
                    Text(verbatim: letter)
                        .font(.system(size: size * 0.62, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                case .symbol(let name):
                    Image(systemName: name)
                        .font(.system(size: size * 0.56, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
        let renderer = ImageRenderer(content: content)
        renderer.scale = scale
        guard let cgImage = renderer.cgImage else { return nil }
        images[key] = cgImage
        return cgImage
    }
}

#if os(macOS)
extension AgentHistoryToolMark {
    /// AppKit 里直接画的那一份。
    @MainActor
    static func image(_ tool: AgentHistoryTool, size: CGFloat) -> NSImage? {
        AgentHistoryToolBadgeCache.image(for: tool, size: size).map { NSImage(cgImage: $0, size: NSSize(width: size, height: size)) }
    }
}
#endif

/// 工具标记画出来的样子（`AgentHistoryToolMark`）。
struct AgentHistoryToolBadge: View {
    let tool: AgentHistoryTool
    var size: CGFloat = 16
    /// 是否自带常驻悬停提示。列表行本身在悬停时已展示含工具名的完整提示，行内关闭此项避免每行多挂一块 tooltip 区域。
    var showsHelp = true

    var body: some View {
        let badge = badgeView
        #if os(macOS)
        if showsHelp {
            badge.help(Text(verbatim: tool.displayName))
        } else {
            badge
        }
        #else
        badge
        #endif
    }

    @ViewBuilder
    private var badgeView: some View {
        if let cgImage = AgentHistoryToolBadgeCache.image(for: tool, size: size) {
            Image(cgImage, scale: AgentHistoryToolBadgeCache.scale, label: Text(verbatim: tool.displayName))
                .resizable()
                .frame(width: size, height: size)
        } else {
            let mark = AgentHistoryToolMark.of(tool)
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(mark.color)
                .frame(width: size, height: size)
                .overlay {
                    switch mark.glyph {
                    case .letter(let letter):
                        Text(verbatim: letter)
                            .font(.system(size: size * 0.62, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                    case .symbol(let name):
                        Image(systemName: name)
                            .font(.system(size: size * 0.56, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .accessibilityElement()
                .accessibilityLabel(Text(verbatim: tool.displayName))
        }
    }
}
