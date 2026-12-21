import PhotosUI
import SwiftUI
import UIKit

/// 键盘条上的一个键：`label` 显示文本、`send` 是它在普通模式下的字节序列——既是这个键的身份（`GhosttyKeyBarMapping`
/// 按它对到终端按键，由终端按当前模式编码），也是没有 surface 可编码时的退路。
struct TerminalKey: Identifiable, Hashable {
    let label: String
    let send: String
    var id: String { label }

    init(_ label: String, _ send: String) {
        self.label = label
        self.send = send
    }

    /// 符号键：显示什么就发什么。
    init(symbol: String) {
        self.init(symbol, symbol)
    }
}

enum TerminalKeyCatalog {
    static let enter = TerminalKey("↵", "\r")
    static let escape = TerminalKey("esc", "\u{1b}")
    static let shiftTab = TerminalKey("⇧Tab", "\u{1b}[Z")

    static let tab = TerminalKey("tab", "\t")
    static let interrupt = TerminalKey("^C", "\u{03}")

    static let leading = [escape, tab]
    /// 方向键：并成一块（`MRepeatingKeySegment`），长按连发。
    static let arrows = [
        TerminalKey("←", "\u{1b}[D"), TerminalKey("↑", "\u{1b}[A"),
        TerminalKey("↓", "\u{1b}[B"), TerminalKey("→", "\u{1b}[C"),
    ]
    static let shellSymbols = ["/", "|", "~", "-"].map { TerminalKey(symbol: $0) }

    /// 常驻行（中间滚动的那一段）里的一项：直接发的键，或者终端自己处理的键（修饰、粘贴、查找）。
    enum RowItem: Hashable {
        case key(TerminalKey)
        /// 整块方向键（`arrows`）。
        case arrows
        case control, alt
        case paste, search
    }

    /// 常驻行的分组（组间多空一点，`MKeyBarGap`），按「手机竖屏第一屏放得下什么」排：
    /// esc / tab 与方向键在最前（shell 补全、翻历史、AI 命令行里选选项都靠它们）；修饰键和 ^C 其次；
    /// 再往后是 ⇧Tab（Claude Code / Codex 切模式，手机键盘打不出）、粘贴、查找，最后是命令行符号。
    /// 回车不在这里：它固定在最右、键盘钮左边（`enter`，只在系统键盘没占着屏幕时出现，见 `TerminalKeyBarLayout`）。
    static let row: [[RowItem]] = [
        leading.map(RowItem.key),
        [.arrows],
        [.control, .alt, .key(interrupt)],
        [.key(shiftTab), .paste, .search],
        shellSymbols.map(RowItem.key),
    ]

    /// 常驻行里直接发出去的键（方向键展开），按行里的先后。不含修饰、粘贴、查找与固定在最右的回车。
    static var rowKeys: [TerminalKey] {
        row.joined().flatMap { item -> [TerminalKey] in
            switch item {
            case .key(let key): return [key]
            case .arrows: return arrows
            case .control, .alt, .paste, .search: return []
            }
        }
    }

    /// home/end 用 xterm 普通光标态序列。
    static let navigation = [
        TerminalKey("home", "\u{1b}[H"), TerminalKey("end", "\u{1b}[F"),
        TerminalKey("pgUp", "\u{1b}[5~"), TerminalKey("pgDn", "\u{1b}[6~"),
        TerminalKey("del", "\u{1b}[3~"), TerminalKey("ins", "\u{1b}[2~"),
        TerminalKey("⌫", "\u{7f}"), shiftTab,
    ]
    static let control = [
        TerminalKey("^A", "\u{01}"), TerminalKey("^C", "\u{03}"),
        TerminalKey("^D", "\u{04}"), TerminalKey("^E", "\u{05}"),
        TerminalKey("^K", "\u{0b}"), TerminalKey("^L", "\u{0c}"),
        TerminalKey("^R", "\u{12}"), TerminalKey("^U", "\u{15}"),
        TerminalKey("^W", "\u{17}"), TerminalKey("^Z", "\u{1a}"),
    ]
    /// F1–F4 用 SS3，F5–F12 用 CSI ~ 序列，对齐 xterm。
    static let function = [
        TerminalKey("F1", "\u{1b}OP"), TerminalKey("F2", "\u{1b}OQ"),
        TerminalKey("F3", "\u{1b}OR"), TerminalKey("F4", "\u{1b}OS"),
        TerminalKey("F5", "\u{1b}[15~"), TerminalKey("F6", "\u{1b}[17~"),
        TerminalKey("F7", "\u{1b}[18~"), TerminalKey("F8", "\u{1b}[19~"),
        TerminalKey("F9", "\u{1b}[20~"), TerminalKey("F10", "\u{1b}[21~"),
        TerminalKey("F11", "\u{1b}[23~"), TerminalKey("F12", "\u{1b}[24~"),
    ]
    static let symbols = [
        "/", "\\", "|", "~", "-", "_", "=", "+", ":", ";", ",", ".", "?", "!",
        "@", "#", "$", "%", "^", "&", "*", "(", ")", "[", "]", "{", "}", "<", ">",
    ].map { TerminalKey(symbol: $0) }

