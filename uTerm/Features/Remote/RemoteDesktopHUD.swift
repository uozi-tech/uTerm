import SwiftUI
import UDesignKit

/// 远程桌面的性能 HUD：浮在画面一角，Mac 与 iOS 同一份。
///
/// iOS 只在完整模式用它，简单模式是工具栏上的读数条（`RemoteDesktopStatsStrip`）。
///
/// 点一下在简单（一行）与完整（曲线加明细）之间换；可以拖到画面上任何地方，位置记在本机。
/// 每秒变的读数只在这个视图里读：外壳读了它就会整个每秒重算，打开着的菜单跟着闪。
struct RemoteDesktopHUD: View {
    let session: RemoteDesktopSession
    @Binding var mode: RemoteDesktopHUDMode
    /// 没拖过时放在右上角，离画面四边这么远（让开对面的菜单栏、屏幕圆角、浮动工具栏）。拖动不受它限制。
    var insets = EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)

    @AppStorage(DefaultsKey.remoteDesktopHUDPosition) private var savedPosition: RemoteDesktopHUDPosition?
    /// 正在拖的位置，松手才写进偏好。
    @State private var draggedPosition: RemoteDesktopHUDPosition?
    /// 这一次拖动从哪里开始：手势的起点（认得出是不是新的一次，手势被系统打断时没有结束回调）与那时 HUD 的左上角。
    @State private var dragStart: (location: CGPoint, origin: CGPoint)?
    /// HUD 在画面里的框。
    @State private var hudFrame = CGRect.zero
    @Environment(\.layoutDirection) private var layoutDirection

    nonisolated private static let space = "RemoteDesktopHUD"

    var body: some View {
        GeometryReader { geometry in
            let content = session.hudContent
            HUDPlacement(position: draggedPosition ?? savedPosition, insets: insets,
                         defaultsToLeft: layoutDirection == .rightToLeft) {
                panel(content)
                    .environment(\.layoutDirection, layoutDirection)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { hudFrame = $0 }
                    .contentShape(Rectangle())
                    .onTapGesture { toggleDetail() }
                    .gesture(dragGesture(in: geometry.size))
                    #if os(macOS)
                    .contextMenu { RemoteDesktopHUDModePicker(mode: $mode).pickerStyle(.inline) }
                    .help(hint)
                    #endif
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: content.spokenText))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint(Text(verbatim: hint))
                    .accessibilityAction { toggleDetail() }
            }
            .coordinateSpace(.named(Self.space))
            // 位置按屏幕上的左右算，不随从右到左的界面翻转；面板里面照旧翻转。
            .environment(\.layoutDirection, .leftToRight)
        }
    }

    @ViewBuilder private func panel(_ content: RemoteDesktopHUDContent) -> some View {
        if mode == .full {
            // 横握又弹着键盘时放不下整块：先去掉曲线，再不够就退回一行。
            ViewThatFits(in: .vertical) {
                RemoteDesktopHUDFullPanel(content: content)
                RemoteDesktopHUDFullPanel(content: content, showsCharts: false)
                RemoteDesktopHUDSimplePanel(content: content)
            }
        } else {
            RemoteDesktopHUDSimplePanel(content: content)
        }
    }

    private var hint: String {
        mode == .full ? String(localized: "点按收起为一行") : String(localized: "点按显示曲线与明细")
    }

    private func toggleDetail() { mode = mode == .full ? .simple : .full }

    /// 用全局坐标：HUD 跟着位移走，用自己的坐标系会和手势互相牵动、来回抖。
    private func dragGesture(in container: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { draggedPosition = position(for: $0, in: container) }
            .onEnded { value in
                savedPosition = position(for: value, in: container)
                draggedPosition = nil
            }
    }

    private func position(for value: DragGesture.Value, in container: CGSize) -> RemoteDesktopHUDPosition {
        let start = dragStart?.location == value.startLocation ? dragStart?.origin ?? hudFrame.origin : hudFrame.origin
        dragStart = (value.startLocation, start)
        return RemoteDesktopHUDPosition(origin: CGPoint(x: start.x + value.translation.width,
                                                        y: start.y + value.translation.height),
                                        hud: hudFrame.size, container: container)
    }
}

