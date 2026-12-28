import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit
import UniformTypeIdentifiers

/// bot 的聊天：上面是记录（消息、计划卡片、权限确认），下面是输入框（能带附件）。界面在 `ConsoleChatPage`。
struct ConsoleChatView: View {
    let hub: ConsoleChatHub
    /// 用户停掉了：说一声排着几条。
    var isStopped = false
    /// 工作目录：消息里的相对路径按它解析（`ConsoleLinkOpener`）。
    var directory: String? = nil
    /// 回形针右边的模型、审批方式（`AgentTurnMenus`）。
    var menus: AnyView? = nil
    /// 还在后台的（`AgentBackgroundBar`），在输入框上面。
    var background: [AgentRun] = []
    var backgroundState = AgentProcessState()
    var updateWaits = false
    var runActions = AgentRunActions()
    /// 画廊 / 测试用：一出来输入框里就带着这些待发的附件。App 里恒为空。
    var catalogPendingFiles: [URL] = []
    /// 测试注入的那一份聊天文档；App 里由界面自己建。
    var chatFeed: ConsoleChatFeed? = nil
    /// 测试注入的文档控制（跳到某一条）；App 里由界面自己建。
    var chatControl: AgentTranscriptMetalControl? = nil
    @Environment(\.consoleOpenFile) private var openFile

    static let columnWidth = ConsoleChatPage.columnWidth
    /// 输入框、编辑框的字号，同聊天的正文（`MarkdownDocumentStyle.console`）。
    static let textSize: CGFloat = 14

    var body: some View {
        AppKitHost {
            ConsoleChatPage(hub: hub, directory: directory, openFile: openFile, pendingFiles: catalogPendingFiles, feed: chatFeed, control: chatControl)
        } update: { page in
            (page as? ConsoleChatPage)?.update(isStopped: isStopped, menus: menus) { jump in
                guard !background.isEmpty else { return nil }
                return AnyView(AgentBackgroundBar(runs: background, state: backgroundState, updateWaits: updateWaits)
                    .environment(\.agentRunActions, AgentRunActions(record: runActions.record, reveal: { slot in
                        if case .approval(_, let id) = AgentdSessionFeed.Slot(id: slot) { jump(id) }
                    }, opensRecord: runActions.opensRecord)))
            }
        }
        .id(ObjectIdentifier(hub))
    }
}