    /// AI 命令行里的选择题和模式切换：手机键盘打不出 ⇧Tab，确认项也不用先弹键盘。只发按键，不带回车。
    static let agentKeys = [
        TerminalKey(symbol: "1"), TerminalKey(symbol: "2"), TerminalKey(symbol: "3"),
        enter, escape, shiftTab,
    ]
}

// MARK: - 终端快捷键条

/// 键盘条随宽度、随系统键盘变的那几处（纯函数，用例直接核）。
nonisolated enum TerminalKeyBarLayout {
    /// 方向键块每格的宽度。
    static let arrowCellWidth: CGFloat = 33
    /// 窄的一档：Duo 外屏竖握扣掉侧列只剩约 382pt，按 33 排第四个方向键会被切掉一截。
    static let narrowArrowCellWidth: CGFloat = 30
    /// 键盘条不到这么宽就用窄的一档。402pt 按 33 放得下 esc、tab 与整块方向键：键盘收着时键盘条只往下伸到两端不用
    /// 让屏幕圆角为止（`MKeyBarBottomInset`），屏幕圆角大过底部安全区的机型（iPhone 18 Pro：62 对 34）两端仍多让 3pt，
    /// 靠方向键块前后不多空（`gapBeforeGroup`）补回来。
    static let narrowBarWidth: CGFloat = 400

    /// 窄的一档（`barWidth` 是整条键盘条的宽度；还没量到（0）时按宽的排）。
    static func isNarrow(barWidth: CGFloat) -> Bool { barWidth > 0 && barWidth < narrowBarWidth }

    static func arrowCellWidth(barWidth: CGFloat) -> CGFloat {
        isNarrow(barWidth: barWidth) ? narrowArrowCellWidth : arrowCellWidth
    }

    /// 常驻行第 `index` 组前面要不要多空一点（`MKeyBarGap`）。方向键块前后不多空，只留平常的间距（设计稿如此；
    /// 也是为了键盘收着时整块方向键在第一屏放得下）；其余组之间照旧多空一点。
    @MainActor static func gapBeforeGroup(at index: Int,
                                          in row: [[TerminalKeyCatalog.RowItem]] = TerminalKeyCatalog.row) -> Bool {
        guard index > 0, index < row.count else { return false }
        return row[index] != [.arrows] && row[index - 1] != [.arrows]
    }

    /// 回车固定在最右：系统键盘占着屏幕时不放（系统键盘自己有回车），键盘收着、外接键盘时放。
    static func showsPinnedEnter(softKeyboardUp: Bool) -> Bool { !softKeyboardUp }
}

/// 终端的快捷键条：外壳与键帽见 `MKeyBar`（远程桌面共用），这里只管发什么给终端。
///
/// 常驻行：最左固定一个面板入口（按键 / AI 两个面板共用，面板顶上分段切换），中间滚动的是直接发的键
///（顺序见 `TerminalKeyCatalog.row`），最右固定回车（系统键盘收着时）和键盘钮。
struct TerminalKeyBar: View {
    enum Panel: Hashable { case prompts, keys }

    let controller: MobileTerminalController
    /// 前台在跑 AI 命令行（见 `TermTab.agentInForeground`）。只决定 AI 面板里各组的先后，不藏任何一组：
    /// 没装 shell 集成、不报状态的主机上它判不准。
    let agentInForeground: Bool
    @State private var panel: Panel?
    @State private var panels = MKeyBarPanelSwitch<Panel>(initial: .prompts)
    @State private var softKeyboardUp = false
    @State private var pickingPhoto = false
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var pickingFile = false
    @State private var editingPhrases = false
    /// 整条键盘条的宽度：窄到一定程度方向键收一档（`TerminalKeyBarLayout.arrowCellWidth`）。
    @State private var barWidth: CGFloat = 0
    @AppStorage(DefaultsKey.terminalKeyBarPhrases) private var phrasesRaw = ""

    /// `panel` 的初值。生产侧一律省略（收起），探针和样式画廊用它把面板也挂起来。
    init(controller: MobileTerminalController, agentInForeground: Bool = false, panel: Panel? = nil) {
        self.controller = controller
        self.agentInForeground = agentInForeground
        _panel = State(initialValue: panel)
    }

