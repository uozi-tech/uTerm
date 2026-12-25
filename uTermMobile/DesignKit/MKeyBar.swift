import SwiftUI
import UIKit

// MARK: - 键盘条外壳

/// 软键盘上方的快捷键条：一行常驻键 + 按需打开的面板。终端（`TerminalKeyBar`）与远程桌面
///（`RemoteDesktopKeyBar`）共用，两边只是发出去的东西不同（终端转义序列 / Mac 键码）。
///
/// 面板占键盘的位置（聊天软件的「+」面板那样），不和键盘叠着把正文挤没；两者同一时间只出现一个：
/// 打开面板时收起键盘、关面板时还原，键盘回来（点正文、点键盘按钮）面板就让位。外接键盘不占屏幕，
/// 也就不用让位，否则面板开着就打不了字。
struct MKeyBar<Panel: Hashable, Leading: View, Row: View, Trailing: View, PanelContent: View>: View {
    @Binding var panel: Panel?
    /// 系统键盘此刻占着屏幕（外面用它决定开面板时要不要收键盘）。外接键盘时正文也是第一响应者，
    /// 但屏幕上没有键盘，所以不能看响应者。
    @Binding var softKeyboardUp: Bool
    /// 面板顶上的分段切换（按键 / AI）。只有一个面板时传空数组，不显示。
    var tabs: [(value: Panel, label: String)] = []
    /// 浮在内容上的圆角条（远程桌面）：四周都离开屏幕边，不用往下伸进 Home 条、也不用让开屏幕圆角。
    var floating = false
    /// 固定在最左、不跟着滚的键（面板入口）：键盘条的第一位，拇指最顺手、滚到哪都点得到。
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let row: () -> Row
    /// 固定在最右、不跟着滚的键（收起 / 弹出键盘），否则要先滚过一整排键才够得到。
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: (Panel) -> PanelContent
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// 键盘条底下的安全区（SwiftUI 的，键盘也算在里面）与窗口根视图的底部安全区（UIKit 的，只有 Home 条那一截）。
    /// 两个相等才说明下面只有 Home 条，见 `MKeyBarBottomInset`。
    @State private var bottomSafeArea: CGFloat = 0
    @State private var windowBottomSafeArea: CGFloat = 0
    /// 常驻那一行在窗口里的位置与窗口的圆角，两端的键按它让开圆角（见 `MKeyBarCornerClearance`）。
    @State private var rowFrame: CGRect = .zero
    @State private var windowCorners = MWindowCorners()
    /// 滚动区哪一边还有没露出来的键（那一边渐隐）。
    @State private var rowFade = MKeyBarScrollFade.Edges()
    @Environment(\.layoutDirection) private var layoutDirection

    /// 两端固定键离这一行左右边沿的距离：平时 10pt，贴着屏幕下面两个圆角时再往里让。
    private var rowPadding: (leading: CGFloat, trailing: CGFloat) {
        let base = MKeyBarCornerClearance.baseMargin
        guard !floating else { return (8, 8) }
        let left = MKeyBarCornerClearance.padding(base: base, row: rowFrame, corners: windowCorners, edge: .left)
        let right = MKeyBarCornerClearance.padding(base: base, row: rowFrame, corners: windowCorners, edge: .right)
        return layoutDirection == .leftToRight ? (left, right) : (right, left)
    }

    /// 分段的选择，读的是这一帧解开的值。不用 `Binding($panel)`：收起面板那一拍 `panel` 已是 nil、
    /// 分段还在更新，系统那个解包绑定会强制解包崩掉（`BindingOperations.ForceUnwrapping`，两个键盘让位用例实测）。
    private func segmentSelection(_ shown: Panel) -> Binding<Panel> {
        Binding(get: { shown }, set: { panel = $0 })
    }

