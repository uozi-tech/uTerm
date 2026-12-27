import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit
import UniformTypeIdentifiers

/// bot 的聊天：上面是记录（消息、计划卡片、权限确认），下面是输入框（能带附件）。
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
    /// 测试注入的那一份聊天文档；App 里由视图自己建。
    var chatFeed: ConsoleChatFeed? = nil
    /// 测试注入的文档控制（跳到某一条）；App 里由视图自己建。
    var chatControl: AgentTranscriptMetalControl? = nil

    /// 要跳到的那张权限卡（请求的编号）。
    @State private var jumpsTo: String?
    @State private var draft = ""
    @State private var pendingFiles: [URL] = []
    @State private var sendError: String?
    /// 附件正在主线程外读、存（`ConsoleChatHub.send(text:fileURLs:)`）：这期间不再发。
    @State private var isSending = false
    @State private var isDropTargeted = false
    @FocusState private var composerFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            banner
            ConsoleTranscript(hub: hub, directory: directory, chatFeed: chatFeed, chatControl: chatControl, jumpsTo: $jumpsTo)
            AgentBackgroundBar(runs: background, state: backgroundState, updateWaits: updateWaits)
                .environment(\.agentRunActions, AgentRunActions(record: runActions.record, reveal: { slot in
                    if case .approval(_, let id) = AgentdSessionFeed.Slot(id: slot) { jumpsTo = id }
                }, opensRecord: runActions.opensRecord))
                .frame(maxWidth: Self.columnWidth + 8)
                .padding(.horizontal, 14)
                .padding(.top, 4)
            composer
        }
        .appKitDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            addDropped(providers)
            return true
        }
        .onAppear {
            if pendingFiles.isEmpty, !catalogPendingFiles.isEmpty { pendingFiles = catalogPendingFiles }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10).strokeBorder(UD.accentLine, lineWidth: 2).padding(6)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: 顶部提示

    @ViewBuilder private var banner: some View {
        if isStopped, hub.undeliveredCount > 0 {
            ConsoleBanner(systemImage: "tray.full",
                          text: String(localized: "\(hub.undeliveredCount) 条消息排着，启动后再交", comment: "Bot 聊天：没在运行时排着的消息"))
        }
    }

    /// 记录与输入框的最大宽度：窗口再宽，一行也不拉得太长。
    static let columnWidth: CGFloat = 760
    /// 输入框、编辑框的字号，同聊天的正文（`MarkdownDocumentStyle.console`）。
    static let textSize: CGFloat = 14

    // MARK: 输入

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let sendError {
                Text(sendError).font(UD.caption).foregroundStyle(UD.danger)
            }
            UDAgentComposer(
                text: $draft,
                placeholder: String(localized: "给 \(hub.agentName) 发消息…", comment: "Code 会话输入框的占位；参数是 Claude Code / Codex"),
                minLines: 2,
                fontSize: Self.textSize,
                canSend: canSend && !isSending,
                focus: $composerFocused,
                onSend: send,
                toolbar: {
                    Button(action: pickFiles) {
                        Image(systemName: "paperclip")
                    }
                    .buttonStyle(UDComposerGhostIconStyle())
                    .udHelp(String(localized: "添加附件", comment: "控制台聊天：附件按钮"))
                    menus
                })
            // 待发的附件是卡片里、文字上面的一排缩略图（同 Claude / Codex 的桌面版）。原来是文字同一行的前缀，
            // 一个附件就把文字挤到右边半截（2026-11-29 用户报）。
            .attachmentTray(pendingFiles.isEmpty ? nil : pendingTray)
            // 输入框里 ⌘V：剪贴板上是文件或图片时变成附件（输入框本身只会粘文字）。
            .modifier(ConsolePasteAttachments(isActive: composerFocused) { add($0) })
        }
        .frame(maxWidth: Self.columnWidth + 8)
        .padding(.horizontal, 14)
        // 离底边 20（Mac 窗口边距的惯例）：输入框的投影往下要 20 左右，原来 12 时底下被卡片边裁掉一截（2026-11-29 用户报）。
        .padding(.bottom, 20)
        .padding(.top, 4)
        .frame(maxWidth: .infinity)
    }

    private var pendingTray: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(pendingFiles, id: \.self) { url in
                    ConsolePendingAttachmentTile(url: url) { pendingFiles.removeAll { $0 == url } }
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingFiles.isEmpty
    }

    /// 附件先看大小、再读、再存，都在主线程外（`ConsoleAttachmentImport`）；有一个不行整条不发，已经存下的删掉。
    private func send() {
        guard canSend, !isSending else { return }
        let text = draft
        let files = Array(pendingFiles.prefix(ConsoleWire.maxFilesPerPost))
        isSending = true
        Task {
            defer { isSending = false }
            do {
                try await hub.send(text: text, fileURLs: files)
                // 读附件的这一会儿又打了字、加了附件：只清掉发出去的。
                if draft == text { draft = "" }
                pendingFiles.removeAll { files.contains($0) }
                sendError = nil
            } catch let failure as ConsoleAttachmentImport.Failure {
                switch failure.reason {
                case .tooLarge:
                    sendError = String(localized: "「\(failure.name)」太大（上限 \(Int(ConsoleWire.maxAttachmentBytes / 1024 / 1024)) MB）",
                                       comment: "控制台聊天：附件超过上限")
                default:
                    sendError = String(localized: "读不出「\(failure.name)」", comment: "控制台聊天：附件读取失败")
                }
            } catch {
                sendError = error.localizedDescription
            }
        }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    private func addDropped(_ providers: [NSItemProvider]) {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in add([url]) }
            }
        }
    }

    private func add(_ urls: [URL]) {
        for url in urls where !pendingFiles.contains(url) && pendingFiles.count < ConsoleWire.maxFilesPerPost {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            pendingFiles.append(url)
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

/// 输入框有焦点时截住 ⌘V：剪贴板上有文件 / 图片就交给 `onFiles`、不往输入框里粘；只有文字照常。
/// SwiftUI 的 `TextField` 自己处理粘贴（`onPasteCommand` 收不到），所以用本窗口的按键监听。
struct ConsolePasteAttachments: ViewModifier {
    let isActive: Bool
    let onFiles: ([URL]) -> Void
    @State private var monitor = Monitor()

    final class Monitor {
        var token: Any?
        var isActive = false
        var onFiles: ([URL]) -> Void = { _ in }
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                monitor.onFiles = onFiles
                guard monitor.token == nil else { return }
                let box = monitor
                box.token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    guard box.isActive,
                          event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                          event.charactersIgnoringModifiers?.lowercased() == "v",
                          let files = ConsolePasteboard.attachments(from: .general) else { return event }
                    box.onFiles(files)
                    return nil
                }
            }
            .onChange(of: isActive, initial: true) { _, active in monitor.isActive = active }
            .onDisappear {
                if let token = monitor.token { NSEvent.removeMonitor(token) }
                monitor.token = nil
            }
    }
}

