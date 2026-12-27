import AppKit
import UDesignKit

/// Code 标签页右边的「新会话」起始页：选目录、选工具（不止一种时）、开始。什么都没选时（刚打开、点了侧栏顶上的「＋」、
/// 跑着的会话结束了）右边就是它。居中一小块，不铺成整页表单。
///
/// 目录：候选现算（`CodeTabModel.newSessionDirectoryChoices`），选了写回 `newSessionDirectory`；最后一项「选择文件夹…」
/// 本机用系统的文件夹面板，SSH 主机弹一个小面板输入路径（经这个标签页的文件通道核对）。
/// 工具：`newSessionTools`（依赖目录），默认上一次用的那种（`DefaultsKey.codeNewSessionTool`，只存本机）。
final class CodeTabNewSessionPage: SettingsSectionView {
    private let code: CodeTabModel
    private let history: AgentHistoryModel
    private let storedTool: Preference<String>

    /// 表单那一块的宽度。
    static let formWidth: CGFloat = 360

    private var home: String? { code.connection?.homeDirectory }
    private var tools: [AgentHistoryTool] { history.newSessionTools(directory: code.newSessionDirectory) }
    private var tool: AgentHistoryTool? { AgentHistoryNewSessionPlaces.preferredTool(stored: storedTool.value, among: tools) }

    init(code: CodeTabModel, history: AgentHistoryModel, store: UserDefaults) {
        self.code = code
        self.history = history
        storedTool = Preference(DefaultsKey.codeNewSessionTool, default: "", store: store)
        super.init()

        let heading = UDLabel(AgentHistoryText.newSession, style: .section, lines: 1)
        heading.markAsHeading()
        let toolSlot = SlotView()
        // 不绑回车：这一页和终端同在一个窗口里（别的标签页、别的分屏、侧栏的搜索框），整窗的默认按钮会把
        // 打给它们的回车截走。
        let start = UDButtonView("", height: 34) { [weak self] in self?.start() }
        let reason = UDLabel(style: .label, color: UDNSColor.text3, yieldsWidth: true)
        reason.alignment = .center
        // 本机的 Code 标签页：也能在这里开一个控制台（常驻的 Claude，聊天与审批），和新会话同在「＋」后面。
        let console = UDButtonView(String(localized: "新建控制台…"), style: .link) { code.newConsole() }
        let consoleHint = UDLabel(String(localized: "常驻一个 Claude Code，在这里聊天、批准它的计划"), style: .label, color: UDNSColor.text3, yieldsWidth: true)
        consoleHint.alignment = .center
        let consoles = NSStackView(views: [console, consoleHint])
        let form = UDDialogStack.group([Self.field(AgentHistoryText.newSessionDirectoryLabel, directoryPicker()), toolSlot, start, reason], spacing: 12)
        form.setCustomSpacing(18, after: toolSlot)
        form.setCustomSpacing(8, after: start)
        let column = NSStackView(views: [UDSymbolView("plus.bubble", size: 28, weight: .light, color: UDNSColor.text3), heading, form, consoles])
        for stack in [consoles, column] { stack.orientation = .vertical }
        consoles.spacing = 2
        column.spacing = 12
        column.setCustomSpacing(20, after: heading)
        column.setCustomSpacing(22, after: form)
        // 按钮、分段控件平时贴着文字，在这里要撑满这一列。
        for view in [start, form, toolSlot] as [NSView] { view.setContentHuggingPriority(.init(1), for: .horizontal) }
        let width = form.widthAnchor.constraint(equalToConstant: Self.formWidth)
        width.priority = .defaultHigh
        width.isActive = true
        fill(with: CenteredView(column, maxWidth: Self.formWidth))

        observe { [weak self] in
            guard let self else { return }
            let directory = code.newSessionDirectory, tools = tools, tool = tool
            start.title = AgentHistoryText.newSessionStartTitle(tool: tool, toolCount: tools.count)
            start.isEnabled = tool != nil && directory != nil
            FormParts.show(AgentHistoryText.newSessionBlockedReason(directory: directory, tools: tools), in: reason)
            consoles.isHidden = !code.allowsConsoles
        }
        observe(distinct: { [weak self] in self?.tools ?? [] }, apply: { [weak self] tools in toolSlot.show(self?.toolPicker(tools)) })
    }

    private static func field(_ label: String, _ content: NSView) -> NSView {
        let title = UDLabel(label, style: FormParts.sectionTitle, color: UDNSColor.text3, lines: 1)
        title.markAsHeading()
        return UDDialogStack.group([title, content], spacing: 6)
    }