final class ConsoleChatPage: SettingsSectionView {
    @MainActor @Observable
    fileprivate final class State {
        var files: [URL] = []
        var error: String?
        /// 附件正在主线程外读、存（`ConsoleChatHub.send(text:fileURLs:)`）：这期间不再发。
        var isSending = false
        var draft = ""
        var isStopped = false

        var canSend: Bool { !isSending && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty) }
    }

    /// 记录与输入框的最大宽度：窗口再宽，一行也不拉得太长。
    static let columnWidth: CGFloat = 760

    private let hub: ConsoleChatHub
    private let state = State()
    private let composer = UDAgentComposerView(placeholder: "")
    private var pasteMonitor: Any?
    private let feed: ConsoleChatFeed
    private let control: AgentTranscriptMetalControl
    /// 还是 SwiftUI 的两块：后台任务条、输入框里的模型与审批方式。
    private let backgroundSlot = SlotView(), attach: UDIconButtonView
    private var backgroundHost: NSHostingView<AnyView>?, menusHost: NSHostingView<AnyView>?

    init(hub: ConsoleChatHub, directory: String?, openFile: ConsoleFileOpener?, pendingFiles: [URL] = [], feed: ConsoleChatFeed? = nil, control: AgentTranscriptMetalControl? = nil) {
        self.hub = hub
        self.feed = feed ?? ConsoleChatFeed(items: { [weak hub] in hub?.items ?? [] }, agent: { [weak hub] in hub?.agentName ?? ConsoleCopy.defaultAgent })
        self.control = control ?? AgentTranscriptMetalControl()
        let addFile = String(localized: "添加附件", comment: "控制台聊天：附件按钮")
        attach = UDIconButtonView(systemImage: "paperclip", side: 26, accessibilityName: addFile) {}
        attach.toolTip = addFile
        super.init()
        state.files = pendingFiles
        attach.onPress = { [weak self] in self?.pickFiles() }
        let background = NSView()
        background.fill(with: ReadingColumn(backgroundSlot, maxWidth: Self.columnWidth + 8), insets: NSEdgeInsets(top: 4, left: 14, bottom: 0, right: 14))
        let drop = FileDropView(UDDialogStack.group([banner(), transcript(directory: directory, openFile: openFile), background, composerArea()], spacing: 0))
        drop.onDrop = { [weak self] in self?.add($0) }
        fill(with: drop)
        observe(changes: { [hub] in hub.revealedCard }, apply: { [weak self, hub] card in
            guard let self, let card else { return }
            hub.revealedCard = nil
            jump(toCard: card)
        })
    }

    isolated deinit { pasteMonitor.map(NSEvent.removeMonitor) }

    // MARK: - 外壳给的

    /// 外面的状态变了就来一次。
    func update(isStopped: Bool, menus: AnyView?, background: (_ jump: @escaping (String) -> Void) -> AnyView?) {
        if state.isStopped != isStopped { state.isStopped = isStopped }
        Self.set(menus, in: &menusHost) { [composer, attach] host in
            // 窄了先让模型、审批方式收短（里面按宽度挑一种排法）。
            host?.setContentCompressionResistancePriority(.init(470), for: .horizontal)
            composer.toolbarItems = [attach] + (host.map { [$0] } ?? [])
        }
        let bar = background { [weak self] request in
            guard let self, let item = hub.items.last(where: { $0.permission?.requestID == request }) else { return }
            jump(toCard: item.id)
        }
        Self.set(bar, in: &backgroundHost) { [backgroundSlot] in backgroundSlot.show($0) }
    }

    private static func set(_ view: AnyView?, in host: inout NSHostingView<AnyView>?, mount: (NSHostingView<AnyView>?) -> Void) {
        if let view, let host {
            host.rootView = view
        } else if let view {
            let new = NSHostingView(rootView: view)
            new.sizingOptions = .intrinsicContentSize
            host = new
            mount(new)
        } else if host != nil {
            host = nil
            mount(nil)
        }
    }

    private func jump(toCard id: String) { feed.jump(toCard: id) { [control] in control.reveal(itemID: $0) } }

    // MARK: - 顶部提示

    /// 用分隔线和聊天分开，不铺灰底。
    private func banner() -> NSView {
        let slot = SlotView()
        observe({ [hub, state] in state.isStopped ? hub.undeliveredCount : 0 }, apply: { count in
            slot.show(count == 0 ? nil : Self.bannerRow("tray.full", UDNSColor.text3, String(localized: "\(count) 条消息排着，启动后再交", comment: "Bot 聊天：没在运行时排着的消息")))
        })
        return slot
    }

    private static func bannerRow(_ symbol: String, _ tint: NSColor, _ text: String, _ button: NSView? = nil) -> NSView {
        let view = NSView()
        view.fill(with: UDDialogStack.row([UDSymbolView(symbol, size: 12, color: tint), UDLabel(text, style: .note, color: UDNSColor.text2, yieldsWidth: true)] + (button.map { [$0] } ?? []), spacing: 8),
                  insets: NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14))
        return UDDialogStack.group([view, FillView.hairline()], spacing: 0)
    }

    // MARK: - 记录

    /// 整段聊天一个 Metal 文档（`ConsoleChatFeed`）：几条消息的字能一起选；卡片、附件、你的消息下面那一行是嵌在文档里的
    /// 原生视图（槽）。跟着末尾、「有新消息」归文档的协调器（停在底部时新来的跟到底，往上翻着不动，自己发的到底）。
    private func transcript(directory: String?, openFile: ConsoleFileOpener?) -> NSView {
        let feed = feed, control = control
        feed.linksPaths = true
        feed.slotView = { [weak self, hub, answers = feed.planAnswers] slot, item in
            ConsoleChatSlots.content(slot, item: item, hub: hub, answers: answers) { item in
                ConsoleMessageEditor(current: item.text, receipt: item.receipt, agent: hub.agentName) { text in try? hub.edit(messageID: item.id, text: text) }.present(on: self?.window)
            }
        }
        let empty = EmptyStateView(symbol: "bubble.left.and.text.bubble.right", title: String(localized: "在这里和 \(hub.agentName) 对话", comment: "Bot 空聊天的标题；参数是 Claude / Codex"),
                                   message: String(localized: "计划、提醒和需要你确认的操作也会出现在这里。可以拖入图片或文件。"))
        let area = NSView()
        area.setContentHuggingPriority(.init(1), for: .vertical)
        area.fill(with: empty)
        var document: NSView?
        observe { [weak area, hub] in
            let isEmpty = hub.items.isEmpty
            empty.isHidden = !isEmpty
            if !isEmpty, document == nil {
                let host = NSHostingView(rootView: ConsoleTranscript(feed: feed, control: control, directory: directory, openFile: openFile))
                host.sizingOptions = []
                area?.fill(with: host)
                document = host
            }
            document?.isHidden = isEmpty
        }
        return area
    }

    // MARK: - 输入

    private func composerArea() -> NSView {
        let error = FormParts.problem()
        composer.toolbarItems = [attach]
        composer.onChange = { [state] in state.draft = $0 }
        composer.onSend = { [weak self] in self?.send() }
        observe { [composer, state, hub] in
            composer.placeholder = String(localized: "给 \(hub.agentName) 发消息…", comment: "Code 会话输入框的占位；参数是 Claude Code / Codex")
            composer.text = state.draft
            composer.canSend = state.canSend
            FormParts.show(state.error, in: error)
        }
        // 待发的附件是卡片里、文字上面的一排缩略图。原来是文字同一行的前缀，一个附件就把文字挤到右边半截（2026-11-29 用户报）。
        observe({ [state] in state.files }, apply: { [composer, state] files in
            composer.attachmentView = files.isEmpty ? nil : Self.tray(files) { url in state.files.removeAll { $0 == url } }
        })
        let area = NSView()
        // 离底边 20（Mac 窗口边距的惯例）：输入框的投影往下要 20 左右，不够时底下被卡片边裁掉一截（2026-11-29 用户报）。
        area.fill(with: ReadingColumn(UDDialogStack.group([error, composer], spacing: 6), maxWidth: Self.columnWidth + 8), insets: NSEdgeInsets(top: 4, left: 14, bottom: 20, right: 14))
        return area
    }

    private static func tray(_ files: [URL], onRemove: @escaping (URL) -> Void) -> NSView {
        let tiles = NSStackView(views: files.map { url in ConsolePendingAttachmentTile(url: url) { onRemove(url) } })
        tiles.spacing = 8
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.documentView = tiles
        tiles.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([tiles.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor), tiles.topAnchor.constraint(equalTo: scroll.contentView.topAnchor)])
        let box = NSView().pinned(height: ConsolePendingAttachmentTile.side)
        box.fill(with: scroll, insets: NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6))
        box.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        scroll.widthAnchor.constraint(equalTo: tiles.widthAnchor).withPriority(.init(300)).isActive = true
        return box
    }

    /// 输入框有焦点时截住 ⌘V：剪贴板上有文件 / 图片就变成附件、不往输入框里粘；只有文字照常。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pasteMonitor.map(NSEvent.removeMonitor)
        pasteMonitor = nil
        guard window != nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === window, composer.isFocused, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "v", let files = ConsolePasteboard.attachments(from: .general) else { return event }
            add(files)
            return nil
        }
    }

    /// 附件先看大小、再读、再存，都在主线程外（`ConsoleAttachmentImport`）；有一个不行整条不发，已经存下的删掉。
    private func send() {
        guard state.canSend else { return }
        let text = state.draft, files = Array(state.files.prefix(ConsoleWire.maxFilesPerPost))
        state.isSending = true
        Task { [hub, state] in
            defer { state.isSending = false }
            do {
                try await hub.send(text: text, fileURLs: files)
                // 读附件的这一会儿又打了字、加了附件：只清掉发出去的。
                if state.draft == text { state.draft = "" }
                state.files.removeAll { files.contains($0) }
                state.error = nil
            } catch let failure as ConsoleAttachmentImport.Failure {
                state.error = switch failure.reason {
                case .tooLarge: String(localized: "「\(failure.name)」太大（上限 \(Int(ConsoleWire.maxAttachmentBytes / 1024 / 1024)) MB）", comment: "控制台聊天：附件超过上限")
                default: String(localized: "读不出「\(failure.name)」", comment: "控制台聊天：附件读取失败")
                }
            } catch {
                state.error = error.localizedDescription
            }
        }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if panel.runModal() == .OK { add(panel.urls) }
    }

    private func add(_ urls: [URL]) {
        for url in urls where !state.files.contains(url) && state.files.count < ConsoleWire.maxFilesPerPost {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            state.files.append(url)
        }
    }
}