    var body: some View {
        VStack(spacing: 0) {
            if let panel {
                VStack(spacing: 0) {
                    // 分段钉在面板顶上、不跟着内容滚：切到另一个面板不用先滚回顶。
                    if tabs.count > 1 {
                        MSegmented(items: tabs, selection: segmentSelection(panel))
                            .padding(.horizontal, 10).padding(.top, 8)
                    }
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 12) { content(panel) }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    // 换面板时回到顶上，不沿用上一个面板滚到的位置。
                    .id(panel)
                }
                // 高度固定：两个面板之间切换时正文不跟着改尺寸。横屏矮，留够正文的位置。
                .frame(height: verticalSizeClass == .compact ? 150 : 240)
            }
            HStack(spacing: 6) {
                // 两头固定的键，中间整排一起滚。分屏后一格很窄，固定的键不能再多。
                // 各包一层 HStack：一端放了几个键时边距只加在外沿，不是每个键都加一份。
                HStack(spacing: 6) { leading() }.padding(.leading, rowPadding.leading)
                ScrollView(.horizontal) {
                    HStack(spacing: 6) { row() }
                }
                .scrollIndicators(.hidden)
                // 滚得动的那一边渐隐一小段，提示那边还有键（不硬切）。
                .onScrollGeometryChange(for: MKeyBarScrollFade.Edges.self) { geometry in
                    MKeyBarScrollFade.edges(visible: geometry.visibleRect, contentWidth: geometry.contentSize.width)
                } action: { _, edges in
                    rowFade = edges
                }
                // 渐隐盖在滚动区上面（键盘条底色 → 透明），不用 `.mask`：遮罩和滚动区是同一个整体，`rowFade` 一变
                // 滚动区就按「没有动画」的这次更新落到终点。键盘升起时右端少一个键、滚动区变宽，内容从溢出变成放得下，
                // 渐隐正好在半路由有变无——中间这一排一步跳到终点，两端的键还在跟着键盘走（Duo 录屏与真机读数）。
                .modifier(MKeyBarRowEdges(floating: floating, edges: rowFade))
                // 键盘条的键按物理位置排，不随从右往左的语言翻转；渐隐的左右也就跟着这一层。
                .environment(\.layoutDirection, .leftToRight)
                .mKeepsScrollContentInSafeArea()
                HStack(spacing: 6) { trailing() }.padding(.trailing, rowPadding.trailing)
            }
            // 这一行往下伸进了 Home 条那一截，两端的键正落在屏幕下面两个圆角里（实机：Duo 内外屏、横竖握都有一截
            // 画到圆角外面）。左右让多少按行的位置与窗口圆角算；改的是行内的边距，行自己的位置不变，不会来回牵动。
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rowFrame = $0 }
            .background { MWindowCornerProbe { windowCorners = $0 } }
        }
        // 与正文同一个工作面，不画线：键帽自己有底色，已经是「底色差」（「线或底色差，二选一」）。
        // 原来顶边有一条 hairline，Duo 上画到侧列前硬生生断掉（实机反馈），见 `WorkspaceTabStrip` 同一处。
        .modifier(MKeyBarBackground(floating: floating))
        // 整条键盘条当一个整体跟着键盘走，里面的键只相对键盘条定位。不加这一层时，键盘那段动画是分给每枚键各自
        // 去走的：键盘开始收的那一拍才出现的键（固定回车）没有起点，一出现就在终点等着；手指刚松开的键盘钮又按
        // 自己的节奏落——看起来键盘条散成了三拨（Duo 录屏，2026-12-07）。
        // 放在往下伸的那层 padding 里面：伸进 Home 条的那一截也算在整体的位移里，不会在起步时先跳一下。
        .geometryGroup()
        // 往下伸进 Home 条那一截：报给外面的高度少这么多，正文就多这么多；键自己画在安全区里。
        // 宽的键盘条伸到底，两端由上面的 `MKeyBarCornerClearance` 往里让开圆角（横屏高度紧、宽度有富余）；窄的
        // （`MKeyBarBottomInset.liftBelowBarWidth` 以内）只伸到「两端的键不用额外让屏幕圆角」为止，宽度留给键。
        // 只看安全区、窗口圆角与这一行的宽度，不看它的上下位置，不会来回牵动。圆角或宽度还没读到（晚一拍、
        // iOS 26 以下）时照旧伸到底。
        .padding(.bottom, softKeyboardUp || floating ? 0 : -MKeyBarBottomInset.reclaimed(
            safeAreaBottom: bottomSafeArea, containerBottom: windowBottomSafeArea,
            cornerRadius: max(windowCorners.bottomLeft, windowCorners.bottomRight),
            barWidth: rowFrame.width,
            sideMargin: MKeyBarCornerClearance.baseMargin))
        // 量的是收回之后、仍在安全区内的这一块：它的下沿贴着安全区边界，读到的就是整段安全区，不会和上面那行互相牵动。
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomSafeArea = $0 }
        // 不能拿 `.ignoresSafeArea(.keyboard)` 的视图量「不算键盘」的那份：它读到的照样含键盘（实机：键盘条躲到了
        // 键盘后面）。改问 UIKit：根视图的安全区没有键盘。
        .background { MWindowBottomInsetProbe { windowBottomSafeArea = $0 } }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                  let screen = note.object as? UIScreen else { return }
            softKeyboardUp = MKeyBarKeyboard.coversScreen(frame: frame, screenHeight: screen.bounds.height)
        }
        .onChange(of: softKeyboardUp) { _, up in
            if up { panel = nil }
        }
    }
}

/// 键盘条的底：平时和正文同一个工作面、铺到屏幕边；浮动时是一块圆角的玻璃。
private struct MKeyBarBackground: ViewModifier {
    let floating: Bool
    static let cornerRadius: CGFloat = 20

    func body(content: Content) -> some View {
        if floating {
            let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
            content.clipShape(shape).mFloatingGlass(in: shape)
        } else {
            content.background(M.surface, ignoresSafeAreaEdges: .mSessionBody)
        }
    }
}