    static let tabs: [(value: Panel, label: String)] = [
        (.prompts, String(localized: "AI")), (.keys, String(localized: "按键")),
    ]

    var body: some View {
        MKeyBar(panel: $panel, softKeyboardUp: $softKeyboardUp, tabs: Self.tabs) {
            MKeyBarPanelButton(symbol: "square.grid.2x2", label: "按键与 AI 短语", active: panel != nil) {
                panels.toggleAny(panel: &panel, softKeyboardUp: softKeyboardUp,
                                 showKeyboard: controller.showKeyboard, collapseKeyboard: controller.collapseKeyboard)
            }
        } row: {
            keyRow
        } trailing: {
            if TerminalKeyBarLayout.showsPinnedEnter(softKeyboardUp: softKeyboardUp) {
                // 强调色淡底：键盘收着、看 AI 输出时最常按的就是它。
                MKeyButton(label: TerminalKeyCatalog.enter.label, active: true, fontSize: 15) {
                    send(TerminalKeyCatalog.enter)
                }
            }
            MKeyBarKeyboardButton(shown: controller.keyboardShown) {
                if controller.keyboardShown { controller.collapseKeyboard() } else { controller.showKeyboard() }
            }
        } content: { panel in
            panelContent(panel)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
        // 贴图的进度 / 结果浮在键盘条上方，不挤终端的行数。
        .overlay(alignment: .top) { imageNote.alignmentGuide(.top) { $0[.bottom] + 8 } }
        .animation(.easeOut(duration: 0.15), value: controller.imageNote)
        // `.current`：视频原样交过来，不先转码（几百 MB 的视频转一遍要很久）；HEIC 图片由编码那步转。
        .photosPicker(isPresented: $pickingPhoto, selection: $pickedPhoto,
                      matching: controller.acceptsVideos ? .any(of: [.images, .videos]) : .images,
                      preferredItemEncoding: .current)
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            pickedPhoto = nil
            controller.sendPaste { try await TerminalPasteSource.picked(item) }
        }
        // 收得了任意文件（直连 SSH、远控 Mac 的本机 shell）就什么都能选；Mac 上的 SSH 终端只收图片。
        .fileImporter(isPresented: $pickingFile,
                      allowedContentTypes: controller.acceptsVideos ? [.item] : [.image]) { result in
            guard case .success(let url) = result else { return }
            let allowsFiles = controller.acceptsVideos
            controller.sendPaste { try await TerminalPasteSource.imported(url, allowsFiles: allowsFiles) }
        }
        .onChange(of: panel) { _, panel in panels.remember(panel) }
        // 面板开着时终端只是临时变矮：行高不重摊（`GhosttyTerminalBridge.keyPanelOpen`）。
        .onChange(of: panel != nil, initial: true) { _, open in controller.terminal.keyPanelOpen = open }
        .sheet(isPresented: $editingPhrases) {
            TerminalPhrasesScreen(showsDone: true)
        }
    }

    @ViewBuilder private var imageNote: some View {
        if let note = controller.imageNote {
            MKeyBarNote(text: note.text, progress: note.progress)
                .padding(.horizontal, 10)
                .transition(.opacity)
        }
    }

    // MARK: 常驻行

    @ViewBuilder private var keyRow: some View {
        ForEach(Array(TerminalKeyCatalog.row.enumerated()), id: \.offset) { index, group in
            if TerminalKeyBarLayout.gapBeforeGroup(at: index) { MKeyBarGap() }
            ForEach(group, id: \.self) { item in rowItem(item) }
        }
    }

    @ViewBuilder private func rowItem(_ item: TerminalKeyCatalog.RowItem) -> some View {
        switch item {
        case .key(let key):
            MKeyButton(label: key.label) { send(key) }
        case .arrows:
            MRepeatingKeySegment(keys: TerminalKeyCatalog.arrows, label: \.label,
                                 cellWidth: TerminalKeyBarLayout.arrowCellWidth(barWidth: barWidth),
                                 action: send)
        case .control:
            modifierKey("ctrl", armed: controller.controlArmed) { controller.toggleControl() }
        case .alt:
            modifierKey("alt", armed: controller.altArmed) { controller.toggleAlt() }
        case .paste:
            pasteKey
        case .search:
            searchKey
        }
    }

    /// 回滚区查找：开着时再点一下关掉。
    private var searchKey: some View {
        Button {
            if controller.search.isPresented { controller.search.dismiss() } else { controller.search.present() }
        } label: {
            MKeyIconCap(symbol: "magnifyingglass", active: controller.search.isPresented)
        }
        .buttonStyle(MKeyPressStyle())
        .accessibilityLabel("查找")
    }