/// 控制台聊天的记录。单独一个视图：输入框里每敲一个字 `ConsoleChatView` 都重算，这里的输入没变就不跟着重算。
private struct ConsoleTranscript: View {
    let hub: ConsoleChatHub
    let directory: String?
    let chatFeed: ConsoleChatFeed?
    let chatControl: AgentTranscriptMetalControl?
    @Binding var jumpsTo: String?

    @State private var feeds = ChatFeedCache { (hub: ConsoleChatHub) in
        ConsoleChatFeed(items: { [weak hub] in hub?.items ?? [] }, agent: { [weak hub] in hub?.agentName ?? ConsoleCopy.defaultAgent })
    }
    @State private var control = AgentTranscriptMetalControl()
    /// 正在改的那一条。编辑的单子挂在这里，不挂在它那一行上：那一行滚远了会拆掉、换给别的消息用。
    @State private var editing: ConsoleChatItem?
    @Environment(\.consoleOpenFile) private var openFile

    /// 整段聊天一个 Metal 文档（`ConsoleChatFeed`）：几条消息的字能一起选；卡片、附件、你的消息下面那一行是嵌在文档里的
    /// 原生视图（槽）。跟着末尾、「有新消息」归文档的协调器（停在底部时新来的跟到底，往上翻着不动，自己发的到底）。
    private var feed: ConsoleChatFeed {
        let feed = chatFeed ?? feeds.feed(for: hub)
        feed.linksPaths = true
        feed.slotView = { [hub, answers = feed.planAnswers, editing = $editing] slot, item in
            ConsoleChatSlots.content(slot, item: item, hub: hub, answers: answers) { editing.wrappedValue = $0 }
        }
        return feed
    }

