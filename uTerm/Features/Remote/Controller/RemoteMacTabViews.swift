import AppKit
import SwiftUI
import UDesignKit
import UPaneGroups
import UPaneTree

// 配对的 Mac 的终端在终端窗口里是一种标签（`TerminalWindowModel.remotes`，一台 Mac 一个 `RemoteMacWindowModel`，
// 和 SSH、本机的标签混排在同一条标签条上）。这里是这种标签的各个部件：标签的样子与右键菜单、标签里画什么、
// 连接断了的提示、跟着那台 Mac 走的接线、「新建终端」的进行状态。

/// 「新建终端」的进行状态：标题栏的「＋」、⌘T、⌘D 和空态的按钮共用（同手机：那台 Mac 有最近的工作区就先问开在哪）。
@MainActor
@Observable
final class RemoteMacNewShellState {
    /// 正在问那台 Mac 最近的工作区（问完再决定弹不弹目录选择）。
    var preparing = false
    /// 要用户选开在哪个目录；nil = 不问。
    var choices: RemoteLocalWorkspaces?
    var error: String?

    func canOpen(_ model: RemoteMacWindowModel) -> Bool {
        model.client.supportsLocalShell && model.client.state == .connected && !preparing
    }

    /// 那台 Mac 有最近的工作区就先问开在哪，没有就直接开在主目录。
    /// （接管时那台 Mac 一个终端都没有而自动开的第一个，照旧直接开在主目录，不问。）
    func start(_ model: RemoteMacWindowModel) {
        guard canOpen(model) else { return }
        preparing = true
        Task {
            let plan = await model.client.newShellPlan()
            preparing = false
            switch plan {
            case .ask(let workspaces): choices = workspaces
            case .openDirectly: open(model, in: nil)
            }
        }
    }

    func open(_ model: RemoteMacWindowModel, in directory: String?) {
        Task {
            do { try await model.openNewShell(directory: directory) } catch { self.error = error.localizedDescription }
        }
    }

    /// 分屏：在那台 Mac 上新开一个终端放在当前这一格旁边（开在主目录，不问）。
    func split(_ model: RemoteMacWindowModel, direction: SplitDirection) {
        guard canOpen(model) else { return }
        Task {
            do { try await model.splitActivePane(direction: direction) } catch { self.error = error.localizedDescription }
        }
    }
}

/// 一种标签的样子与入口（标题栏、右键菜单用）。
@MainActor
enum RemoteMacTabs {
    /// 标签的样子：终端标签带显示器图标（和 SSH、本机的标签一眼分得清），悬停写 Mac 的名字；占位标签是 Mac 的名字，
    /// 圆点按连接状态。
    static func descriptor(for pane: RemoteTerminalPane, model: RemoteMacWindowModel) -> UPaneTabDescriptor {
        let macName = model.client.macName
        if pane.isStatus {
            let (dot, help): (SwiftUI.Color, String) = switch model.client.state {
            case .connected: (UD.text4, macName)
            case .awaitingApproval: (UD.warning, String(localized: "\(macName) · 等待在那台 Mac 上输入数字",
                                                          comment: "远程 Mac 占位标签的提示：配对中"))
            case .failed: (UD.caution, String(localized: "\(macName) · 无法连接", comment: "远程 Mac 占位标签的提示"))
            default: (UD.warning, String(localized: "\(macName) · 正在连接", comment: "远程 Mac 占位标签的提示"))
            }
            return UPaneTabDescriptor(title: macName, icon: .system("desktopcomputer"), leadingDot: dot, help: help)
        }
        if pane.codeTab != nil {
            // Code 窗口不画标签条，这一枚只在窗口标题之类的地方用到名字。
            return UPaneTabDescriptor(title: TerminalArea.codeTabBaseTitle, leadingDot: UD.success)
        }
        let session = pane.session
        let title = pane.title(in: model.client.sessions)
        // 镜像不自己解析程序状态（那台 Mac 答查询、推状态），读连接上记着的。
        let status = model.client.programStatus(for: pane.id)
        return UPaneTabDescriptor(
            title: title,
            icon: .system("desktopcomputer"),
            leadingDot: status?.tabDot ?? (session.connectionState == .connected ? UD.success : UD.text4),
            help: "\(status?.tabHelp ?? title) · \(macName)")
    }

    /// 终端标签右键「历史会话…」：那台 Mac 的 Code 能镜像就打开它的 Code 窗口，否则打开独立的历史会话窗口。
    /// 历史会话经文件通道读那台 Mac 的 `~/.claude`：老版本 Mac 不认文件请求（收到会断开整条连接），不给入口。
    static func historyAction(for pane: RemoteTerminalPane, model: RemoteMacWindowModel, macID: String,
                              openWindow: AppWindowOpener) -> (() -> Void)? {
        guard pane.codeTab == nil, !pane.isStatus else { return nil }
        return codeAction(model: model, macID: macID, openWindow: openWindow)
    }