/// 滚动区两端怎么收边。平时盖一段键盘条底色的渐变；浮动时底是玻璃，没有「底色」可盖（盖上去就是一条看得见的边，
/// 2026-12-25 Duo 截图），改用遮罩。遮罩两边一直都在、不随滚动变，就没有 `rowFade` 注释里说的半路跳到终点；
/// 停在两头时内容让开渐隐的那一段，头尾两个键不会被淡掉。
private struct MKeyBarRowEdges: ViewModifier {
    let floating: Bool
    let edges: MKeyBarScrollFade.Edges

    func body(content: Content) -> some View {
        if floating {
            let width = MKeyBarScrollFade.width
            content
                .contentMargins(.horizontal, width, for: .scrollContent)
                .mask {
                    HStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: width)
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: width)
                    }
                }
                // 固定键和滚动区之间本来就有 6 点，让出的渐隐段吃掉它，键距看着不变。
                .padding(.horizontal, -6)
        } else {
            content.overlay { MKeyBarFadeOverlay(edges: edges) }
        }
    }
}

/// 键盘条滚动区两端的渐隐：哪一边还有没露出来的键，哪一边就渐隐 `width`，提示那边还能滚；露到头的一边不渐隐。
nonisolated enum MKeyBarScrollFade {
    static let width: CGFloat = 8

    struct Edges: Equatable, Sendable {
        var leading = false
        var trailing = false
    }

    /// `visible` 是滚动区露出来的那一块（内容坐标，左起）。
    static func edges(visible: CGRect, contentWidth: CGFloat) -> Edges {
        Edges(leading: visible.minX > 0.5, trailing: visible.maxX < contentWidth - 0.5)
    }
}

/// 键盘条滚动区两端的渐隐：盖在滚动区上面的一小段「键盘条底色 → 透明」，只在渐隐的那一边画。不接触摸。
struct MKeyBarFadeOverlay: View {
    let edges: MKeyBarScrollFade.Edges

    var body: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [M.surface, M.surface.opacity(0)], startPoint: .leading, endPoint: .trailing)
                .frame(width: MKeyBarScrollFade.width)
                .opacity(edges.leading ? 1 : 0)
            Spacer(minLength: 0)
            LinearGradient(colors: [M.surface.opacity(0), M.surface], startPoint: .leading, endPoint: .trailing)
                .frame(width: MKeyBarScrollFade.width)
                .opacity(edges.trailing ? 1 : 0)
        }
        .allowsHitTesting(false)
    }
}

nonisolated enum MKeyBarKeyboard {
    /// 外接键盘时系统只留一条几十点高的快捷栏（或者什么都没有），不算占屏。
    static func coversScreen(frame: CGRect, screenHeight: CGFloat) -> Bool {
        screenHeight - frame.minY > 120
    }
}

/// 系统键盘此刻是不是占着屏幕（全 App 一份）。终端按它决定要不要沿用行高（`TerminalSurfaceLink.rowFillHeld`）：
/// 键盘弹着时终端只是临时变矮，行距不重摊。跟键盘条自己的 `softKeyboardUp` 同一个判据、同一条通知。
@MainActor
final class MSoftKeyboard {
    static let shared = MSoftKeyboard()
    private(set) var isUp = false

    private init() {
        NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil,
                                               queue: .main) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                  let screen = note.object as? UIScreen else { return }
            let up = MKeyBarKeyboard.coversScreen(frame: frame, screenHeight: screen.bounds.height)
            MainActor.assumeIsolated { MSoftKeyboard.shared.isUp = up }
        }
    }
}

/// 面板开关：开面板前记下键盘是否弹着，关面板时还原。
struct MKeyBarPanelSwitch<Panel: Hashable> {
    private var keyboardBeforePanel = false
    /// 键盘条只有一个面板入口：再打开时回到上次看的那一页。
    private(set) var lastPanel: Panel

    init(initial: Panel) { lastPanel = initial }

    /// 面板入口：开着就关，关着就开上次那一页。
    mutating func toggleAny(panel: inout Panel?, softKeyboardUp: Bool,
                            showKeyboard: () -> Void, collapseKeyboard: () -> Void) {
        toggle(panel ?? lastPanel, panel: &panel, softKeyboardUp: softKeyboardUp,
               showKeyboard: showKeyboard, collapseKeyboard: collapseKeyboard)
    }

    /// 面板里切到了另一页（分段）。
    mutating func remember(_ panel: Panel?) {
        if let panel { lastPanel = panel }
    }

    mutating func toggle(_ target: Panel, panel: inout Panel?, softKeyboardUp: Bool,
                         showKeyboard: () -> Void, collapseKeyboard: () -> Void) {
        if panel == target {
            panel = nil
            if keyboardBeforePanel { showKeyboard() }
            return
        }
        if panel == nil { keyboardBeforePanel = softKeyboardUp }
        panel = target
        lastPanel = target
        if softKeyboardUp { collapseKeyboard() }
    }
}

// MARK: - 常驻行的零件

/// 组与组之间多空一点。
struct MKeyBarGap: View {
    var body: some View { Color.clear.frame(width: 4, height: 1) }
}

