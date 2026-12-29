import SwiftUI

/// 浮在画面上的控件：一个可以拖到两侧的小胶囊，做法照系统的「辅助触控」。远程桌面没有常驻的顶栏和底栏，
/// 画面占满整块屏幕（2026-12-25 user 定）；键盘点一下就弹出，点「…」胶囊就地往上长成一竖列功能图标，没有另外的工具卡
/// （同日 user：「直接改为纵向功能图标，不需要这个横向浮窗了」）。
///
/// 目标本身是手机时多一个「快捷操作」，点开是一块面板：回主屏幕、App 切换器、控制中心这些在真机上靠从屏幕边缘起手的
/// 手势，到了这里会和本机的系统手势撞上（在画面底边连着上滑两次，退出去的是 uTerm），所以各给一个按钮。
struct RemoteDesktopFloatingControls: View {
    /// 展开后那一列里的一个图标。
    struct Tool: Identifiable {
        let id: String
        let symbol: String
        let title: LocalizedStringKey
        /// 开着的（声音、触摸屏模式）用强调色实底。
        var active = false
        let action: () -> Void
    }


    /// 目标是手机时的实体键与边缘手势；别的目标没有。
    let actions: [RemoteDesktopExternalAction]
    let keyboardShown: Bool
    /// 能控制时才有键盘可弹。
    var showsKeyboard = true
    let perform: (RemoteDesktopExternalAction) -> Void
    let toggleKeyboard: () -> Void
    /// 展开时排在「快捷操作」、键盘上面的功能，从上到下。
    var tools: [Tool] = []
    /// 不常用的收在「更多」菜单里；nil = 没有可放的。
    var menu: (() -> AnyView)?
    /// 屏幕上的摄像头开孔（全局坐标）。只躲开它们本身，不按整条侧边安全区让：Duo 外屏那一条 84pt 宽，
    /// 摄像头只占顶上一小块，照安全区让的话一展开整列就往里跳（2026-12-26 user）。
    var cutouts: [CGRect] = []
    /// 平时上下各让出多少（屏幕圆角、灵动岛、键盘条）。
    var insets: (top: CGFloat, bottom: CGFloat) = (0, 0)
    /// 弹着键盘、放不下整列时还能多用的地方。
    var spare = Spare()
    @Binding var toolsShown: Bool
    /// 胶囊此刻的框（全局坐标），给性能读数让位用。
    var onFrame: (CGRect) -> Void = { _ in }
    /// 按住胶囊（收着时）：呼出快捷面板。nil = 这时没有面板可呼。
    var onHold: ((RemoteDesktopHoldGesture.Phase, CGPoint) -> Void)?

    @AppStorage(DefaultsKey.remoteDesktopAssistPosition) private var savedPosition: RemoteDesktopHUDPosition?
    @State private var dragged: CGPoint?
    /// 正按着胶囊挑快捷面板上的功能：这时手指移动不是在挪胶囊。
    @State private var holding = false
    @State private var open: Bool
    /// 刚动过：圆钮亮一会儿再暗下去，不一直挡着画面。
    @State private var awake = true
    @State private var dimTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    static let buttonSize: CGFloat = 44
    private static let dimDelay: Duration = .seconds(3)
    /// 没拖过时在右侧、靠下：拇指够得着，不挡 Mac 右上角的时钟，横握时也躲开侧边正中的灵动岛。
    static let defaultPosition = RemoteDesktopHUDPosition(x: 1, y: 0.9)
    /// 目标是手机时高一点，不压住它底部的标签栏。
    static let phoneTargetPosition = RemoteDesktopHUDPosition(x: 1, y: 0.68)

