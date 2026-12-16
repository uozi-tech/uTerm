import SwiftUI

/// 目标本身是手机时浮在画面上的快捷操作，做法照系统的「辅助触控」：一个可以拖到两侧的小圆钮，点开是一块面板。
///
/// 回主屏幕、App 切换器、控制中心这些在真机上靠从屏幕边缘起手的手势，到了这里会和本机的系统手势撞上
/// （在画面底边连着上滑两次，退出去的是 uTerm），所以各给一个按钮。
struct RemoteDesktopAssistPanel: View {
    let actions: [RemoteDesktopExternalAction]
    let keyboardShown: Bool
    let perform: (RemoteDesktopExternalAction) -> Void
    let toggleKeyboard: () -> Void

    @AppStorage(DefaultsKey.remoteDesktopAssistPosition) private var savedPosition: RemoteDesktopHUDPosition?
    @State private var dragged: CGPoint?
    @State private var open: Bool
    /// 刚动过：圆钮亮一会儿再暗下去，不一直挡着画面。
    @State private var awake = true
    @State private var dimTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    static let buttonSize: CGFloat = 50
    private static let dimDelay: Duration = .seconds(3)
    /// 没拖过时在右侧、偏下：拇指够得着，又不压住底部的标签栏。
    static let defaultPosition = RemoteDesktopHUDPosition(x: 1, y: 0.68)

    init(actions: [RemoteDesktopExternalAction], keyboardShown: Bool, open: Bool = false,
         perform: @escaping (RemoteDesktopExternalAction) -> Void, toggleKeyboard: @escaping () -> Void) {
        self.actions = actions
        self.keyboardShown = keyboardShown
        self.perform = perform
        self.toggleKeyboard = toggleKeyboard
        _open = State(initialValue: open)
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                if open {
                    // 点面板外面收起；这一下不落到目标上。
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture { setOpen(false) }
                        .accessibilityHidden(true)
                    panel(in: size)
                        .position(x: size.width / 2, y: size.height / 2)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
                } else {
                    button
                        .position(center(in: size))
                        .gesture(drag(in: size))
                        .transition(.opacity)
                }
            }
            .coordinateSpace(.named(Self.space))
        }
        // 位置按屏幕上的左右算，不随从右到左的界面翻转。
        .environment(\.layoutDirection, .leftToRight)
        .onAppear { wake() }
        .onDisappear { dimTask?.cancel() }
    }

    private static let space = "RemoteDesktopAssist"

    // MARK: - 圆钮

    private var button: some View {
        Button { setOpen(true) } label: {
            ZStack {
                Circle().fill(Color(white: 0.16).opacity(0.92))
                Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
                Circle().fill(.white.opacity(0.28)).padding(8)
                Circle().fill(.white.opacity(0.92)).padding(14)
            }
            .frame(width: Self.buttonSize, height: Self.buttonSize)
            .contentShape(Circle())
        }
        .buttonStyle(MPressStyle())
        .opacity(awake || voiceOver ? 1 : 0.42)
        .accessibilityLabel(Text("快捷操作"))
    }

    private func center(in size: CGSize) -> CGPoint {
        if let dragged { return dragged }
        let frame = CGSize(width: Self.buttonSize, height: Self.buttonSize)
        let origin = (savedPosition ?? Self.defaultPosition).origin(hud: frame, container: size)
        return CGPoint(x: origin.x + Self.buttonSize / 2, y: origin.y + Self.buttonSize / 2)
    }

    private func drag(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.space))
            .onChanged { value in
                dragged = value.location
                wake()
            }
            .onEnded { value in
                withAnimation(reduceMotion ? nil : .spring(duration: 0.3)) {
                    savedPosition = Self.settled(value.predictedEndLocation, in: size)
                    dragged = nil
                }
                wake()
            }
    }

    /// 松手后靠到近的那一侧，高度留在松手的地方。
    static func settled(_ point: CGPoint, in size: CGSize) -> RemoteDesktopHUDPosition {
        let frame = CGSize(width: buttonSize, height: buttonSize)
        let free = RemoteDesktopHUDPosition(origin: CGPoint(x: point.x - buttonSize / 2, y: point.y - buttonSize / 2),
                                            hud: frame, container: size)
        return RemoteDesktopHUDPosition(x: free.x < 0.5 ? 0 : 1, y: free.y)
    }

    private func wake() {
        if !awake { withAnimation(.easeOut(duration: 0.15)) { awake = true } }
        dimTask?.cancel()
        dimTask = Task {
            try? await Task.sleep(for: Self.dimDelay)
            guard !Task.isCancelled, !open else { return }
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
        .background(Color(white: 0.13).opacity(0.97), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5) }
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