/// 窗口交给控制台的「在 uTerm 里打开这个文件」（`EnvironmentValues.consoleOpenFile`）。
struct ConsoleFileOpener {
    let open: @MainActor (String) -> Void
}

extension EnvironmentValues {
    /// 没有窗口接（画廊等）时为 nil：文件一律交给系统。
    @Entry var consoleOpenFile: ConsoleFileOpener? = nil
}

/// 聊天里点了链接：网址交给系统；文件路径（`MarkdownAutolink` 写成的 `uterm-path:` 链接）按控制台的目录解析成绝对路径，
/// 经本机终端的辅助程序交给系统打开（App 带沙盒，自己打不开用户的文件；同终端里 ⌘ 点路径，`LocalPathOpening`）。
/// 相对路径只按控制台的目录解析：Claude 说的是别的目录下的文件时打不开（找不到就不做什么）。
@MainActor
enum ConsoleLinkOpener {
    enum Outcome: Equatable {
        /// 网址：交给系统。
        case system
        /// Markdown、图片，解析好的绝对路径：在 uTerm 里开在旁边（`ConsoleFileOpening`）。
        case inApp(String)
        /// 文件路径，解析好的绝对路径：交给本机打开。
        case open(String)
        /// 路径解析不出来（相对路径但没有目录等）：不做什么。
        case ignored
    }