/// 打开某个面板的图标键；面板开着时点亮。
struct MKeyBarPanelButton: View {
    let symbol: String
    let label: LocalizedStringKey
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) { MKeyIconCap(symbol: symbol, active: active) }
            .buttonStyle(MKeyPressStyle())
            .accessibilityLabel(label)
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// 键盘条里的键的按压样式：反馈同 `MPressStyle`，但不让松手那一拍的动画落到键自己的位置上。
///
/// 系统在按钮松手的那次更新里带着动画，被按的那枚键这一拍里的位置变化会跟着动（别的键不会）。键盘条是整条一起走的
///（`MKeyBar` 的 `geometryGroup`），里面的键只相对键盘条定位：点面板钮开面板时按键行在键盘条里下移一截，
/// 面板钮就从面板顶上慢慢滑到按键行（Duo 录屏 2026-12-07，模拟器真点按复现）。把这一拍继承来的动画挡掉，
/// 缩放和变淡的回弹由 `MPressEffect` 自己限定范围，不受影响。
struct MKeyPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MPressStyle().makeBody(configuration: configuration)
            .transaction { $0.animation = nil }
    }
}

/// 收起 / 弹出键盘。
struct MKeyBarKeyboardButton: View {
    let shown: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            MKeyIconCap(symbol: shown ? "keyboard.chevron.compact.down" : "keyboard")
        }
        .buttonStyle(MKeyPressStyle())
        .accessibilityLabel(shown ? "收起键盘" : "弹出键盘")
    }
}

// MARK: - 面板的零件

struct MKeyBarSectionTitle: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        // 面板定高、键帽不随字号变：标题到辅助功能档也不再变大，别占掉放键的地方。
        Text(title).font(M.sans(11, weight: .semibold, upTo: M.barTextLimit)).foregroundStyle(M.text3)
    }
}

/// 面板里的一组键：标题 + 撑满列宽的键帽网格。
struct MKeyGridSection<Key: Identifiable>: View {
    let title: LocalizedStringKey
    let keys: [Key]
    let label: (Key) -> String
    let action: (Key) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MKeyBarSectionTitle(title)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 46), spacing: 6)], spacing: 6) {
                ForEach(keys) { key in
                    Button { action(key) } label: { MKeyCap(text: label(key), fill: true) }
                        .buttonStyle(MKeyPressStyle())
                }
            }
            .environment(\.layoutDirection, .leftToRight)
        }
    }
}

/// 面板里的一组提示词：点一下发送并提交，长按菜单里可以只填入。
struct MPromptGridSection: View {
    let title: LocalizedStringKey
    let prompts: [String]
    let minWidth: CGFloat
    let mono: Bool
    let submit: (String) -> Void
    let fill: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MKeyBarSectionTitle(title)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minWidth), spacing: 6)], spacing: 6) {
                ForEach(prompts, id: \.self) { prompt in
                    Button { submit(prompt) } label: { cap(prompt) }
                        .buttonStyle(MKeyPressStyle())
                        .mContextMenu(preview: RoundedRectangle(cornerRadius: MRadius.sm)) {
                            Button { fill(prompt) } label: { Label("填入，不发送", systemImage: "text.cursor") }
                        }
                }
            }
        }
    }

    private func cap(_ text: String) -> some View {
        Text(verbatim: text)
            // 键帽和系统键盘一样不随「文字大小」变：格子定宽定高，放大了只剩省略号。
            .font(mono ? M.mono(13, weight: .medium, scales: false) : M.sans(13, weight: .medium, scales: false))
            .foregroundStyle(M.text)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: MKeyCapMetrics.height, maxHeight: MKeyCapMetrics.height,
                   alignment: .leading)
            .background(M.button)
            .clipShape(RoundedRectangle(cornerRadius: MRadius.sm))
            .contentShape(RoundedRectangle(cornerRadius: MRadius.sm))
    }
}

/// AI 面板（终端与远程桌面共用）：启动命令、选项与模式（各端自己的键）、提示词、斜杠命令，底部「编辑短语…」。
///
/// 前台没在跑 AI 命令行时「启动」排最前（要的是先把它开起来），在跑时排最后。只调先后、不藏：判不准时也都点得到。
struct MKeyBarAIPanel<Options: View>: View {
    let phrases: TerminalPhrases
    let agentInForeground: Bool
    let submit: (String) -> Void
    let fill: (String) -> Void
    let edit: () -> Void
    @ViewBuilder let options: () -> Options

    var body: some View {
        Group {
            if agentInForeground {
                options()
                section(.prompt)
                section(.slash)
                section(.launch)
            } else {
                section(.launch)
                options()
                section(.prompt)
                section(.slash)
            }
            MKeyBarEditPhrasesButton(action: edit)
        }
    }