    /// 打开那台 Mac 的 Code：能镜像就开它的 Code 窗口，老 Mac 退到独立的历史会话窗口，连文件请求都不认的没有入口。
    static func codeAction(model: RemoteMacWindowModel, macID: String, openWindow: AppWindowOpener) -> (() -> Void)? {
        if model.offersCodeTab { return { CodeWindowRouter.shared.showCode(.pairedMac(macID)) } }
        guard model.client.supportsFiles else { return nil }
        return { openWindow.openClaudeHistory(pairedMac: macID) }
    }
}

/// 当前标签是一台远程 Mac 的：连接断了的提示 + 它的分屏树。目录选择、新建失败的提示也在这里。
final class RemoteMacAreaPage: SettingsSectionView {
    init(model: RemoteMacWindowModel, macID: String, store: UserDefaults) {
        super.init()
        let notice = SlotView(), newShell = model.newShell
        let area = TerminalTabsAreaView(tabs: model.tabs, content: { tab, gate in Self.content(tab.payload, gate, model: model, macID: macID, store: store) }, onRequestClose: { model.close($0.id) })
        area.setContentHuggingPriority(.init(1), for: .vertical)
        fill(with: UDDialogStack.group([notice, area], spacing: 0))
        observe(distinct: { model.active?.isStatus != true }, apply: { notice.show($0 ? RemoteMacConnectionNoticeView(client: model.client) : nil) })
        observe({ newShell.choices }, apply: { [weak self] choices in
            guard let choices else { return }
            newShell.choices = nil
            self?.chooseDirectory(choices) { newShell.open(model, in: $0) }
        })
        observe({ newShell.error }, apply: { [weak self] message in
            guard let message else { return }
            newShell.error = nil
            self?.explain(String(localized: "无法新建终端"), message)
        })
    }

    /// 新终端开在那台 Mac 的哪个目录。
    private func chooseDirectory(_ workspaces: RemoteLocalWorkspaces, onPick: @escaping (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = String(localized: "在哪个目录打开？")
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        picker.menu?.items = ([nil] + workspaces.directories).map { directory in
            let item = NSMenuItem(title: directory.map { RemoteLocalWorkspaces.displayPath($0, home: workspaces.home) } ?? String(localized: "主目录"), action: nil, keyEquivalent: "")
            item.representedObject = directory
            return item
        }
        picker.selectItem(at: 0)
        alert.accessoryView = picker
        alert.addButton(withTitle: String(localized: "打开"))
        alert.addButton(withTitle: String(localized: "取消"))
        present(alert) { if $0 == .alertFirstButtonReturn { onPick(picker.selectedItem?.representedObject as? String) } }
    }

    /// 占位标签（连接中 / 核对配对数字 / 连不上 / 没有终端；Code 窗口里是 Code 准备好之前）、Code、终端。
    static func content(_ pane: RemoteTerminalPane, _ gate: ActivePaneGate?, model: RemoteMacWindowModel, macID: String, store: UserDefaults) -> NSView {
        if pane.isStatus { return RemoteMacStatusPage(model: model, macID: macID) }
        if let code = pane.codeTab { return RemoteMacCodePage(code: code, model: model, store: store) }
        return RemoteTerminalPanePage(pane: pane, gate: gate, store: store)
    }
}

/// Code：读那台 Mac 上的记录（经远控链路的文件通道），右边的终端接着它上面那个会话。
private final class RemoteMacCodePage: SettingsSectionView {
    init(code: CodeTabModel, model: RemoteMacWindowModel, store: UserDefaults) {
        super.init()
        fill(with: CodeTabPage(code: code, makeConnection: { model.makeCodeConnection(for: code) },
                               actions: CodeTabActions(terminal: { terminal, _ in (terminal as? RemoteTerminalPane).map { RemoteTerminalPanePage(pane: $0, gate: nil, store: store) } ?? NSView() },
                                                       moveToTab: model.supportsCodeTabActions ? { model.moveCodeRunToTab($0) } : nil,
                                                       end: { runID in TerminalCloseGuard.requestEndSession(runID, in: code) { ($0 as? RemoteTerminalPane)?.session } }), store: store))
        observe({ code.remote?.failure }, apply: { [weak self] failure in
            guard let failure else { return }
            code.remote?.failure = nil
            self?.explain(failure.title, failure.message)
        })
    }
}

/// 一页状态里写什么；没变就不重建。
enum RemoteMacStatus: Equatable {
    enum Button: Equatable {
        case retry, diagnose, newShell(isPreparing: Bool, isEnabled: Bool), screen, files, history

