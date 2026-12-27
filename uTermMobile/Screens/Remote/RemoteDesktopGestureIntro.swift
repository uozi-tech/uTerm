import SwiftUI

/// 远程桌面的手势引导：第一次能操作一台 Mac 时盖在画面上，一步一个会动的示范（2026-12-25 user：「手势什么的应该做个引导」）。
/// 触控板、触摸屏两种操作方式各引导一次；看过其中一种，另一种只讲不一样的两步。之后从「手势…」那一页可以再看。
struct RemoteDesktopGestureIntro: View {
    enum Step: String, CaseIterable, Identifiable {
        /// 触控板模式的单指、触摸屏模式的单指。
        case pointer, touch
        case hold, twoFingers, shortcuts, panel, tools
        var id: String { rawValue }
    }

    /// 哪些已经看过：这种操作方式的、另一种的、快捷面板那一步。
    struct Seen: Equatable {
        var own = false
        var other = false
        var panel = false
    }

    /// 要讲哪几步：看过的不重复讲，都看过就是空的。
    static func steps(touchMode: Bool, seen: Seen) -> [Step] {
        let own: [Step] = [touchMode ? .touch : .pointer, .hold]
        let panel: [Step] = seen.panel ? [] : [.panel]
        if seen.own { return panel }
        return seen.other ? own + panel : own + [.twoFingers, .shortcuts] + panel + [.tools]
    }

    let touchMode: Bool
    let wholeScreen: Bool
    var fourFingers = UIDevice.current.userInterfaceIdiom != .pad
    let finish: () -> Void
    private let steps: [Step]
    @State private var index: Int
    @Environment(\.layoutDirection) private var layoutDirection

    init(touchMode: Bool, wholeScreen: Bool, seen: Seen = Seen(), startAt index: Int = 0, finish: @escaping () -> Void) {
        self.touchMode = touchMode
        self.wholeScreen = wholeScreen
        self.finish = finish
        steps = Self.steps(touchMode: touchMode, seen: seen)
        _index = State(initialValue: min(index, steps.count - 1))
    }

    private var step: Step { steps[index] }
    private var isLast: Bool { index == steps.count - 1 }