    private func toolPicker(_ tools: [AgentHistoryTool]) -> NSView? {
        guard tools.count > 1, let tool else { return nil }
        let picker = UDSegmentedView(selection: tool, options: tools.map { (value: $0, label: $0.displayName) }, fillsWidth: true) { [storedTool] in storedTool.value = $0.rawValue }
        picker.setAccessibilityLabel(AgentHistoryText.newSessionToolLabel)
        picker.setContentHuggingPriority(.init(1), for: .horizontal)
        observe { [weak self, weak picker] in if let tool = self?.tool { picker?.selection = tool } }
        return Self.field(AgentHistoryText.newSessionToolLabel, picker)
    }

    private func start() {
        guard let tool, let directory = code.newSessionDirectory else { return }
        storedTool.value = tool.rawValue
        code.startNewSession(tool: tool, in: directory)
    }

    // MARK: - 目录

    private func directoryPicker() -> NSView {
        let field = SelectField("") { [weak self] () -> [UDMenuItem] in
            // 点开时才算候选（本机那一份要逐个看目录还在不在）。
            guard let self else { return [] }
            return code.newSessionDirectoryChoices.map { choice in
                UDMenuItem(label: AgentHistoryNewSessionPlaces.displayPath(choice, home: self.home), active: choice == self.code.newSessionDirectory) { [code = self.code] in code.chooseNewSessionDirectory(choice) }
            } + [.divider(), UDMenuItem(label: AgentHistoryText.chooseFolder, systemImage: "folder.badge.plus") { [weak self] in self?.chooseFolder() }]
        }
        observe { [weak self] in
            guard let self else { return }
            let directory = code.newSessionDirectory
            field.show(directory.map { AgentHistoryNewSessionPlaces.displayPath($0, home: home) } ?? AgentHistoryText.newSessionNoDirectory, symbol: "folder", tint: UDNSColor.text3,
                       color: directory == nil ? UDNSColor.text3 : UDNSColor.text)
            // 悬停看全路径（显示的可能被中间截断、主目录缩成了 `~`）。
            field.toolTip = directory ?? AgentHistoryText.newSessionNoDirectory
            field.setAccessibilityLabel(AgentHistoryText.newSessionDirectoryLabel)
        }
        return field
    }

    /// 「选择文件夹…」：本机是系统的文件夹面板，SSH 主机是输入路径的小面板。
    private func chooseFolder() {
        let current = code.newSessionDirectory
        switch code.directoryChooser {
        case .localFolder:
            // 下一拍再弹：菜单浮层还在收起。
            DispatchQueue.main.async { [weak self] in
                guard let self, let path = Self.runFolderPanel(startingAt: current ?? home) else { return }
                code.chooseNewSessionDirectory(path)
            }
        case .typedPath:
            let entry = AgentHistoryPathEntry(text: current.map { AgentHistoryNewSessionPlaces.displayPath($0, home: home) } ?? "")
            CodeTabPathSheet(entry: entry, connection: code.connection) { [code] in code.chooseNewSessionDirectory($0) }.present(on: window)
        }
    }

    /// 只能选目录。App 带沙盒，面板给的是用户选的那个目录的访问权；这里只要它的路径字符串：shell 由辅助程序在沙盒外起，
    /// `cd` 进去用不着安全书签，所以不存书签。
    private static func runFolderPanel(startingAt directory: String?) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = AgentHistoryText.chooseFolderPrompt
        if let directory { panel.directoryURL = URL(fileURLWithPath: directory, isDirectory: true) }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.standardizedFileURL.path
    }
}

/// SSH 主机上「选择文件夹…」：输入一个路径（`~` 照主机上的主目录展开），确认前经文件通道核对存在、是目录；
/// 核对不过给一句说明，面板不关。
final class CodeTabPathSheet: SheetPage {
    init(entry: AgentHistoryPathEntry, connection: AgentHistoryConnection?, onChoose: @escaping (String) -> Void) {
        super.init(width: 420)
        let field = UDTextFieldView(placeholder: AgentHistoryText.enterPathPlaceholder, text: entry.text, monospaced: true) { entry.text = $0 }
        let hint = UDLabel(AgentHistoryText.enterPathHint, style: .note, color: UDNSColor.text2, yieldsWidth: true)
        let choose = defaultButton(AgentHistoryText.chooseFolderPrompt) { [weak self] in
            Task {
                guard let path = await entry.submit(using: connection) else { return }
                onChoose(path)
                self?.dismiss()
            }
        }
        setContent([Self.title(AgentHistoryText.enterPathTitle), UDDialogStack.group([field, hint], spacing: 6), Self.buttons([cancelButton(), choose])])
        observe {
            field.errorMessage = entry.message
            hint.isHidden = entry.message != nil
            choose.isLoading = entry.isChecking
            choose.isEnabled = !entry.text.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }
}