    @ViewBuilder private func section(_ kind: TerminalPhraseKind) -> some View {
        let list = phrases[kind]
        if !list.isEmpty {
            switch kind {
            case .launch:
                MPromptGridSection(title: "启动", prompts: list, minWidth: 150, mono: true, submit: submit, fill: fill)
            case .prompt:
                MPromptGridSection(title: "提示词", prompts: list, minWidth: 150, mono: false, submit: submit, fill: fill)
            case .slash:
                MPromptGridSection(title: "斜杠命令", prompts: list, minWidth: 92, mono: true, submit: submit, fill: fill)
            }
        }
    }
}

/// 面板底部「编辑短语…」：打开短语编辑页（设置 › 终端 › 键盘条短语 的同一页）。
struct MKeyBarEditPhrasesButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("编辑短语…", systemImage: "square.and.pencil")
                .font(M.sans(13, weight: .medium, upTo: M.barTextLimit))
                .foregroundStyle(M.text2)
                .frame(maxWidth: .infinity, minHeight: MKeyCapMetrics.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(MKeyPressStyle())
    }
}

// MARK: - 键帽

enum MKeyCapMetrics {
    static let height: CGFloat = 38
    /// 键帽上下各多算这么多点按区域，加上键帽高度正好是整行 48pt，手指不必瞄准键帽。
    static let verticalHitInset: CGFloat = 5
    static let minWidth: CGFloat = 40
    /// 键帽看得见的那块（在撑高的命中区里竖直居中），与键帽底板同款圆角。
    static var capShape: MCenteredRoundedRect {
        MCenteredRoundedRect(cornerRadius: MRadius.sm, height: height, style: .circular)
    }
}

/// 文字键帽；`active` 时用强调色淡底 + 强调色字（修饰上膛态）。`fill` 时撑满网格列宽。
struct MKeyCap: View {
    let text: String
    var active = false
    var fill = false
    /// 字号。单个符号（回车 ↵）在 13pt 下显得太小，可以放大一点。
    var fontSize: CGFloat = 13
    @Environment(\.mAccent) private var accent

    var body: some View {
        Text(verbatim: text)
            // 键帽和系统键盘一样不随「文字大小」变（见 `M.mono` 的 `scales`）。
            .font(M.mono(fontSize, weight: .medium, scales: false))
            .foregroundStyle(active ? accent : M.text)
            .lineLimit(1)
            .padding(.horizontal, fill ? 4 : 10)
            .frame(minWidth: MKeyCapMetrics.minWidth, maxWidth: fill ? .infinity : nil,
                   minHeight: MKeyCapMetrics.height, maxHeight: MKeyCapMetrics.height)
            .background(active ? M.accentTint : M.button)
            .clipShape(RoundedRectangle(cornerRadius: MRadius.sm))
            .padding(.vertical, fill ? 0 : MKeyCapMetrics.verticalHitInset)
            .contentShape(Rectangle())
            // 命中区上下撑开了；悬停 / 菜单浮起贴着键帽本身。
            .contentShape([.hoverEffect, .contextMenuPreview], MKeyCapMetrics.capShape)
    }
}

struct MKeyIconCap: View {
    let symbol: String
    var active = false
    @Environment(\.mAccent) private var accent

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(active ? accent : M.text)
            .frame(width: MKeyCapMetrics.minWidth, height: MKeyCapMetrics.height)
            .background(active ? M.accentTint : M.button)
            .clipShape(RoundedRectangle(cornerRadius: MRadius.sm))
            .padding(.vertical, MKeyCapMetrics.verticalHitInset)
            .contentShape(Rectangle())
            // 命中区上下撑开了；悬停 / 菜单浮起贴着键帽本身。
            .contentShape([.hoverEffect, .contextMenuPreview], MKeyCapMetrics.capShape)
    }
}

/// 一下一下点的文字键。
struct MKeyButton: View {
    let label: String
    var active = false
    var fontSize: CGFloat = 13
    let action: () -> Void

    var body: some View {
        Button(action: action) { MKeyCap(text: label, active: active, fontSize: fontSize) }
            .buttonStyle(MKeyPressStyle())
    }
}

// MARK: - 长按连发

/// 按住连发的键帽（方向键）。按压状态只取自 Button 本身，不另挂手势：另挂的手势会抢走滚动，
/// 从方向键起手就拖不动快捷条。滚动接管时 `isPressed` 变回 false，连发随之取消。
///
/// `segmentWidth` 不为 nil 时是 `MRepeatingKeySegment` 里的一格：没有自己的底板，宽度定死。
struct MRepeatingKeyButton: View {
    let label: String
    var segmentWidth: CGFloat? = nil
    let action: () -> Void
    @State private var repeater = KeyRepeater()

    var body: some View {
        Button {
            if !repeater.didRepeat { action() }
        } label: {
            if let segmentWidth {
                MKeySegmentCell(text: label, width: segmentWidth)
            } else {
                MKeyCap(text: label)
            }
        }
        .buttonStyle(RepeatingPressStyle { pressed in
            if pressed { repeater.press(action) } else { repeater.release() }
        })
        .onDisappear { repeater.release() }
    }
}