    init(actions: [RemoteDesktopExternalAction] = [], keyboardShown: Bool, showsKeyboard: Bool = true, open: Bool = false,
         tools: [Tool] = [], menu: (() -> AnyView)? = nil, cutouts: [CGRect] = [],
         insets: (top: CGFloat, bottom: CGFloat) = (0, 0), spare: Spare = Spare(),
         toolsShown: Binding<Bool> = .constant(false), onFrame: @escaping (CGRect) -> Void = { _ in },
         onHold: ((RemoteDesktopHoldGesture.Phase, CGPoint) -> Void)? = nil,
         perform: @escaping (RemoteDesktopExternalAction) -> Void = { _ in }, toggleKeyboard: @escaping () -> Void) {
        self.actions = actions
        self.keyboardShown = keyboardShown
        self.showsKeyboard = showsKeyboard
        self.perform = perform
        self.toggleKeyboard = toggleKeyboard
        self.tools = tools
        self.menu = menu
        self.cutouts = cutouts
        self.insets = insets
        self.spare = spare
        _toolsShown = toolsShown
        self.onFrame = onFrame
        self.onHold = onHold
        _open = State(initialValue: open)
    }

    var body: some View {
        GeometryReader { geometry in
            // 下面都按去掉上下边距的这一块算，画的时候再挪回去；视图本身铺满，多用的地方也点得到。
            let size = CGSize(width: geometry.size.width, height: max(0, geometry.size.height - insets.top - insets.bottom))
            ZStack {
                if open {
                    // 点面板外面收起；这一下不落到目标上。
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture { setOpen(false) }
                        .accessibilityHidden(true)
                    panel(in: size)
                        .position(x: size.width / 2, y: insets.top + size.height / 2)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
                } else {
                    let origin = geometry.frame(in: .global).origin
                    let placement = placement(in: size, cutouts: cutouts.map { $0.offsetBy(dx: -origin.x, dy: -origin.y - insets.top) })
                    capsule(placement)
                        .position(x: placement.frame.midX, y: insets.top + placement.frame.midY)
                        // 展开着不拖：那一列高，从哪一格起手都像要点它。
                        .gesture(toolsShown ? nil : drag(in: size))
                        .gesture(RemoteDesktopHoldGesture(isEnabled: onHold != nil && !toolsShown) { phase, point in
                            holding = phase == .began || phase == .moved
                            if holding { dragged = nil }
                            wake()
                            onHold?(phase, point)
                        })
                        .transition(.opacity)
                }
            }
            .coordinateSpace(.named(Self.space))
        }
        // 位置按屏幕上的左右算，不随从右到左的界面翻转。
        .environment(\.layoutDirection, .leftToRight)
        .onAppear { wake() }
        // 点开的功能把它收起来时（换到窗口模式、弹出一页）同样过几秒变淡。
        .onChange(of: toolsShown) { _, _ in wake() }
        .onDisappear { dimTask?.cancel() }
    }

    private static let space = "RemoteDesktopAssist"

    // MARK: - 胶囊

    /// 图标的编号；这几个以外的是 `tools` 里的。
    private enum Slot {
        static let menu = "menu", quick = "quick", keyboard = "keyboard", toggle = "toggle"
    }

    /// 从上到下排哪些图标。「…」固定在最下面，展开后它的位置换成收起键，手不用挪。
    private func slots(expanded: Bool) -> [String] {
        (expanded ? tools.map(\.id) + (menu == nil ? [] : [Slot.menu]) : [])
            + (actions.isEmpty ? [] : [Slot.quick]) + (showsKeyboard ? [Slot.keyboard] : []) + [Slot.toggle]
    }

    private var capsuleSize: CGSize {
        CGSize(width: Self.buttonSize, height: Self.buttonSize * CGFloat(slots(expanded: false).count))
    }

    /// 展开成一列时的框与每个图标多高。始终只有一列（2026-12-25 user：「尽量不要做成两栏」）。
    struct Placement: Equatable {
        var frame: CGRect
        var rowHeight: CGFloat
        /// 收到最紧仍放不下：上半截滚动，最下面几个固定。高度是整数格，不露半个图标。
        var scrolls = false
    }

    /// 弹着键盘时，去掉边距的那一块以外还能用多少。状态栏这时藏着，它那一条空着：普通 iPhone 在灵动岛两旁，Duo 外屏是
    /// 摄像头那一侧、键盘条没有铺到的一整条（2026-12-29 user：「应该用上状态栏的区域」）。
    struct Spare: Equatable {
        /// 贴着边时往上能多用多少（到屏幕圆角为止）。
        var top: CGFloat = 0
        /// 已经往里让、不在圆角下面时往上能多用多少。
        var innerTop: CGFloat = 0
        /// 键盘条没铺到的那一侧，往下能多用多少（和键盘条底边对齐）；0 = 铺到了。
        var left: CGFloat = 0
        var right: CGFloat = 0