    static func outcome(for url: URL, directory: String?, opensInApp: Bool = false) -> Outcome {
        guard let raw = MarkdownAutolink.path(from: url) else { return .system }
        guard let path = TerminalLinkPath.resolve(raw, workingDirectory: directory, home: LocalShellWorkspaces.home) else {
            return .ignored
        }
        return ConsoleFileOpening.opensInApp(path: path, available: opensInApp) ? .inApp(path) : .open(path)
    }

    static func open(_ url: URL, directory: String?, inApp: ConsoleFileOpener?) -> OpenURLAction.Result {
        switch outcome(for: url, directory: directory, opensInApp: inApp != nil) {
        case .system: return .systemAction
        case .ignored: return .discarded
        case .inApp(let path):
            inApp?.open(path)
            return .handled
        case .open(let path):
            Task { _ = await LocalShellService.shared.client.openLocalPath(path) }
            return .handled
        }
    }
}

/// 剪贴板上能当附件的东西：在 Finder 里拷贝的文件，或者截图之类只有图片数据的（存成临时的 PNG）。
/// 只有文字时为 nil，照常粘进输入框。
enum ConsolePasteboard {
    static func attachments(from pasteboard: NSPasteboard,
                            directory: URL = FileManager.default.temporaryDirectory.appending(path: "console-paste"))
        -> [URL]? {
        let files = (pasteboard.readObjects(forClasses: [NSURL.self],
                                            options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !files.isEmpty { return files }
        guard let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)
            .dateTimeSeparator(.space).timeSeparator(.omitted).dateSeparator(.dash))
        let url = directory.appending(path: "image-\(stamp)-\(UUID().uuidString.prefix(4)).png")
        guard (try? png.write(to: url)) != nil else { return nil }
        return [url]
    }
}