/// 并成一块的几枚连发键（方向键）：几格之间没有间距、共用一块圆角底板，格间 1pt 细线。
/// 每格仍是一个 `MRepeatingKeyButton`——按压状态只取自 Button 的 `isPressed`，不在格子或整块上另挂手势
///（会抢走快捷条的横向滚动，见那里的注释）。命中区和单个键帽一样上下撑到整行。
struct MRepeatingKeySegment<Key: Identifiable>: View {
    let keys: [Key]
    let label: (Key) -> String
    var cellWidth: CGFloat
    let action: (Key) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(keys.enumerated()), id: \.element.id) { index, key in
                MRepeatingKeyButton(label: label(key), segmentWidth: cellWidth) { action(key) }
                    .overlay(alignment: .leading) {
                        if index > 0 {
                            Rectangle().fill(M.divider)
                                .frame(width: 1, height: MKeyCapMetrics.height)
                                .allowsHitTesting(false)
                        }
                    }
            }
        }
        // 底板只画看得见的那 38pt，上下撑开的命中区不画。
        .background { MKeyCapMetrics.capShape.fill(M.button) }
        .environment(\.layoutDirection, .leftToRight)
    }
}

/// 并块里的一格：只有字，底板由整块画。
private struct MKeySegmentCell: View {
    let text: String
    let width: CGFloat

    var body: some View {
        Text(verbatim: text)
            .font(M.mono(14, weight: .medium, scales: false))
            .foregroundStyle(M.text)
            .lineLimit(1)
            .frame(width: width, height: MKeyCapMetrics.height)
            .padding(.vertical, MKeyCapMetrics.verticalHitInset)
            .contentShape(Rectangle())
            .contentShape([.hoverEffect, .contextMenuPreview],
                          MCenteredRoundedRect(cornerRadius: MRadius.sm, height: MKeyCapMetrics.height,
                                               style: .circular))
    }
}

private struct RepeatingPressStyle: ButtonStyle {
    let onPressChange: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        MKeyPressStyle().makeBody(configuration: configuration)
            .onChange(of: configuration.isPressed) { _, pressed in onPressChange(pressed) }
    }
}

@MainActor
final class KeyRepeater {
    /// 这次按压已经连发过：松手时 Button 还会触发一次，不能多发。下一次按下时复位。
    private(set) var didRepeat = false
    private var task: Task<Void, Never>?

    func press(_ action: @escaping () -> Void) {
        task?.cancel()
        didRepeat = false
        task = Task {
            guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
            didRepeat = true
            while !Task.isCancelled {
                action()
                try? await Task.sleep(for: .milliseconds(70))
            }
        }
    }

    func release() {
        task?.cancel()
        task = nil
    }
}

/// 报窗口根视图的底部安全区（UIKit 的安全区不含键盘，只有 Home 条那一截）。
private struct MWindowBottomInsetProbe: UIViewRepresentable {
    let onChange: (CGFloat) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onChange = onChange
        view.report()
    }

    final class ProbeView: UIView {
        var onChange: ((CGFloat) -> Void)?
        private var reported: CGFloat?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }

        func report() {
            guard let root = window?.rootViewController?.view else { return }
            let bottom = root.safeAreaInsets.bottom
            guard bottom != reported else { return }
            reported = bottom
            // 布局途中不改 SwiftUI 的状态，下一轮再交出去。
            DispatchQueue.main.async { [weak self] in self?.onChange?(bottom) }
        }
    }
}

/// 键盘条贴着屏幕底边时，Home 条那一截安全区只留一点，其余还给正文。
///
/// 全面屏的底部安全区是 34pt（横握 21pt），整段空着太浪费（实机反馈：Duo 上键盘条下面空出一大条）。
/// Home 条本身只占最下面约 13pt；最后一行的命中区（键帽上下各多 5pt）下面再留 10pt，
/// 看得见的键帽就停在 15pt 处，不压 Home 条。安全区本来就比这小（或者键盘弹着、不贴底边）时照原样。
/// 窗口的大小与下面两个角的圆角半径（iPhone 上就是屏幕的圆角）。读不到（iOS 26 以下）时半径为 0，不让。
nonisolated struct MWindowCorners: Equatable, Sendable {
    var size: CGSize = .zero
    var bottomLeft: CGFloat = 0
    var bottomRight: CGFloat = 0
}

/// 键盘条两端的键让开窗口下面的圆角。
///
/// 键帽是圆角矩形（半径 `MRadius.sm`），屏幕角是半径 R 的圆弧。要求键帽的那个角离圆弧至少 `base`——
/// 和它离屏幕底边、离直边留的一样多。键帽离底边 g：外角那段圆的圆心在 (s + r, H − g − r)，屏幕圆弧的圆心在
/// (R, H − R)，两圆心距离不超过 R − r − base 即可，由此解出离侧边至少 s。键帽高过圆弧（g + r ≥ R）时不用让。
enum MKeyBarCornerClearance {
    /// 键帽可见那块的高度与圆角：行里的键在行高中竖直居中。
    static let capHeight = MKeyCapMetrics.height
    static let capRadius = MRadius.sm
    /// 两端的键平时离行边沿的距离（也是键帽离屏幕圆弧至少要留的距离）。
    static let baseMargin: CGFloat = 10