        /// - Parameters:
        ///   - keyBar: 键盘条的框，和 `slot`（画面那一格）都是全局坐标。
        ///   - cover: 键盘条盖住画面底边多高，浮动控件的底边就在它上面。
        static func beside(keyBar: CGRect, slot: CGRect, cover: CGFloat, insets: RemoteDesktopTopInsets) -> Spare {
            let margin = RemoteDesktopHUDPosition.margin, needed = 2 * margin + RemoteDesktopFloatingControls.buttonSize
            let below = max(0, keyBar.maxY - (slot.maxY - cover))
            return Spare(top: max(0, insets.bar.top - insets.corner), innerTop: max(0, insets.bar.top),
                         left: keyBar.minX - slot.minX >= needed ? below : 0,
                         right: slot.maxX - keyBar.maxX >= needed ? below : 0)
        }
    }

    /// 高度不够时图标最多收到多矮。
    static let minRowHeight: CGFloat = 33
    /// 反正要滚动时每格至少这么高。
    static let scrollRowHeight: CGFloat = 36

    /// 开孔四周留的空。
    private static let cutoutGap: CGFloat = 4

    /// 收着压住开孔就上下挪开。展开时底边和收着时对齐，上面放不下往下挪；整块高度都不够（横握又弹着键盘）先把图标排紧，
    /// 再不够才滚动。那一列会碰到开孔时先贴着边上下挪、排紧（Duo 外屏，摄像头在角上）；开孔上下都放不下整列（普通 iPhone 横握，
    /// 灵动岛在侧边正中）才往里让，收着时也停在同一条竖线上：展开、收起横向不动。
    /// 这样还要滚动或往里让时，弹着键盘的再用上 `spare`（见 `squeezed`）。
    static func placement(collapsed: CGRect, count: Int, expanded: Bool = true, in size: CGSize, cutouts: [CGRect],
                          spare: Spare = Spare()) -> Placement {
        let margin = RemoteDesktopHUDPosition.margin
        let cutouts = cutouts.map { $0.insetBy(dx: -cutoutGap, dy: -cutoutGap) }
        var collapsed = collapsed
        if let hole = cutouts.first(where: { $0.intersects(collapsed) }) {
            let up = hole.minY - collapsed.height, down = hole.maxY
            let fitsUp = up >= margin, fitsDown = down + collapsed.height <= size.height - margin
            if fitsUp, !fitsDown || collapsed.minY - up <= down - collapsed.minY {
                collapsed.origin.y = up
            } else if fitsDown {
                collapsed.origin.y = down
            }
        }
        let room = max(buttonSize, size.height - 2 * margin)
        var rowHeight = min(buttonSize, max(minRowHeight, room / CGFloat(max(1, count))))
        let full = rowHeight * CGFloat(count)
        let height = min(room, full)
        var column = CGRect(x: collapsed.minX, y: max(margin, min(collapsed.maxY, size.height - margin) - height),
                            width: buttonSize, height: height)
        if cutouts.contains(where: { $0.intersects(column) }),
           let beside = besideCutouts(column, count: count, in: size, cutouts: cutouts) {
            column = beside
            rowHeight = beside.height / CGFloat(max(1, count))
        }
        for hole in cutouts where hole.intersects(column) {
            column.origin.x = column.midX >= size.width / 2 ? hole.minX - buttonSize : hole.maxX
        }
        var placed = Placement(frame: column, rowHeight: rowHeight, scrolls: full > room + 0.5)
        if placed.scrolls || (column.minX != collapsed.minX && spare != Spare()) {
            placed = squeezed(column, edge: collapsed.minX, count: count, in: size, cutouts: cutouts, spare: spare)
            // 收起键往下挪了，收着时的「…」也停在那里，手不用跟着找。停在上半截的不动。
            if spare != Spare(), collapsed.midY > size.height / 2 { collapsed.origin.y = placed.frame.maxY - collapsed.height }
        }
        guard expanded else {
            collapsed.origin.x = placed.frame.minX
            return Placement(frame: collapsed, rowHeight: buttonSize)
        }
        return placed
    }