/// 控制台聊天的记录：文档两端共用（`AgentTranscriptMetalMessages`）。消息里的网址、文件路径都能点（`MarkdownAutolink` 写成链接）：
/// 路径按控制台的目录解析，交给本机打开（`ConsoleLinkOpener`）。
private struct ConsoleTranscript: View {
    let feed: ConsoleChatFeed
    let control: AgentTranscriptMetalControl
    let directory: String?
    let openFile: ConsoleFileOpener?

    var body: some View {
        AgentTranscriptMetalMessages(transcript: feed, style: .console, behavior: .chat(followTolerance: AgentScrollPolicy.bottomTolerance), control: control)
            // 上面还有等你处理的卡片（计划没批完、权限没答）：顶部给个「待你处理 ↑」，点一下到最近的那张。
            .overlay(alignment: .top) {
                ConsolePendingCardsJump(feed: feed) { id in feed.jump(toCard: id) { control.reveal(itemID: $0) } }
            }
            .environment(\.consoleOpenFile, openFile)
            .environment(\.openURL, OpenURLAction { url in ConsoleLinkOpener.open(url, directory: directory, inApp: openFile) })
    }
}

/// 浮在聊天上的跳转胶囊（顶部「待你处理 ↑」）。白底、细描边、投影，同聊天软件的惯例；
/// 深色下是抬升一层的面（`UD.overlay`），不是一块亮白。
struct ConsoleJumpPill<Label: View>: View {
    let systemImage: String
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                icon
                label()
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(UD.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background {
                Capsule().fill(UD.overlay)
                    .overlay { Capsule().fill(hovering ? UD.panelHover : .clear) }
            }
            .overlay { Capsule().strokeBorder(UD.border) }
            .shadow(color: .black.opacity(0.10), radius: 8, y: 2)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .pointerStyle(.link)
    }

    private var icon: some View {
        Image(systemName: systemImage).font(.system(size: 10, weight: .semibold)).foregroundStyle(UD.accentInk)
    }
}

/// 输入框里待发的一个附件：一块方的缩略图。图片画图（铺满、裁成方的），别的文件画图标、文件名与扩展名。
/// 悬停时右上角出移除钮。
final class ConsolePendingAttachmentTile: NSView {
    /// 边长。
    static let side: CGFloat = 76
    private static let radius: CGFloat = 9

    private let remove: UDIconButtonView
    private let picture = CALayer()