/// 把 HUD 按它自己的大小放到位；没拖过时放右上角（从右到左的界面放左上角）。
private struct HUDPlacement: Layout {
    let position: RemoteDesktopHUDPosition?
    let insets: EdgeInsets
    let defaultsToLeft: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let hud = subviews.first else { return }
        let margin = RemoteDesktopHUDPosition.margin
        let height = bounds.height - (position == nil ? insets.top + insets.bottom : 2 * margin)
        let room = ProposedViewSize(width: max(0, bounds.width - 2 * margin), height: max(0, height))
        let size = hud.sizeThatFits(room)
        let origin = position?.origin(hud: size, container: bounds.size)
            ?? CGPoint(x: defaultsToLeft ? insets.leading : bounds.width - insets.trailing - size.width, y: insets.top)
        hud.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: room)
    }
}

extension Binding where Value == RemoteDesktopHUDMode {
    /// 开没开只管这一次（`shown`），简单还是完整记在偏好里（`expanded`）：关了再开还是上次那种。
    static func hud(shown: Binding<Bool>, expanded: Binding<Bool>) -> Self {
        Self(get: { shown.wrappedValue ? (expanded.wrappedValue ? .full : .simple) : .off },
             set: { mode in
                 shown.wrappedValue = mode != .off
                 if mode != .off { expanded.wrappedValue = mode == .full }
             })
    }
}

/// 菜单里的「性能读数」：不显示 / 简单 / 完整。
struct RemoteDesktopHUDModePicker: View {
    @Binding var mode: RemoteDesktopHUDMode

    var body: some View {
        Picker(selection: $mode) {
            ForEach(RemoteDesktopHUDMode.allCases) { Text(verbatim: $0.title).tag($0) }
        } label: {
            Label("性能读数", systemImage: "gauge.with.dots.needle.33percent")
        }
    }
}

// MARK: - 两种面板

/// 简单版：一行，数值加单位，单位已经说明了是什么，不写标题。
struct RemoteDesktopHUDSimplePanel: View {
    let content: RemoteDesktopHUDContent

    var body: some View {
        HStack(spacing: 12) {
            ForEach(content.summary) { stat in
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    // 留出常见的位数，9 变 10 时后面的不跟着挪。第一项不留，不然左边空一块。
                    ZStack(alignment: .trailing) {
                        if stat.id != content.summary.first?.id {
                            Text(verbatim: stat.kind == .bitrate ? "00.0" : "00").hidden()
                        }
                        Text(verbatim: stat.value).foregroundStyle(HUDStyle.color(stat.level))
                    }
                    .fontWeight(.medium)
                    Text(verbatim: stat.unit).foregroundStyle(HUDStyle.tint(stat.kind))
                }
            }
        }
        .font(HUDStyle.body)
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .modifier(HUDBackground())
    }
}

/// 完整版：一块平铺的面板，链路与画面规格、三条 60 秒曲线、明细，用细线分开。
struct RemoteDesktopHUDFullPanel: View {
    let content: RemoteDesktopHUDContent
    var showsCharts = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            HUDDivider()
            VStack(alignment: .leading, spacing: showsCharts ? 8 : 4) {
                ForEach(content.charts) { chart in
                    VStack(alignment: .leading, spacing: 3) {
                        line(label: chart.stat.label, value: "\(chart.stat.value) \(chart.stat.unit)",
                             detail: chart.stat.detail, level: chart.stat.level,
                             labelColor: HUDStyle.tint(chart.stat.kind))
                        if showsCharts {
                            HUDSparkline(chart: chart).frame(height: HUDStyle.chartHeight)
                        }
                    }
                }
            }
            HUDDivider()
            VStack(alignment: .leading, spacing: 4) {
                ForEach(content.rows) { row in
                    line(label: row.label, value: row.value, detail: row.detail, level: row.level)
                }
            }
        }
        .font(HUDStyle.body)
        .monospacedDigit()
        .lineLimit(1)
        .padding(12)
        .frame(width: HUDStyle.fullWidth)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(HUDBackground())
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let route = content.route {
                Text(verbatim: route).fontWeight(.semibold).foregroundStyle(HUDStyle.primary)
            }
            Text(verbatim: content.format)
                .font(HUDStyle.caption)
                .foregroundStyle(HUDStyle.secondary)
                .minimumScaleFactor(0.8)
        }
    }

    private func line(label: String, value: String, detail: String?, level: RemoteDesktopStat.Level,
                      labelColor: Color = HUDStyle.secondary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label).foregroundStyle(labelColor)
            Spacer(minLength: 0)
            if let detail {
                Text(verbatim: detail)
                    .font(HUDStyle.caption)
                    .foregroundStyle(HUDStyle.secondary)
                    .minimumScaleFactor(0.7)
            }
            Text(verbatim: value)
                .fontWeight(.medium)
                .foregroundStyle(HUDStyle.color(level))
                .layoutPriority(1)
        }
    }
}