    /// 平时那一块放不下整列时怎么放：先贴着边，再往里让（避开开孔），哪边放得下整列就放哪边；都放不下就滚动，取露出图标多的。
    private static func squeezed(_ column: CGRect, edge: CGFloat, count: Int, in size: CGSize, cutouts: [CGRect],
                                 spare: Spare) -> Placement {
        let margin = RemoteDesktopHUDPosition.margin, icons = CGFloat(max(1, count))
        let below = edge + buttonSize / 2 >= size.width / 2 ? spare.right : spare.left
        // 贴着边：开孔把这一条切成几截，用最长的一截。
        let blocking = cutouts.filter { $0.minX < edge + buttonSize && $0.maxX > edge }.sorted { $0.minY < $1.minY }
        var top = margin - spare.top, longest: ClosedRange<CGFloat> = top...top
        let bottom = below > 0 ? size.height + below : size.height - margin
        for (low, high) in blocking.map({ ($0.minY, $0.maxY) }) + [(bottom, bottom)] {
            let end = min(low, bottom)
            if end - top > longest.upperBound - longest.lowerBound { longest = top...end }
            top = max(top, high)
        }
        var places = [(x: edge, room: longest)]
        if column.minX != edge {
            places.append((column.minX, (margin - spare.innerTop)...max(margin - spare.innerTop, size.height - margin)))
        }
        func place(_ x: CGFloat, _ room: ClosedRange<CGFloat>, rows: Int, scrolls: Bool) -> Placement {
            let row = min(buttonSize, (room.upperBound - room.lowerBound) / CGFloat(rows)), height = row * CGFloat(rows)
            let y = max(room.lowerBound, min(column.maxY, room.upperBound) - height)
            return Placement(frame: CGRect(x: x, y: y, width: buttonSize, height: height), rowHeight: row, scrolls: scrolls)
        }
        func length(_ room: ClosedRange<CGFloat>) -> CGFloat { room.upperBound - room.lowerBound }
        if let whole = places.first(where: { length($0.room) >= minRowHeight * icons }) {
            return place(whole.x, whole.room, rows: max(1, count), scrolls: false)
        }
        func rows(_ room: ClosedRange<CGFloat>) -> Int { max(1, Int(length(room) / scrollRowHeight)) }
        var best = places[0]
        for other in places.dropFirst() where rows(other.room) > rows(best.room) { best = other }
        return place(best.x, best.room, rows: rows(best.room), scrolls: true)
    }

    /// 不离开边、整列放进开孔上面或下面那一截（图标可以排紧，不滚动），取挪得少的；都放不下是 nil。
    private static func besideCutouts(_ column: CGRect, count: Int, in size: CGSize, cutouts: [CGRect]) -> CGRect? {
        let margin = RemoteDesktopHUDPosition.margin, icons = CGFloat(max(1, count))
        let blocking = cutouts.filter { $0.minX < column.maxX && $0.maxX > column.minX }
        let tops = [margin] + blocking.map(\.maxY), bottoms = [size.height - margin] + blocking.map(\.minY)
        return tops.flatMap { top in
            bottoms.compactMap { bottom -> CGRect? in
                guard bottom - top >= minRowHeight * icons else { return nil }
                let height = min(buttonSize * icons, bottom - top)
                let y = max(top, min(column.maxY, bottom) - height)
                let frame = CGRect(x: column.minX, y: y, width: column.width, height: height)
                return blocking.contains { $0.intersects(frame) } ? nil : frame
            }
        }.min { abs($0.maxY - column.maxY) < abs($1.maxY - column.maxY) }
    }