    /// 上膛之后多半是要接着在系统键盘上打一个字符（Ctrl+C），所以顺手把键盘弹出来；接着点键盘条上的键也行（Ctrl+←）。
    private func modifierKey(_ label: String, armed: Bool, toggle: @escaping () -> Void) -> some View {
        MKeyButton(label: label, active: armed) {
            toggle()
            if !armed { controller.showKeyboard() }
        }
    }

    /// 粘贴：剪贴板里的（图片 / 视频传成文件，文字照系统粘贴，「文件」里拷贝的文件也传），或从相册、「文件」里选一项。
    /// 直连服务器传成 `/tmp` 下的文件并粘上路径（视频与文件按文件流式传）。远控 Mac 的本机 shell：图片放进 Mac 剪贴板再按
    /// Ctrl+V（Claude Code 等从剪贴板读图），视频与文件传到那台 Mac 的 `/private/tmp` 再粘上路径，Agent 自己去读。
    /// Mac 上的 SSH 终端只收图片，相册与「文件」里也只给选图片。
    /// 后端收不了图片（测试的假传输）时只有剪贴板里的文字，不弹菜单。
    @ViewBuilder private var pasteKey: some View {
        if controller.acceptsImages {
            MMenu {
                Button { controller.pasteClipboard() } label: {
                    Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                }
                Button { pickingPhoto = true } label: { Label("从相册选择…", systemImage: "photo.on.rectangle") }
                Button { pickingFile = true } label: { Label("从文件选择…", systemImage: "folder") }
            } label: {
                MKeyIconCap(symbol: "doc.on.clipboard")
            }
            .accessibilityLabel("粘贴")
        } else {
            Button { controller.pasteClipboard() } label: { MKeyIconCap(symbol: "doc.on.clipboard") }
                .buttonStyle(MKeyPressStyle())
                .accessibilityLabel("从剪贴板粘贴")
        }
    }

    /// 发送一个键。上膛的 Ctrl / Alt 作用在这个键上（Ctrl 上膛后点 ← 发 Ctrl+←），用完自己复位。
    private func send(_ key: TerminalKey) {
        controller.sendKey(key)
    }

    // MARK: 面板

    @ViewBuilder private func panelContent(_ panel: Panel) -> some View {
        switch panel {
        case .prompts:
            MKeyBarAIPanel(phrases: TerminalPhrases.decode(phrasesRaw), agentInForeground: agentInForeground,
                           submit: submit, fill: fill, edit: { editingPhrases = true }) {
                keySection("选项与模式", TerminalKeyCatalog.agentKeys)
            }
        case .keys:
            keySection("导航", TerminalKeyCatalog.navigation)
            keySection("Ctrl", TerminalKeyCatalog.control)
            keySection("功能键", TerminalKeyCatalog.function)
            keySection("符号", TerminalKeyCatalog.symbols)
        }
    }

    private func keySection(_ title: LocalizedStringKey, _ keys: [TerminalKey]) -> some View {
        MKeyGridSection(title: title, keys: keys, label: \.label, action: send)
    }

    /// 发完收起面板、不弹键盘：接下来是看 AI 输出。启动命令同样走这里（括号粘贴 + 隔一下回车，shell 照样认）。
    private func submit(_ prompt: String) {
        panel = nil
        controller.clearStickyModifiers()
        controller.submitPrompt(prompt)
    }

    /// 只填入：接下来要接着打字，键盘弹出来（键盘回来时面板会自己让位）。
    private func fill(_ prompt: String) {
        panel = nil
        controller.clearStickyModifiers()
        controller.insertPrompt(prompt)
        controller.showKeyboard()
    }
}

/// 浮在键盘条上方的一条提示（贴图的进度 / 结果），进行中时字下面带一条进度条。它压在终端的字上面，底必须不透明：`M.button` 只是一层
/// 白 8% / 黑 4% 的淡色，单用它字会从下面透上来（1090 实测）。所以先垫工作面的底色，再叠键帽那层淡色，
/// 外加一圈分区线把它和同色的终端分开。
struct MKeyBarNote: View {
    let text: String
    /// 0...1；nil = 不带进度条。
    var progress: Double?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MRadius.sm)
        VStack(alignment: .leading, spacing: 5) {
            Text(text)
                .font(M.sans(12, weight: .medium))
                .foregroundStyle(M.text)
                .lineLimit(2)
            if let progress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(M.accentInk)
                    .frame(width: 180)
                    .accessibilityLabel(text)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(M.button)
        .background(M.surface)
        .clipShape(shape)
        .overlay { shape.strokeBorder(M.divider, lineWidth: 1) }
    }
}