    var body: some View {
        ZStack {
            // 挡住下面的画布：引导开着时的触摸不发给 Mac。压暗一点就够，玻璃要透得出后面的画面。
            Color.black.opacity(0.3).contentShape(Rectangle()).onTapGesture {}.accessibilityHidden(true)
                .ignoresSafeArea()
            GeometryReader { geometry in
                // 按屏幕形状定排法，不按内容放不放得下：各步字数不同，中途换排法会跳。
                let horizontal = geometry.size.width > geometry.size.height && geometry.size.height < 520
                ViewThatFits(in: .vertical) {
                    card(horizontal: horizontal)
                    ScrollView { card(horizontal: horizontal) }.scrollIndicators(.hidden)
                }
                // 竖握时贴着屏幕底边（同系统的配对卡片）：高度跟内容走，「下一步」始终在拇指下面同一处。
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: horizontal ? .center : .bottom)
            }
            .padding(12)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, finish)
    }

    private static let cornerRadius: CGFloat = 34
    private static let inset: CGFloat = 12

    private func card(horizontal: Bool) -> some View {
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 20)) : AnyLayout(VStackLayout(spacing: 20))
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        return layout {
            demo
                .frame(width: horizontal ? 290 : nil, height: horizontal ? 236 : 218)
                .frame(maxWidth: horizontal ? nil : .infinity)
            VStack(spacing: horizontal ? 12 : 20) {
                texts.frame(minHeight: horizontal ? 170 : nil, alignment: .top)
                    .id(step)
                    .transition(.blurReplace)
                buttons
            }
            .padding(.horizontal, 8)
            .padding(.bottom, horizontal ? 0 : 8)
        }
        .padding(Self.inset)
        .frame(maxWidth: horizontal ? 680 : 380)
        .contentShape(shape)
        .mRemoteGlass(in: shape, shade: 0.35)
        .gesture(paging)
    }

    /// 示范画面的圆角和卡片同心。
    private var demo: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius - Self.inset, style: .continuous)
        return RemoteDesktopGestureDemo(step: step)
            .id(step)
            .transition(.opacity)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.2), lineWidth: 0.5) }
            .overlay(alignment: .topTrailing) {
                if !isLast {
                    Button("跳过", action: finish)
                        .font(M.sans(14, weight: .medium, upTo: M.barTextLimit))
                        .foregroundStyle(.white)
                        .buttonStyle(MPressStyle())
                        .padding(.horizontal, 14)
                        .frame(minHeight: 32)
                        .mRemoteGlass(in: Capsule(), shade: 0.2)
                        .mHitOutset(horizontal: 6, vertical: 6)
                        .padding(10)
                }
            }
    }

    private var buttons: some View {
        VStack(spacing: 14) {
            HStack(spacing: 6) {
                ForEach(steps.indices, id: \.self) { dot in
                    Capsule().fill(.white.opacity(dot == index ? 1 : 0.3)).frame(width: dot == index ? 18 : 6, height: 6)
                }
            }
            .accessibilityHidden(true)
            Button {
                MHaptics.press()
                if isLast { finish() } else { go(1) }
            } label: {
                Text(isLast ? "完成" : "下一步")
                    .font(M.sans(17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(M.accent, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(MPressStyle())
        }
    }

    private func go(_ offset: Int) {
        let target = index + offset
        guard steps.indices.contains(target) else { return }
        withAnimation(.smooth(duration: 0.35)) { index = target }
    }

    /// 左右划着翻页。
    private var paging: some Gesture {
        DragGesture(minimumDistance: 24).onEnded { value in
            guard abs(value.translation.width) > abs(value.translation.height) else { return }
            let forward = (value.translation.width < 0) != (layoutDirection == .rightToLeft)
            go(forward ? 1 : -1)
        }
    }

    @ViewBuilder private var texts: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(M.sans(22, weight: .bold)).foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 10) {
                switch step {
                case .pointer:
                    row("cursorarrow.motionlines", "滑动", "移动鼠标指针")
                    row("hand.tap", "点按", "单击")
                case .touch:
                    row("hand.tap", "点按", "单击")
                    row("arrow.up.and.down", "拖动", "滚动")
                case .hold:
                    row("macwindow", "按住后移动", "拖动窗口、选中文字")
                    note("按住约半秒再移动。iPhone 会轻震一下提示。")
                case .twoFingers:
                    row("contextualmenu.and.cursorarrow", "双指点按", "右键点按")
                    row("arrow.up.and.down", "双指拖动", touchMode ? "滚动，放大后移动画面" : "滚动")
                    row("arrow.up.left.and.arrow.down.right", "双指张合", "缩放画面")
                case .shortcuts:
                    row("keyboard", "三指点按", "弹出或收起键盘")
                    if wholeScreen {
                        row("arrow.left.and.right", "三指左右扫", "切换桌面")
                        row("rectangle.3.group", "三指上扫", "调度中心")
                        if fourFingers { row("arrow.uturn.backward", "四指左右扫", "回到上一个 App") }
                    }
                case .panel:
                    note("按住浮动按钮，滑到想要的功能后抬手。")
                case .tools:
                    note("点「…」展开全部功能，拖动可以换位置。")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: LocalizedStringKey {
        switch step {
        case .pointer: "触控板模式"
        case .touch: "触摸屏模式"
        case .hold: "拖拽"
        case .twoFingers: "双指手势"
        case .shortcuts: "快捷手势"
        case .panel: "快捷面板"
        case .tools: "浮动按钮"
        }
    }

    private func row(_ symbol: String, _ gesture: LocalizedStringKey, _ action: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.white.opacity(0.16), in: Circle())
            Text(gesture).fontWeight(.medium).foregroundStyle(.white)
            Spacer(minLength: 0)
            Text(action).foregroundStyle(.white.opacity(0.72)).multilineTextAlignment(.trailing)
        }
        .font(M.sans(15))
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(M.sans(15)).foregroundStyle(.white.opacity(0.72)).fixedSize(horizontal: false, vertical: true)
    }
}

/// 示范动画：一块画出来的 Mac 屏幕，手指是半透明的圆点。
struct RemoteDesktopGestureDemo: View {
    let step: RemoteDesktopGestureIntro.Step
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 一遍多长。
    static let period: Double = 3

    var body: some View {
        // 只在引导开着时画；开了「减弱动态效果」就停在动作做到一半的那一格。
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            let phase = reduceMotion ? 0.55 : time.truncatingRemainder(dividingBy: Self.period) / Self.period
            Canvas { context, size in Self.draw(step, phase: phase, in: &context, size: size) }
        }
        .background { wallpaper }
        // 画的是手势，不随从右到左的界面翻转。
        .environment(\.layoutDirection, .leftToRight)
    }

    /// 桌面壁纸：几团柔光。放大一点再模糊，边上不露底。
    private var wallpaper: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                LinearGradient(colors: [Color(red: 0.10, green: 0.16, blue: 0.42), Color(red: 0.36, green: 0.16, blue: 0.46)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                glow(Color(red: 0.20, green: 0.56, blue: 0.98), at: CGPoint(x: 0.12, y: 0.2), radius: 0.42, in: size)
                glow(Color(red: 0.98, green: 0.45, blue: 0.42), at: CGPoint(x: 0.92, y: 0.88), radius: 0.4, in: size)
                glow(Color(red: 0.62, green: 0.36, blue: 0.96), at: CGPoint(x: 0.68, y: 0.22), radius: 0.32, in: size)
            }
            .drawingGroup()
        }
    }

    private func glow(_ color: Color, at point: CGPoint, radius: CGFloat, in size: CGSize) -> some View {
        Circle().fill(RadialGradient(colors: [color.opacity(0.85), color.opacity(0)], center: .center,
                                     startRadius: 0, endRadius: size.width * radius))
            .frame(width: size.width * radius * 2, height: size.width * radius * 2)
            .position(x: size.width * point.x, y: size.height * point.y)
    }

    /// `phase` 在 `range` 里走到哪了（0…1，缓入缓出）。
    static func progress(_ phase: Double, _ range: ClosedRange<Double>) -> Double {
        let t = min(1, max(0, (phase - range.lowerBound) / (range.upperBound - range.lowerBound)))
        return t * t * (3 - 2 * t)
    }

    private static func draw(_ step: RemoteDesktopGestureIntro.Step, phase: Double, in context: inout GraphicsContext, size: CGSize) {
        func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: size.width * x, y: size.height * y) }
        switch step {
        case .pointer:
            let move = progress(phase, 0.1...0.5)
            window(&context, CGRect(origin: at(0.14, 0.14), size: CGSize(width: size.width * 0.5, height: size.height * 0.5)))
            pointer(&context, at(0.22 + 0.3 * move, 0.62 - 0.26 * move))
            // 滑过去抬手，再点一下。
            let tapping = phase > 0.66 && phase < 0.76
            if phase < 0.56 { finger(&context, at(0.5 + 0.3 * move, 0.86 - 0.26 * move)) }
            if tapping { finger(&context, at(0.72, 0.74)) }
            if phase > 0.66 { ripple(&context, at(0.52, 0.36), progress(phase, 0.66...0.9)) }
        case .touch:
            let scroll = progress(phase, 0.45...0.85)
            let frame = CGRect(origin: at(0.2, 0.1), size: CGSize(width: size.width * 0.6, height: size.height * 0.8))
            window(&context, frame, scrolled: 46 * scroll)
            if phase > 0.08, phase < 0.18 { finger(&context, at(0.42, 0.45)) }
            if phase > 0.08, phase < 0.36 { ripple(&context, at(0.42, 0.45), progress(phase, 0.08...0.34)) }
            if phase > 0.45, phase < 0.9 { finger(&context, CGPoint(x: size.width * 0.6, y: size.height * 0.78 - 46 * scroll)) }
        case .hold:
            let held = min(1, max(0, (phase - 0.08) / 0.24)), move = progress(phase, 0.4...0.78)
            let origin = at(0.1 + 0.32 * move, 0.18 + 0.2 * move)
            window(&context, CGRect(origin: origin, size: CGSize(width: size.width * 0.46, height: size.height * 0.5)), lifted: held >= 1 && phase < 0.88)
            let touch = CGPoint(x: origin.x + size.width * 0.26, y: origin.y + 9)
            if phase > 0.08, phase < 0.88 {
                finger(&context, touch)
                // 按满的一圈，满了就是震的那一下。
                var ring = Path()
                ring.addArc(center: touch, radius: 23, startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * held), clockwise: false)
                context.stroke(ring, with: .color(.white), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                if held >= 1 { ripple(&context, touch, progress(phase, 0.32...0.44)) }
            }
        case .twoFingers:
            let scroll = progress(phase, 0.06...0.38), zoom = progress(phase, 0.55...0.88)
            let scale = 1 + 0.35 * zoom
            let base = CGSize(width: size.width * 0.5, height: size.height * 0.62)
            window(&context, CGRect(x: size.width / 2 - base.width * scale / 2, y: size.height / 2 - base.height * scale / 2,
                                    width: base.width * scale, height: base.height * scale), scrolled: 34 * scroll)
            if phase > 0.04, phase < 0.42 {
                for x in [0.44, 0.56] { finger(&context, CGPoint(x: size.width * x, y: size.height * 0.72 - 34 * scroll)) }
            } else if phase > 0.52, phase < 0.92 {
                let spread = 18 + 40 * zoom
                finger(&context, CGPoint(x: size.width / 2 - spread, y: size.height / 2 + spread * 0.6))
                finger(&context, CGPoint(x: size.width / 2 + spread, y: size.height / 2 - spread * 0.6))
            }
        case .shortcuts:
            let swipe = progress(phase, 0.2...0.62)
            for page in 0..<2 {
                let left = size.width * (Double(page) - swipe)
                window(&context, CGRect(x: left + size.width * (page == 0 ? 0.12 : 0.3), y: size.height * (page == 0 ? 0.14 : 0.2),
                                        width: size.width * 0.52, height: size.height * 0.52))
            }
            if phase > 0.12, phase < 0.68 {
                for (dx, dy) in [(-34.0, 6.0), (0, -6), (34, 2)] {
                    finger(&context, CGPoint(x: size.width * (0.66 - 0.28 * swipe) + dx, y: size.height * 0.74 + dy))
                }
            }
        case .panel:
            window(&context, CGRect(origin: at(0.08, 0.16), size: CGSize(width: size.width * 0.46, height: size.height * 0.56)))
            let open = progress(phase, 0.24...0.34) - progress(phase, 0.88...0.96), pick = progress(phase, 0.46...0.68)
            let home = at(0.9, 0.78)
            context.fill(Path(roundedRect: CGRect(x: home.x - 14, y: home.y - 42, width: 28, height: 56), cornerRadius: 14),
                         with: .color(.black.opacity(0.55)))
            for row in 0..<5 where open > 0.01 {
                let t = Double(row) / 4 * 2 - 1, y = size.height * (0.16 + 0.17 * Double(row))
                let pill = CGRect(x: home.x - 34 - 20 * (1 - t * t) - 84, y: y - 11, width: 84, height: 22)
                context.fill(Path(roundedRect: pill, cornerRadius: 11),
                             with: .color(row == 1 && pick > 0.7 ? M.accent : .black.opacity(0.55 * open)))
                context.fill(Path(ellipseIn: CGRect(x: pill.maxX - 18, y: y - 7, width: 14, height: 14)), with: .color(.white.opacity(0.85 * open)))
            }
            if phase > 0.08, phase < 0.86 { finger(&context, CGPoint(x: home.x - 26 * pick, y: home.y - size.height * 0.45 * pick)) }
        case .tools:
            window(&context, CGRect(origin: at(0.1, 0.16), size: CGSize(width: size.width * 0.52, height: size.height * 0.56)))
            let open = progress(phase, 0.3...0.46) - progress(phase, 0.9...1)
            let cell = 28.0, rows = 2 + 3 * open, bottom = size.height * 0.9
            let column = CGRect(x: size.width * 0.86 - cell / 2, y: bottom - cell * rows, width: cell, height: cell * rows)
            context.fill(Path(roundedRect: column, cornerRadius: cell / 2), with: .color(.black.opacity(0.55)))
            context.stroke(Path(roundedRect: column, cornerRadius: cell / 2), with: .color(.white.opacity(0.35)), lineWidth: 0.7)
            for row in 0..<Int(rows.rounded(.down)) {
                let center = CGPoint(x: column.midX, y: bottom - cell * (Double(row) + 0.5))
                let color: Color = .white.opacity(row == 0 ? 1 : 0.75)
                for dot in row == 0 ? [-5.0, 0, 5] : [0] {
                    let radius = row == 0 ? 1.6 : 4
                    context.fill(Path(ellipseIn: CGRect(x: center.x + dot - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)),
                                 with: .color(color))
                }
            }
            if phase > 0.18, phase < 0.32 { finger(&context, CGPoint(x: column.midX, y: bottom - cell / 2)) }
        }
    }

    /// 一扇有侧栏的窗口。
    private static func window(_ context: inout GraphicsContext, _ frame: CGRect, scrolled: Double = 0, lifted: Bool = false) {
        let shape = Path(roundedRect: frame, cornerRadius: 11, style: .continuous)
        var layer = context
        layer.addFilter(.shadow(color: .black.opacity(lifted ? 0.45 : 0.28), radius: lifted ? 16 : 8, y: lifted ? 9 : 4))
        layer.fill(shape, with: .color(Color(white: 0.98)))
        var inside = context
        inside.clip(to: shape)
        let side = frame.width * 0.28, header = 20.0
        for line in 0..<9 {
            let y = frame.minY + header + 12 + Double(line) * 15 - scrolled
            let length = (frame.width - side - 24) * [0.94, 0.7, 0.84, 0.5][line % 4]
            inside.fill(Path(roundedRect: CGRect(x: frame.minX + side + 12, y: y, width: length, height: 5), cornerRadius: 2.5),
                        with: .color(line % 4 == 0 ? Color(red: 0.25, green: 0.47, blue: 0.95).opacity(0.75) : .black.opacity(0.13)))
        }
        inside.fill(Path(CGRect(x: frame.minX + side, y: frame.minY, width: frame.width - side, height: header)), with: .color(Color(white: 0.98)))
        inside.fill(Path(CGRect(x: frame.minX, y: frame.minY, width: side, height: frame.height)), with: .color(Color(white: 0.91)))
        for line in 0..<4 {
            let bar = CGRect(x: frame.minX + 8, y: frame.minY + header + 8 + Double(line) * 13, width: side - 18, height: 5)
            inside.fill(Path(roundedRect: bar, cornerRadius: 2.5), with: .color(.black.opacity(line == 0 ? 0.28 : 0.12)))
        }
        let lights = [Color(red: 1, green: 0.37, blue: 0.34), Color(red: 1, green: 0.74, blue: 0.18), Color(red: 0.16, green: 0.79, blue: 0.25)]
        for (index, color) in lights.enumerated() {
            inside.fill(Path(ellipseIn: CGRect(x: frame.minX + 8 + Double(index) * 10, y: frame.minY + 7, width: 6.5, height: 6.5)), with: .color(color))
        }
        context.stroke(shape, with: .color(.black.opacity(0.18)), lineWidth: 0.5)
    }

    /// 指尖：中间亮、边上淡的一团，外面一圈细边。
    private static func finger(_ context: inout GraphicsContext, _ point: CGPoint) {
        let radius = 17.0
        let circle = Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius))
        var layer = context
        layer.addFilter(.shadow(color: .black.opacity(0.35), radius: 6, y: 2))
        layer.fill(circle, with: .radialGradient(Gradient(colors: [.white.opacity(0.95), Color(red: 0.72, green: 0.84, blue: 1).opacity(0.72)]),
                                                 center: point, startRadius: 0, endRadius: radius))
        context.stroke(circle, with: .color(.white), lineWidth: 1)
    }

    private static func ripple(_ context: inout GraphicsContext, _ point: CGPoint, _ amount: Double) {
        let radius = 10 + 24 * amount
        context.stroke(Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius)),
                       with: .color(.white.opacity(0.9 * (1 - amount))), lineWidth: 2)
    }

    private static func pointer(_ context: inout GraphicsContext, _ point: CGPoint) {
        var arrow = Path()
        arrow.addLines([point, CGPoint(x: point.x, y: point.y + 17), CGPoint(x: point.x + 4.5, y: point.y + 13), CGPoint(x: point.x + 12, y: point.y + 12)])
        arrow.closeSubpath()
        context.fill(arrow, with: .color(.black))
        context.stroke(arrow, with: .color(.white), lineWidth: 1.2)
    }
}

#Preview {
    RemoteDesktopGestureIntro(touchMode: false, wholeScreen: true) {}
}