    private func placement(in size: CGSize, cutouts: [CGRect]) -> Placement {
        let center = center(in: size)
        let collapsed = CGRect(x: center.x - capsuleSize.width / 2, y: center.y - capsuleSize.height / 2,
                               width: capsuleSize.width, height: capsuleSize.height)
        // 拖着的时候跟手，不躲。
        guard dragged == nil else { return Placement(frame: collapsed, rowHeight: Self.buttonSize) }
        return Self.placement(collapsed: collapsed, count: slots(expanded: true).count, expanded: toolsShown, in: size, cutouts: cutouts,
                              spare: spare)
    }

    private func capsule(_ placement: Placement) -> some View {
        let slots = slots(expanded: toolsShown)
        // 滚动时固定在底部的：键盘和收起键，拇指下面那两个。
        let pinned = placement.scrolls ? slots.suffix(showsKeyboard ? 2 : 1) : slots[...]
        let shape = Capsule()
        return VStack(spacing: 0) {
            if placement.scrolls {
                ScrollView(.vertical) {
                    VStack(spacing: 0) { ForEach(slots.dropLast(pinned.count), id: \.self) { slotButton($0) } }
                        .scrollTargetLayout()
                }
                // 停在整格上；上面还有的，展开时闪一下滚动条告诉人。
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicatorsFlash(onAppear: true)
                .scrollBounceBehavior(.basedOnSize)
                .defaultScrollAnchor(.bottom)
            }
            ForEach(pinned, id: \.self) { slotButton($0) }
        }
        .frame(width: placement.frame.width, height: placement.frame.height)
        .clipShape(shape)
        .environment(\.toolRowHeight, placement.rowHeight)
        .mRemoteGlass(in: shape)
        .contentShape(shape)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { onFrame($0) }
        .opacity(awake || voiceOver || keyboardShown || toolsShown ? 1 : 0.42)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape) { setToolsShown(false) }
    }

    @ViewBuilder private func slotButton(_ slot: String) -> some View {
        switch slot {
        case Slot.menu:
            MMenu { menu?() } label: { icon("slider.horizontal.3") }
                .accessibilityLabel(Text("更多"))
        case Slot.quick:
            button("circle.circle", Text("快捷操作")) { setOpen(true) }
        case Slot.keyboard:
            button(keyboardShown ? "keyboard.chevron.compact.down" : "keyboard",
                   Text(keyboardShown ? "收起键盘" : "弹出键盘"), active: toolsShown && keyboardShown) {
                MHaptics.press()
                wake()
                toggleKeyboard()
            }
        case Slot.toggle:
            button(toolsShown ? "chevron.down" : "ellipsis", Text(toolsShown ? "收起工具栏" : "显示工具栏")) {
                setToolsShown(!toolsShown)
            }
        default:
            if let tool = tools.first(where: { $0.id == slot }) {
                button(tool.symbol, Text(tool.title), active: tool.active) {
                    MHaptics.press()
                    tool.action()
                }
            }
        }
    }

    private func setToolsShown(_ value: Bool) {
        MHaptics.press()
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.28)) { toolsShown = value }
        wake()
    }

    private func button(_ symbol: String, _ label: Text, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon(symbol, active: active) }
            .buttonStyle(MPressStyle())
            .accessibilityLabel(label)
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func icon(_ symbol: String, active: Bool = false) -> some View {
        ToolIcon(symbol: symbol, active: active)
    }

    private func center(in size: CGSize) -> CGPoint {
        if let dragged { return dragged }
        let frame = capsuleSize
        let position = savedPosition ?? (actions.isEmpty ? Self.defaultPosition : Self.phoneTargetPosition)
        let origin = position.origin(hud: frame, container: size)
        return CGPoint(x: origin.x + frame.width / 2, y: origin.y + frame.height / 2)
    }

    private func drag(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.space))
            .onChanged { value in
                guard !holding else { return }
                dragged = CGPoint(x: value.location.x, y: value.location.y - insets.top)
                wake()
            }
            .onEnded { value in
                guard !holding, dragged != nil else { return }
                withAnimation(reduceMotion ? nil : .spring(duration: 0.3)) {
                    savedPosition = Self.settled(CGPoint(x: value.predictedEndLocation.x, y: value.predictedEndLocation.y - insets.top), control: capsuleSize, in: size)
                    dragged = nil
                }
                wake()
            }
    }

    /// 松手后靠到近的那一侧，高度留在松手的地方。
    static func settled(_ point: CGPoint, control: CGSize = CGSize(width: buttonSize, height: buttonSize),
                        in size: CGSize) -> RemoteDesktopHUDPosition {
        let free = RemoteDesktopHUDPosition(origin: CGPoint(x: point.x - control.width / 2, y: point.y - control.height / 2),
                                            hud: control, container: size)
        return RemoteDesktopHUDPosition(x: free.x < 0.5 ? 0 : 1, y: free.y)
    }

    private func wake() {
        if !awake { withAnimation(.easeOut(duration: 0.15)) { awake = true } }
        dimTask?.cancel()
        dimTask = Task {
            try? await Task.sleep(for: Self.dimDelay)
            guard !Task.isCancelled, !open, !toolsShown else { return }
            withAnimation(.easeOut(duration: 0.4)) { awake = false }
        }
    }

    private func setOpen(_ value: Bool) {
        MHaptics.press()
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.28)) { open = value }
        wake()
    }

    // MARK: - 面板

    /// 横着的画面矮，排宽一点。
    static func columns(in size: CGSize, count: Int) -> Int {
        min(max(1, count), size.width > size.height ? 5 : 3)
    }

    private func panel(in size: CGSize) -> some View {
        let columns = Self.columns(in: size, count: actions.count + 1)
        return LazyVGrid(columns: Array(repeating: GridItem(.fixed(92), spacing: 4), count: columns), spacing: 6) {
            ForEach(actions) { action in
                cell(action.symbol, Text(verbatim: action.title)) {
                    // 音量、旋转常要连着点，留着面板；其余点一下就是要去看结果。
                    if !action.repeats { setOpen(false) } else { MHaptics.press() }
                    perform(action)
                }
            }
            cell(keyboardShown ? "keyboard.chevron.compact.down" : "keyboard",
                 Text(keyboardShown ? "收起键盘" : "弹出键盘")) {
                setOpen(false)
                toggleKeyboard()
            }
        }
        .padding(12)
        .frame(width: CGFloat(columns) * 96 + 20)
        .mRemoteGlass(in: RoundedRectangle(cornerRadius: 26, style: .continuous), shade: 0.4)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { setOpen(false) }
    }

    private func cell(_ symbol: String, _ title: Text, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 22, weight: .regular))
                    .frame(height: 28)
                title
                    .font(M.sans(11.5, upTo: M.barTextLimit))
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(.white)
            .frame(width: 92, height: 72)
            .contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
    }
}