        var title: String {
            switch self {
            case .retry: String(localized: "重试")
            case .diagnose: String(localized: "网络诊断")
            case .newShell(let isPreparing, _): isPreparing ? String(localized: "正在打开…") : String(localized: "新建终端")
            case .screen: String(localized: "查看屏幕")
            case .files: String(localized: "浏览文件")
            case .history: String(localized: "查看历史会话")
            }
        }
    }

    case working(String, detail: String?), pairing(String)
    case message(symbol: String, title: String, detail: String, buttons: [Button])

    /// 连不上：原因、网络诊断给的补充，和「重试」「网络诊断」。
    @MainActor static func unreachable(_ message: String, _ client: RemoteMacClient) -> Self {
        .message(symbol: "exclamationmark.triangle", title: String(localized: "无法连接"), detail: [message, client.failureContext].compactMap(\.self).joined(separator: "\n"),
                 buttons: [.retry, .diagnose])
    }

    @MainActor static func connecting(_ client: RemoteMacClient) -> Self {
        .working(client.connectProgress?.title ?? "", detail: client.connectProgress?.detail)
    }

    @MainActor func view(macName: String, perform: @escaping (Button) -> Void) -> NSView {
        switch self {
        case .working(let text, let detail): RemoteMacProgress(text, detail: detail)
        case .pairing(let code): CenteredView(RemoteMacPairingCode.content(macName: macName, code: code))
        case .message(let symbol, let title, let detail, let buttons):
            StatusMessage.view(symbol: symbol, title: title, detail: detail, buttons: buttons.enumerated().map { index, button in
                let view = UDButtonView(button.title, style: index == 0 ? .primary : .secondary) { perform(button) }
                if case .newShell(_, let isEnabled) = button { view.isEnabled = isEnabled }
                return view
            })
        }
    }
}

/// 占位标签里：按连接状态显示连接中 / 核对配对数字 / 失败；连上之后是「正在打开终端」或「没有打开的终端」的空态。
final class RemoteMacStatusPage: SettingsSectionView {
    init(model: RemoteMacWindowModel, macID: String) {
        super.init()
        let client = model.client, openWindow = AppWindowOpener()
        let slot = PageSlot()
        fill(with: slot)
        var shown: RemoteMacStatus?
        observe({ Self.status(model) }, apply: { status in
            guard status != shown else { return }
            shown = status
            slot.show(status.view(macName: client.macName) { button in
                switch button {
                case .retry: Task { await client.connectInteractively() }
                case .diagnose: openWindow(value: RemoteDiagnosticsWindowID(macID: macID))
                case .newShell: model.newShell.start(model)
                case .screen: openWindow(value: RemoteDesktopWindowID(macID: macID))
                case .files: openWindow(value: RemoteMacFilesWindowID(macID: macID))
                case .history: openWindow.openClaudeHistory(pairedMac: macID)
                }
            })
        })
    }