// MARK: - 画法

/// HUD 盖在别人的画面上，底色固定是黑的，不跟 App 的浅色 / 深色走。
private enum HUDStyle {
    static let primary = Color.white.opacity(0.95)
    static let secondary = Color.white.opacity(0.6)
    #if os(iOS)
    static let fullWidth: CGFloat = 264
    /// 横握的小屏手机上整块正好放得下。
    static let chartHeight: CGFloat = 20
    static var body: Font { .scaledSystem(size: 12, upTo: .xxLarge) }
    static var caption: Font { .scaledSystem(size: 11, upTo: .xxLarge) }
    #else
    static let fullWidth: CGFloat = 248
    static let chartHeight: CGFloat = 24
    static let body = Font.system(size: 11)
    static let caption = Font.system(size: 10)
    #endif

    /// 延迟、帧率、码率各有一个固定颜色，用在名称（简单版是单位）和曲线上；数值留白，黄和红只表示变慢。
    /// 这三个颜色按黑底校验过对比度与色盲可辨，也和黄、红分得开；换颜色要重新校验。
    static func tint(_ kind: RemoteDesktopStat.Kind) -> Color {
        switch kind {
        case .latency, .network: return Color(.sRGB, red: 0x3A / 255, green: 0x9F / 255, blue: 0xF0 / 255)
        case .frameRate: return Color(.sRGB, red: 0x2F / 255, green: 0xB5 / 255, blue: 0x8A / 255)
        case .bitrate: return Color(.sRGB, red: 0xD6 / 255, green: 0x6F / 255, blue: 0xD0 / 255)
        case .rdma, .decode, .audio: return secondary
        }
    }

    static func color(_ level: RemoteDesktopStat.Level) -> Color {
        switch level {
        case .normal: return primary
        case .warning: return UD.warning
        case .poor: return UD.danger
        }
    }
}

private struct HUDBackground: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        content
            .background(Color.black.opacity(reduceTransparency ? 1 : 0.85), in: shape)
            // 对面画面也是黑的时候，靠这条细线看得出边界。
            .overlay { shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
            .environment(\.colorScheme, .dark)
    }
}

private struct HUDDivider: View {
    var body: some View {
        Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5)
    }
}

/// 60 秒曲线：底边是 0，右边是现在。颜色和这一项的名称相同。
private struct HUDSparkline: View {
    let chart: RemoteDesktopHUDContent.Chart

    var body: some View {
        let tint = HUDStyle.tint(chart.stat.kind)
        Canvas { context, size in
            if let secondary = chart.secondary {
                context.stroke(line(secondary, in: size), with: .color(tint.opacity(0.5)), lineWidth: 1)
            }
            let main = line(chart.series, in: size)
            var area = main
            area.addLine(to: CGPoint(x: size.width, y: size.height))
            area.addLine(to: CGPoint(x: 0, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .color(tint.opacity(0.22)))
            context.stroke(main, with: .color(tint),
                           style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
        }
        // 时间从左往右，不随界面方向翻转。
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
    }

    private func line(_ values: [Double], in size: CGSize) -> Path {
        Path { path in
            guard values.count > 1, chart.ceiling > 0 else { return }
            for (index, value) in values.enumerated() {
                let x = size.width * CGFloat(index) / CGFloat(values.count - 1)
                let fraction = CGFloat(min(1, max(0, value / chart.ceiling)))
                let point = CGPoint(x: x, y: size.height - 0.5 - fraction * (size.height - 1))
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
    }
}