    /// 一端的键离行边沿要多远。`row` 与 `corners.size` 在同一个坐标系（窗口）。
    static func padding(base: CGFloat, row: CGRect, corners: MWindowCorners, edge: HorizontalEdgeSide) -> CGFloat {
        guard row.width > 0, corners.size.width > 0 else { return base }
        // 只管露在窗口里的那一行。藏着的标签页、收起的工作区把整格挪到屏外（实机：x ≈ −99 700），按它离窗口边算出
        // 的边距大得离谱；边距又让这一行更宽、更往外，下一轮再大一倍（−199 000），整排键盘条撑破工作区的布局。
        let slack: CGFloat = 1
        guard row.minX >= -slack, row.maxX <= corners.size.width + slack,
              row.minY >= -slack, row.maxY <= corners.size.height + slack else { return base }
        let radius = edge == .left ? corners.bottomLeft : corners.bottomRight
        let capBottom = row.midY + capHeight / 2
        let gap = corners.size.height - capBottom
        let fromSide = sideInset(cornerRadius: radius, capBottomGap: gap, capRadius: capRadius, margin: base)
        let rowEdge = edge == .left ? row.minX : corners.size.width - row.maxX
        // 再兜一层：让圆角最多让出一个圆角半径，算出更大的一定是坐标不对。
        return min(max(base, (fromSide - rowEdge).rounded(.up)), base + radius)
    }

    /// 键帽离侧边至少多远（只算圆角，不含平时的边距）。
    static func sideInset(cornerRadius R: CGFloat, capBottomGap g: CGFloat, capRadius r: CGFloat,
                          margin m: CGFloat) -> CGFloat {
        let dy = R - g - r
        guard R > 0, dy > 0 else { return 0 }
        let allowed = R - r - m
        // 底边留得比 margin 还少：整个键挪出圆角那一段。
        guard allowed > dy else { return R - r }
        return R - r - (allowed * allowed - dy * dy).squareRoot()
    }

    /// `sideInset` 反过来：键帽离侧边只有 `side` 时，键帽下沿离屏幕底边至少多高，它的外角才离圆弧不少于 `margin`。
    /// `side` 等于 `margin`（平时的边距）时就是 `R − r`：键帽的圆角整个落在屏幕圆角开始弯之上。没有圆角时为 0。
    static func capBottomGap(forSideInset side: CGFloat, cornerRadius R: CGFloat, capRadius r: CGFloat,
                             margin m: CGFloat) -> CGFloat {
        guard R > 0 else { return 0 }
        let allowed = R - r - m
        // 离侧边已经超出整段圆角：贴着底边也碰不到圆弧。
        let dx = R - r - side
        guard allowed > 0, dx > 0 else { return dx > 0 ? R - r : 0 }
        let dy = dx >= allowed ? 0 : (allowed * allowed - dx * dx).squareRoot()
        return max(0, R - r - dy)
    }

    enum HorizontalEdgeSide { case left, right }
}

/// 读窗口大小和下面两个角的圆角半径。iOS 26 起用 `containerConcentric`：一个铺满窗口的视图与容器同心，
/// 它的圆角就是窗口（iPhone 上即屏幕）的圆角。
private struct MWindowCornerProbe: UIViewRepresentable {
    let onChange: (MWindowCorners) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onChange = onChange
    }

    final class ProbeView: UIView {
        var onChange: ((MWindowCorners) -> Void)?
        private var reported: MWindowCorners?
        /// 铺满窗口、与容器同心的那个视图（看不见，只用来读圆角）。
        private let concentric = UIView()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        override func traitCollectionDidChange(_ previous: UITraitCollection?) {
            super.traitCollectionDidChange(previous)
            report()
        }

        private func report() {
            guard let window else { return }
            var corners = MWindowCorners(size: window.bounds.size)
            if #available(iOS 26.0, *) {
                if concentric.superview !== self {
                    concentric.isUserInteractionEnabled = false
                    concentric.cornerConfiguration = .corners(radius: .containerConcentric())
                    addSubview(concentric)
                }
                concentric.frame = convert(window.bounds, from: window)
                corners.bottomLeft = concentric.effectiveRadius(corner: .bottomLeft)
                corners.bottomRight = concentric.effectiveRadius(corner: .bottomRight)
            }
            guard corners != reported else { return }
            reported = corners
            // 布局途中不改 SwiftUI 的状态，下一轮再交出去。
            DispatchQueue.main.async { [weak self] in self?.onChange?(corners) }
        }
    }
}

// MARK: - 贴着屏幕底边的一行底栏