    init(url: URL, onRemove: @escaping () -> Void) {
        remove = UDIconButtonView(systemImage: "xmark.circle.fill", side: 22, accessibilityName: String(localized: "移除「\(url.lastPathComponent)」", comment: "控制台聊天：移除待发的附件"), onPress: onRemove)
        super.init(frame: .zero)
        _ = pinned(width: Self.side, height: Self.side)
        wantsLayer = true
        toolTip = url.lastPathComponent
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(url.lastPathComponent)

        let isImage = ConsoleWire.attachmentKind(forMime: ConsoleWire.mimeType(forName: url.lastPathComponent)) == ConsoleWire.AttachmentKind.image
        let face = fileFace(url, symbol: isImage ? "photo" : "doc.text")
        fill(with: BorderedBox(face, insets: NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8), radius: Self.radius))
        remove.toolTip = String(localized: "移除附件")
        remove.alphaValue = 0
        remove.translatesAutoresizingMaskIntoConstraints = false
        addSubview(remove)
        NSLayoutConstraint.activate([remove.topAnchor.constraint(equalTo: topAnchor, constant: 3), remove.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3)])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        guard isImage else { return }
        Task { [weak self, weak face] in
            guard let image = await ConsoleDecodedImage.cached(url), let self else { return }
            face?.isHidden = true
            picture.contents = image.image
            picture.contentsGravity = .resizeAspectFill
            picture.masksToBounds = true
            picture.cornerRadius = Self.radius - 1
            picture.cornerCurve = .continuous
            layer?.insertSublayer(picture, at: 0)
            needsLayout = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 不是图片（或图片解不开）时：图标在上，文件名在下，最底下一行扩展名。
    private func fileFace(_ url: URL, symbol: String) -> NSView {
        let name = UDLabel(url.deletingPathExtension().lastPathComponent, style: .label, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        var rows: [NSView] = [UDDialogStack.row([UDSymbolView(symbol, size: 15, color: UDNSColor.text3), UDDialogStack.spacer()]), UDDialogStack.spacer(), name]
        if !url.pathExtension.isEmpty { rows.append(UDLabel(url.pathExtension.uppercased(), style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)) }
        return UDDialogStack.group(rows, spacing: 1)
    }

    override func layout() {
        super.layout()
        picture.frame = bounds.insetBy(dx: 1, dy: 1)
    }

    override func mouseEntered(with event: NSEvent) { remove.animator().alphaValue = 1 }
    override func mouseExited(with event: NSEvent) { remove.animator().alphaValue = 0 }
}

// MARK: - 嵌在聊天文档里的几样

/// 嵌在控制台聊天文档里的几样（`ConsoleChatFeed.Slot`）：计划卡片、没答的权限请求、附件、你的消息下面那一行。
enum ConsoleChatSlots {
    @MainActor
    static func content(_ slot: ConsoleChatFeed.Slot, item: ConsoleChatItem, hub: ConsoleChatHub,
                        answers: ConsolePlanAnswers, edit: @escaping (ConsoleChatItem) -> Void) -> AnyView {
        switch slot {
        case .plan:
            return AnyView(ConsolePlanCardView(item: item, hub: hub, answers: answers).padding(.vertical, 2).environment(\.consoleAgent, hub.agentName))
        case .permission:
            return AnyView(ConsolePermissionView(item: item, hub: hub).padding(.vertical, 2))
        case .attachments:
            let alignment: Alignment = item.role == .user ? .trailing : .leading
            return AnyView(ConsoleAttachmentsView(attachments: item.attachments, hub: hub,
                                                  alignment: item.role == .user ? .trailing : .leading)
                .frame(maxWidth: .infinity, alignment: alignment))
        case .footer:
            return AnyView(ConsoleUserMessageFooter(item: item, hub: hub) { edit(item) })
        }
    }
}

/// 你的消息下面那一行（气泡是文档里的字）：编辑、撤回（悬停时亮一些）、排着时的「插进这一轮」「打断」、回执、已编辑、时间。
/// 撤回了的只剩一行说明。滚动时重用（`ConsoleChatFeed.slotReuseKey`）：别在这里放属于某一条的状态。
private struct ConsoleUserMessageFooter: View {
    let item: ConsoleChatItem
    let hub: ConsoleChatHub
    let edit: () -> Void
    /// 悬停着哪一条（记编号：这一行换给别的消息时自然就不亮了）。
    @State private var hoveredID: String?
    private var hovering: Bool { hoveredID == item.id }

    /// 排着的消息上的按钮：做不成（比如终端里刚停在确认上）就在聊天里说一声为什么。
    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { hub.note(error.localizedDescription) }
    }

    var body: some View {
        Group {
            if item.recalled == true {
                HStack(spacing: 4) {
                    Text(ConsoleCopy.recalled(afterRead: item.revisedAfterRead == true, agent: hub.agentName))
                    Text(verbatim: "·")
                    Text(item.date, style: .time)
                }
                .font(.system(size: 11))
                .foregroundStyle(UD.text3)
            } else {
                row
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.top, 2)
    }

    private var row: some View {
        HStack(spacing: 4) {
            if hub.canRevise(item) {
                // 原来悬停整条消息才显出来；气泡现在是文档里的字，这一行一直显出来（淡），悬停这一行时亮一些。
                // 键盘、读屏一直能用。
                HStack(spacing: 8) {
                    Button(ConsoleCopy.editMessage, action: edit)
                    Button(ConsoleCopy.recallMessage) { try? hub.recall(messageID: item.id) }
                }
                .buttonStyle(.udPlain)
                .foregroundStyle(hovering ? UD.text3 : UD.text4)
                .padding(.trailing, 4)
            }
            if item.isQueued {
                // 排着的时候一直显示（不等悬停）：要不要插进这一轮、打断，正是这时候决定。
                // 能不能按由 hub 算好写在记录上（`steerable` / `interruptible`），同手机；按下去做不成的原因记进聊天。
                HStack(spacing: 8) {
                    Button(ConsoleCopy.steerMessage) { perform { try hub.steer(messageID: item.id) } }
                        .help(ConsoleCopy.steerHelp(agent: hub.agentName))
                        .disabled(item.steerable == false)
                        .opacity(item.steerable == false ? 0.4 : 1)
                    Button(ConsoleCopy.interruptMessage) { perform { try hub.interrupt(messageID: item.id) } }
                        .help(ConsoleCopy.interruptHelp(agent: hub.agentName))
                        .disabled(item.interruptible == false)
                        .opacity(item.interruptible == false ? 0.4 : 1)
                }
                .buttonStyle(.udPlain)
                .foregroundStyle(UD.accentInk)
                .padding(.trailing, 4)
            }
            if let delivery = ConsoleCopy.delivery(delivered: item.delivered, receipt: item.receipt,
                                                   steered: item.steered, leftInTerminal: item.leftInTerminal,
                                                   dropped: item.dropped, agent: hub.agentName) {
                HStack(spacing: 3) {
                    Image(systemName: delivery.symbol).font(.system(size: 9.5, weight: .semibold))
                    if delivery.showsText { Text(delivery.text) }
                }
                .foregroundStyle(delivery.tone == .warning ? UD.warning : UD.text4)
                .help(delivery.text)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(delivery.text)
                Text(verbatim: "·")
            }
            if item.edited == true {
                Text(ConsoleCopy.edited)
                    .help(ConsoleCopy.editedDetail(afterRead: item.revisedAfterRead == true, agent: hub.agentName))
                Text(verbatim: "·")
            }
            Text(item.date, style: .time)
        }
        .font(.system(size: 10.5))
        .foregroundStyle(UD.text4)
        .contentShape(Rectangle())
        .onHover { hoveredID = $0 ? item.id : nil }
    }
}

/// 改自己发过的一条消息。
private final class ConsoleMessageEditor: SheetPage {
    init(current: String, receipt: String?, agent: String, onSubmit: @escaping (String) -> Void) {
        super.init(width: 560)
        let editor = UDTextAreaView(text: current)
        editor.minHeight = 200
        editor.maxHeight = 360
        editor.setAccessibilityLabel(ConsoleCopy.editTitle)
        let save = UDButtonView(ConsoleCopy.saveEdit) { [weak self] in
            onSubmit(editor.text)
            self?.dismiss()
        }
        save.isEnabled = false
        editor.onChange = { [weak save] in save?.isEnabled = ConsoleDraftEdit.isSubmittable($0, current: current) }
        setContent([Self.title(ConsoleCopy.editTitle), editor, UDLabel(ConsoleCopy.editHint(receipt: receipt, agent: agent), style: .note, color: UDNSColor.text2, yieldsWidth: true),
                    Self.buttons([cancelButton(), save])], spacing: 12, padding: 18)
        DispatchQueue.main.async { [weak editor] in editor?.focus() }
    }
}

/// 附件：图片直接画缩略图，其他文件一枚卡片。点开 Markdown、图片在 uTerm 里开在旁边，别的用默认 App 打开（`ConsoleFileOpening`）。
struct ConsoleAttachmentsView: View {
    let attachments: [ConsoleStoredAttachment]
    let hub: ConsoleChatHub
    let alignment: HorizontalAlignment
    @Environment(\.consoleOpenFile) private var openFile

    var body: some View {
        if !attachments.isEmpty {
            VStack(alignment: alignment, spacing: 6) {
                ForEach(attachments) { attachment in
                    let url = hub.url(for: attachment)
                    Group {
                        if attachment.info.isImage {
                            ConsoleAttachmentImage(url: url) { fileCard(attachment) }
                        } else {
                            fileCard(attachment)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { open(url) }
                    .contextMenu {
                        Button("打开") { open(url) }
                        if case .inApp = ConsoleFileOpening.target(for: url, opensInApp: openFile != nil) {
                            Button("用默认 App 打开") { NSWorkspace.shared.open(url) }
                        }
                        Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                    .help(attachment.info.name)
                }
            }
        }
    }

    private func open(_ url: URL) {
        switch ConsoleFileOpening.target(for: url, opensInApp: openFile != nil) {
        case .inApp(let path): openFile?.open(path)
        case .system(let url): NSWorkspace.shared.open(url)
        }
    }

    private func fileCard(_ attachment: ConsoleStoredAttachment) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc").font(.system(size: 16)).foregroundStyle(UD.text3)
            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.info.name).font(UD.body).lineLimit(1).truncationMode(.middle)
                Text(ByteCountFormatter.string(fromByteCount: attachment.info.size, countStyle: .file))
                    .font(UD.caption).foregroundStyle(UD.text3)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: 280, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(UD.border))
    }
}

/// 图片附件的缩略图：在主线程外读文件、解码（`RemoteImageGuard`：声明的像素太多的不解），解好之前与解不开时
/// 画 `placeholder`（文件卡片）。解过的按路径缓存，懒栈里的行回收再建时不再读盘。
private struct ConsoleAttachmentImage<Placeholder: View>: View {
    let url: URL
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var decoded: ConsoleDecodedImage?

    init(url: URL, @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.url = url
        self.placeholder = placeholder
        _decoded = State(initialValue: ConsoleDecodedImage.cache.object(forKey: url as NSURL))
    }

    var body: some View {
        Group {
            if let decoded {
                // 不放大小图：上限 280 × 220，小于它就按原尺寸。
                Image(decorative: decoded.image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: min(280, decoded.size.width), maxHeight: min(220, decoded.size.height))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(UD.border) }
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            guard decoded == nil else { return }
            decoded = await ConsoleDecodedImage.cached(url)
        }
    }
}

/// 解好的缩略图与原图的尺寸（按点算，72 dpi）。`CGImage` 不可变，跨线程交出来没问题。
nonisolated private final class ConsoleDecodedImage: @unchecked Sendable {
    let image: CGImage
    let size: CGSize

    init(image: CGImage, size: CGSize) {
        self.image = image
        self.size = size
    }

    /// 只在主线程上读写。
    @MainActor static let cache: NSCache<NSURL, ConsoleDecodedImage> = {
        let cache = NSCache<NSURL, ConsoleDecodedImage>()
        cache.countLimit = 64
        return cache
    }()

    @MainActor static func cached(_ url: URL) async -> ConsoleDecodedImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        guard let image = await load(url) else { return nil }
        cache.setObject(image, forKey: url as NSURL)
        return image
    }

    /// 缩到长边 560 像素：最大 280 点宽，Retina 上也清楚。
    @concurrent
    nonisolated static func load(_ url: URL) async -> ConsoleDecodedImage? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let size = RemoteImageGuard.pixelSize(of: data),
              let image = RemoteImageGuard.decode(data, maxPixelSize: 560) else { return nil }
        return ConsoleDecodedImage(image: image, size: size)
    }
}