    private static func status(_ model: RemoteMacWindowModel) -> RemoteMacStatus {
        let client = model.client
        switch client.state {
        case .awaitingApproval(let code): return .pairing(code)
        case .failed(let message) where !client.isAutoRetrying: return .unreachable(message, client)
        case .connected where model.isCodeWindow:
            // Code 窗口连上了却开不出 Code：那台 Mac 上的 uTerm 太旧（不报 Code、不认文件请求）。认得文件请求的可以看历史会话。
            if model.offersCodeTab { return .working(String(localized: "正在打开 Code…"), detail: nil) }
            return .message(symbol: "chevron.left.forwardslash.chevron.right", title: String(localized: "这台 Mac 上的 uTerm 不支持 Code"),
                            detail: String(localized: "把那台 Mac 上的 uTerm 更新到最新版后，就能在这里使用 Code。"), buttons: client.supportsFiles ? [.history] : [])
        case .connected where model.isPreparingFirstShell: return .working(String(localized: "正在打开终端…"), detail: nil)
        case .connected:
            return .message(symbol: "terminal", title: String(localized: "这台 Mac 上没有打开的终端"), detail: String(localized: "新建后，那台 Mac 上会打开对应的终端窗口。"),
                            buttons: [.newShell(isPreparing: model.newShell.preparing, isEnabled: model.newShell.canOpen(model))]
                                + (client.supportsDesktop ? [.screen] : []) + (client.supportsFiles ? [.files] : []))
        default: return .connecting(client)
        }
    }
}

/// 连着的过程中断了：标签留着（各自在后台重连），顶上一行说一声。
final class RemoteMacConnectionNoticeView: SettingsSectionView {
    init(client: RemoteMacClient) {
        super.init()
        let slot = SlotView()
        fill(with: slot)
        observe({ client.state }, apply: { state in
            let content: NSView? = switch state {
            case .connecting: UDSettingsNoteView(tone: .neutral, text: String(localized: "连接断开，正在重新连接…"))
            case .failed(let message):
                UDDialogStack.row([UDSettingsNoteView(tone: .warning, text: message),
                                   UDButtonView(String(localized: "重试"), style: .secondary, height: 26) { Task { await client.connectInteractively() } }, NSView().pinned(width: 2)], spacing: 8)
            default: nil
            }
            slot.show(content.map { UDDialogStack.group([$0, FillView.hairline()], spacing: 0) })
        })
    }
}

/// 跟着那台 Mac 走：连上就接管它的全部终端，之后它的终端列表、Code 变了就跟着增减、排序；用户在这边拖过标签
/// 就让那台 Mac 跟着排。窗口是为「继续这个会话」开的，连上之后开那个终端。Code 窗口里只跟着它的 Code。看不见，挂在窗口上。
final class RemoteMacFollower: SettingsSectionView {
    init(model: RemoteMacWindowModel, macID: String) {
        super.init()
        let client = model.client
        observe(distinct: { client.state }, apply: { [weak self] state in
            guard state == .connected else { return }
            model.takeOver()
            guard !model.isCodeWindow, let pending = ClaudeHistoryResumeRouter.shared.takePendingRemote(macID) else { return }
            Task {
                do {
                    try await model.resumeAgentSession(directory: pending.directory, command: pending.command)
                } catch {
                    self?.explain(String(localized: "无法继续这个会话"), error.localizedDescription)
                }
            }
        })
        observe(changes: { client.listedSessionIDs }, apply: { model.follow($0, order: client.sessions.macTabOrder) })
        // 那台 Mac 的 Code 变了（会话进出、结束、对上记录、改名）：同一份会话列表也要再对一次。
        observe(changes: { client.codeTabs }, apply: { _ in model.follow(client.listedSessionIDs, order: client.sessions.macTabOrder) })
        // 用户拖过标签就马上让那台 Mac 跟着排（只看布局变没变，拖动排序没有单独的回调）。
        observe(changes: { model.layout }, apply: { _ in model.layoutChanged() })
    }
}

/// 一扇窗口里每台配对的 Mac 各一个 `RemoteMacFollower`，随 `model.remotes` 增减。
@MainActor
final class RemoteMacFollowers {
    private var views: [String: RemoteMacFollower] = [:]

    init(model: TerminalWindowModel, in page: WindowPage) {
        page.observe(distinct: { model.remotes.map(\.macID) }, apply: { [weak self, weak page] ids in self?.sync(ids, model, page) })
        sync(model.remotes.map(\.macID), model, page)
    }

    private func sync(_ ids: [String], _ model: TerminalWindowModel, _ page: WindowPage?) {
        for (id, view) in views where !ids.contains(id) {
            view.removeFromSuperview()
            views[id] = nil
        }
        for id in ids where views[id] == nil {
            guard let remote = model.remote(id) else { continue }
            let view = RemoteMacFollower(model: remote, macID: id)
            views[id] = view
            page?.addSubview(view)
        }
    }
}

/// 居中放一块内容，比它窄时收着放。
final class CenteredView: NSView {
    init(_ content: NSView, maxWidth: CGFloat = 460) {
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([content.centerXAnchor.constraint(equalTo: centerXAnchor), content.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     content.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32), content.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth)])
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] { setContentHuggingPriority(.init(1), for: axis) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// 第一次连：本机显示 6 位数，在那台 Mac 弹出的输入框里输入。
@MainActor
enum RemoteMacPairingCode {
    static func content(macName: String, code: String) -> NSView {
        let digits = UDLabel(RemotePairingCode.grouped(code), style: UDTextStyle(size: 40, line: 48, weight: .semibold, isMonospaced: true), lines: 1)
        digits.isSelectable = true
        let title = UDLabel(RemotePairingCopy.controllerTitle(macName), style: UDTextStyle(size: 15, line: 20, weight: .semibold), yieldsWidth: true)
        let detail = UDLabel(RemotePairingCopy.controllerDetail, style: UDTextStyle(size: 13, line: 20), color: UDNSColor.text2, yieldsWidth: true)
        for label in [title, digits, detail] { label.alignment = .center }
        let stack = NSStackView(views: [title, digits, detail, UDIndeterminateBarView().pinned(width: 140)])
        stack.orientation = .vertical
        stack.spacing = 14
        return stack
    }
}

final class RemoteMacProgress: NSView {
    init(_ text: String, detail: String? = nil) {
        super.init(frame: .zero)
        var views: [NSView] = [UDIndeterminateBarView().pinned(width: 140), UDLabel(text, style: .note, color: UDNSColor.text2, yieldsWidth: true)]
        if let detail, !detail.isEmpty { views.append(UDLabel(detail, style: .label, color: UDNSColor.text3, yieldsWidth: true)) }
        for case let label as UDLabel in views { label.alignment = .center }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.spacing = 10
        fill(with: CenteredView(stack))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