extension View {
    /// 贴着屏幕底边的一行底栏（文件页底栏）的左右边距：平时 `base`，贴着屏幕下面两个圆角时再往里让，同键盘条两端的键
    /// （`MKeyBarCornerClearance`）。加在那一行上（上下边距之前）。
    func mBottomRowPadding(_ base: CGFloat) -> some View { modifier(MBottomRowPadding(base: base)) }

    /// 底栏往下伸进 Home 条那一截，只留 `MKeyBarBottomInset.kept`，其余还给正文（同键盘条）。加在底色之后：
    /// 底色自己铺到屏幕底边（`ignoresSafeAreaEdges`），这里只把报给外面的高度减掉。下面是键盘时一点都不收。
    func mReclaimsBottomSafeArea() -> some View { modifier(MReclaimsBottomSafeArea()) }
}

private struct MBottomRowPadding: ViewModifier {
    let base: CGFloat
    @State private var rowFrame: CGRect = .zero
    @State private var windowCorners = MWindowCorners()
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        let left = MKeyBarCornerClearance.padding(base: base, row: rowFrame, corners: windowCorners, edge: .left)
        let right = MKeyBarCornerClearance.padding(base: base, row: rowFrame, corners: windowCorners, edge: .right)
        let ltr = layoutDirection == .leftToRight
        content
            .padding(.leading, ltr ? left : right)
            .padding(.trailing, ltr ? right : left)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rowFrame = $0 }
            .background { MWindowCornerProbe { windowCorners = $0 } }
    }
}

private struct MReclaimsBottomSafeArea: ViewModifier {
    @State private var bottomSafeArea: CGFloat = 0
    @State private var windowBottomSafeArea: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .padding(.bottom, -MKeyBarBottomInset.reclaimed(safeAreaBottom: bottomSafeArea,
                                                            containerBottom: windowBottomSafeArea))
            // 量的是收回之后、仍在安全区内的这一块（见 `MKeyBar` 同一处）。
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomSafeArea = $0 }
            .background { MWindowBottomInsetProbe { windowBottomSafeArea = $0 } }
    }
}

nonisolated enum MKeyBarBottomInset {
    static let kept: CGFloat = 10

    /// 从底部安全区里收回多少点。`containerBottom` 是窗口的（不算键盘）：比键盘条读到的小，说明下面是键盘，一点都不收。
    static func reclaimed(safeAreaBottom: CGFloat, containerBottom: CGFloat) -> CGFloat {
        guard safeAreaBottom <= containerBottom + 0.5 else { return 0 }
        return max(safeAreaBottom - kept, 0)
    }

    /// 键盘条不到这么宽，才为了两端不让圆角少往下伸。伸到底时两端各要往里让一截（iPhone 18 Pro 约 34pt，比平时
    /// 多 24pt）：402pt 宽的键盘条让完，第一屏放不下整块方向键；横屏、Duo 展开、iPad 这些宽的不差这一点宽度，
    /// 高度反而紧，照旧伸到底（实机：Duo 展开横屏不伸时键下面空着 40 多点）。
    static let liftBelowBarWidth: CGFloat = 480

    /// 键盘条往下伸多少。宽的（`barWidth` 不小于 `liftBelowBarWidth`）同上面那条规则：伸到底，两端由
    /// `MKeyBarCornerClearance` 往里让开圆角。窄的再以「两端的键不用为屏幕圆角额外往里让」为限——键帽下沿离屏幕底边
    /// 不低于 `MKeyBarCornerClearance.capBottomGap(forSideInset: sideMargin…)`，两端就只留平时的 `sideMargin`；
    /// 伸到那里就不再伸，安全区本来就不够高时一点也不伸（两端仍由 `MKeyBarCornerClearance` 兜底让开）。
    ///
    /// 只看安全区、窗口圆角、键盘条的宽度与常量，不看行的上下位置：收回量变了行跟着挪，但输入不变，不会来回牵动。
    /// `cornerRadius` 为 0（没有圆角，或还没读到）、`barWidth` 为 0（还没量到）时同上面那条规则。
    @MainActor static func reclaimed(safeAreaBottom: CGFloat, containerBottom: CGFloat, cornerRadius: CGFloat,
                          barWidth: CGFloat,
                          capRadius: CGFloat = MKeyBarCornerClearance.capRadius,
                          hitInset: CGFloat = MKeyCapMetrics.verticalHitInset,
                          sideMargin: CGFloat = MKeyBarCornerClearance.baseMargin) -> CGFloat {
        let most = reclaimed(safeAreaBottom: safeAreaBottom, containerBottom: containerBottom)
        guard most > 0 else { return 0 }
        guard barWidth > 0, barWidth < liftBelowBarWidth else { return most }
        let capGap = MKeyBarCornerClearance.capBottomGap(forSideInset: sideMargin, cornerRadius: cornerRadius,
                                                         capRadius: capRadius, margin: sideMargin)
        // 行的下沿比键帽下沿低一个命中区外沿（`verticalHitInset`）。
        let rowGap = max(kept, capGap - hitInset)
        return min(most, max(0, safeAreaBottom - rowGap))
    }
}