    var body: some View {
        content
        .onChange(of: jumpsTo) { _, request in
            guard let request else { return }
            jumpsTo = nil
            guard let item = hub.items.last(where: { $0.permission?.requestID == request }) else { return }
            feed.jump(toCard: item.id) { (chatControl ?? control).reveal(itemID: $0) }
        }
        .onChange(of: hub.revealedCard) { _, card in
            guard let card else { return }
            hub.revealedCard = nil
            feed.jump(toCard: card) { (chatControl ?? control).reveal(itemID: $0) }
        }
        // 消息里的网址、文件路径都能点（`MarkdownAutolink` 写成链接）：路径按控制台的目录解析，交给本机打开（`ConsoleLinkOpener`）。
        .environment(\.openURL, OpenURLAction { url in ConsoleLinkOpener.open(url, directory: directory, inApp: openFile) })
        .sheet(item: $editing) { item in
            ConsoleMessageEditor(current: item.text, receipt: item.receipt, agent: hub.agentName) { text in
                try? hub.edit(messageID: item.id, text: text)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if hub.items.isEmpty {
            emptyState.frame(maxHeight: .infinity, alignment: .top)
        } else {
            let feed = feed
            AgentTranscriptMetalMessages(transcript: feed, style: .console,
                                         behavior: .chat(followTolerance: AgentScrollPolicy.bottomTolerance),
                                         control: chatControl ?? control)
                .frame(maxHeight: .infinity)
                // 上面还有等你处理的卡片（计划没批完、权限没答）：顶部给个「待你处理 ↑」，点一下到最近的那张。
                .overlay(alignment: .top) {
                    ConsolePendingCardsJump(feed: feed) { id in feed.jump(toCard: id) { (chatControl ?? control).reveal(itemID: $0) } }
                }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 28)).foregroundStyle(UD.text4)
            Text("在这里和 \(hub.agentName) 对话", comment: "Bot 空聊天的标题；参数是 Claude / Codex").font(UD.body).foregroundStyle(UD.text2)
            Text("计划、提醒和需要你确认的操作也会出现在这里。可以拖入图片或文件。")
                .font(UD.caption).foregroundStyle(UD.text3).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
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

/// 聊天上方的一行提示。
struct ConsoleBanner: View {
    let systemImage: String
    var tint: Color = UD.text3
    let text: String
    var actionTitle: String? = nil
    var action: () -> Void = {}
    /// 第二个按钮：不要。
    var otherTitle: String? = nil
    var other: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage).foregroundStyle(tint)
            Text(text).font(UD.caption).foregroundStyle(UD.text2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let otherTitle { UDButton(title: otherTitle, style: .secondary, height: 24, action: other) }
            if let actionTitle {
                UDButton(title: actionTitle, style: .secondary, height: 24, action: action)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        // 用分隔线和聊天分开，不铺灰底（2026-11-29 用户定：控制台里少用灰底，用线分区）。
        .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1) }
    }
}

/// 输入框里待发的一个附件：一块方的缩略图。图片画图（铺满、裁成方的），别的文件画图标、文件名与扩展名。
/// 悬停时右上角出移除钮。
struct ConsolePendingAttachmentTile: View {
    let url: URL
    let onRemove: () -> Void
    @State private var hovering = false

    /// 边长。
    static let side: CGFloat = 76