/// 胶囊里的一格图标，高度由胶囊按放不放得下来定。
private struct ToolIcon: View {
    let symbol: String
    var active = false
    @Environment(\.toolRowHeight) private var rowHeight

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: RemoteDesktopFloatingControls.buttonSize, height: rowHeight)
            .background { if active { Circle().fill(M.accent).padding(rowHeight < 40 ? 2 : 4) } }
            .contentShape(Rectangle())
    }
}

private extension EnvironmentValues {
    @Entry var toolRowHeight: CGFloat = RemoteDesktopFloatingControls.buttonSize
}

/// 本机转了向没有，转成了横的还是竖的。
nonisolated enum RemoteDesktopDeviceTurn {
    /// 比这更方的屏幕（展开的折叠屏、平板）横竖差得不多，一打开时不替用户转目标。
    static let squarish: CGFloat = 1.4

    /// - Returns: 该让目标跟着变成横的（true）还是竖的（false）；不是转向（第一次量到且屏幕偏方、展开折叠屏、分屏改了大小）时为 nil。
    static func landscape(from old: CGSize?, to new: CGSize) -> Bool? {
        guard new.width > 0, new.height > 0, abs(new.width - new.height) > 1 else { return nil }
        guard let old else {
            let ratio = max(new.width, new.height) / min(new.width, new.height)
            return ratio >= squarish ? new.width > new.height : nil
        }
        guard abs(old.width - new.height) < 2, abs(old.height - new.width) < 2 else { return nil }
        return new.width > new.height
    }
}