    private var isImage: Bool {
        ConsoleWire.attachmentKind(forMime: ConsoleWire.mimeType(forName: url.lastPathComponent)) == ConsoleWire.AttachmentKind.image
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Group {
            if isImage {
                ConsoleAttachmentImage(url: url, fill: true) { fileFace }
            } else {
                fileFace
            }
        }
        .frame(width: Self.side, height: Self.side)
        .clipShape(shape)
        .overlay { shape.strokeBorder(UD.border) }
        .overlay(alignment: .topTrailing) {
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                    .background { Circle().fill(.black.opacity(0.62)) }
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(5)
            .opacity(hovering ? 1 : 0)
            .help(String(localized: "移除附件"))
            .accessibilityLabel(Text("移除「\(url.lastPathComponent)」", comment: "控制台聊天：移除待发的附件"))
        }
        .contentShape(shape)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(url.lastPathComponent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: url.lastPathComponent))
    }

    /// 不是图片（或图片解不开）时：图标在上，文件名在下，最底下一行扩展名。
    private var fileFace: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(systemName: isImage ? "photo" : "doc.text")
                .font(.system(size: 15))
                .foregroundStyle(UD.text3)
            Spacer(minLength: 4)
            Text(url.deletingPathExtension().lastPathComponent)
                .font(.system(size: 10.5))
                .foregroundStyle(UD.text)
                .lineLimit(2)
                .truncationMode(.middle)
            if !url.pathExtension.isEmpty {
                Text(verbatim: url.pathExtension.uppercased())
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(UD.text4)
                    .lineLimit(1)
                    .padding(.top, 1)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - 嵌在聊天文档里的几样

/// 嵌在控制台聊天文档里的几样（`ConsoleChatFeed.Slot`）：计划卡片、没答的权限请求、附件、你的消息下面那一行。
enum ConsoleChatSlots {
    @MainActor
    static func content(_ slot: ConsoleChatFeed.Slot, item: ConsoleChatItem, hub: ConsoleChatHub,
                        answers: ConsolePlanAnswers, edit: @escaping (ConsoleChatItem) -> Void) -> AnyView {
        switch slot {
        case .plan:
            return AnyView(ConsolePlanCardView(item: item, hub: hub, answers: answers).padding(.vertical, 2)
                .environment(\.consoleAgent, hub.agentName))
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
private struct ConsoleMessageEditor: View {
    let current: String
    let receipt: String?
    let agent: String
    let onSubmit: (String) -> Void
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ConsoleCopy.editTitle).font(.headline)
            PlainTextEditor(text: $text, font: .systemFont(ofSize: ConsoleChatView.textSize), textColor: UD.text)
                .frame(minWidth: 520, minHeight: 200)
                .padding(6)
                .background(UD.inputBg, in: RoundedRectangle(cornerRadius: 8))
            Text(ConsoleCopy.editHint(receipt: receipt, agent: agent))
                .font(UD.caption).foregroundStyle(UD.text3)
            HStack {
                Spacer()
                UDButton(title: String(localized: "取消"), style: .secondary) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                UDButton(title: ConsoleCopy.saveEdit) {
                    onSubmit(text)
                    dismiss()
                }
                .disabled(!ConsoleDraftEdit.isSubmittable(text, current: current))
            }
        }
        .padding(18)
        .onAppear { text = current }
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
    /// 铺满调用方给的框、裁掉多出来的（输入框里的方形缩略图）；false 时按原比例、不放大小图。
    var fill = false
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var decoded: ConsoleDecodedImage?

    init(url: URL, fill: Bool = false, @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.url = url
        self.fill = fill
        self.placeholder = placeholder
        _decoded = State(initialValue: ConsoleDecodedImage.cache.object(forKey: url as NSURL))
    }

    var body: some View {
        Group {
            if let decoded, fill {
                Image(decorative: decoded.image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            } else if let decoded {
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
            guard let image = await ConsoleDecodedImage.load(url) else { return }
            ConsoleDecodedImage.cache.setObject(image, forKey: url as NSURL)
            decoded = image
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

    /// 缩到长边 560 像素：最大 280 点宽，Retina 上也清楚。
    @concurrent
    nonisolated static func load(_ url: URL) async -> ConsoleDecodedImage? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let size = RemoteImageGuard.pixelSize(of: data),
              let image = RemoteImageGuard.decode(data, maxPixelSize: 560) else { return nil }
        return ConsoleDecodedImage(image: image, size: size)
    }
}
