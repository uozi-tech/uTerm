import AppKit
import SwiftUI
import UDesignKit
import UniformTypeIdentifiers

/// 控制台的聊天：上面是记录（消息、计划卡片、权限确认），下面是输入框（能带附件）。
struct ConsoleChatView: View {
    let hub: ConsoleChatHub
    let isRunning: Bool
    let onShowTerminal: () -> Void
    /// 桥接过期横幅上的「重新启动」。
    var onRestart: (() -> Void)? = nil
    /// 控制台的工作目录：消息里的相对路径按它解析（`ConsoleLinkOpener`）。
    var directory: String? = nil

    @State private var draft = ""
    @State private var pendingFiles: [URL] = []
    @State private var sendError: String?
    /// 附件正在主线程外读、存（`ConsoleChatHub.send(text:fileURLs:)`）：这期间不再发。
    @State private var isSending = false
    @State private var isDropTargeted = false
    /// 停在底部：新来的跟到底。用户往上翻了就是 false。
    @State private var followsTail = true
    /// 视口底边离内容底部还有多少点（`onScrollGeometryChange` 报的）。
    @State private var bottomGap: CGFloat = 0
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var tailScroll = TailScrollCoalescer()
    /// 滚完再核一次在不在底部的那一拍；用户自己滚、视图卸下时一起取消。
    @State private var pinRetry: Task<Void, Never>?
    /// 跟着底部时看到的最后一条：往上翻着时之后来的条数显示在「新消息 ↓」上（`ConsoleUnseenMessages`）。
    @State private var lastSeenID: String?
    @FocusState private var composerFocused: Bool
    @Environment(\.consoleOpenFile) private var openFile

    var body: some View {
        VStack(spacing: 0) {
            banner
            transcript
            composer
        }
        // 消息里的网址、文件路径都能点：路径按控制台的目录解析，交给本机打开（`ConsoleLinkOpener`）。
        .environment(\.markdownPathLinks, true)
        .environment(\.openURL, OpenURLAction { url in ConsoleLinkOpener.open(url, directory: directory, inApp: openFile) })
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            addDropped(providers)
            return true
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10).strokeBorder(UD.accent, lineWidth: 2).padding(6)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: 顶部提示

    @ViewBuilder private var banner: some View {
        if isRunning, !hub.isBridgeConnected {
            ConsoleBanner(
                systemImage: "hourglass",
                text: String(localized: "正在等 Claude 连上聊天。第一次启动时终端里会问是否加载开发中的 channel，请在终端里确认。",
                             comment: "控制台：桥接还没连上"),
                actionTitle: String(localized: "显示终端"), action: onShowTerminal)
        } else if isRunning, hub.isBridgeOutdated {
            ConsoleBanner(
                systemImage: "arrow.triangle.2.circlepath",
                tint: UD.warning,
                text: String(localized: "桥接已更新，这个控制台还在运行旧版。重新启动控制台生效，或在终端里用 /mcp 重连以保留对话。",
                             comment: "控制台：App 升级后正在跑的桥接脚本还是旧的"),
                actionTitle: onRestart == nil ? nil : String(localized: "重新启动"),
                action: { onRestart?() })
        } else if !isRunning, hub.undeliveredCount > 0 {
            ConsoleBanner(
                systemImage: "tray.full",
                text: String(localized: "\(hub.undeliveredCount) 条消息排队中，控制台启动后交给 Claude",
                             comment: "控制台：桥接不在时排着的消息"),
                actionTitle: nil, action: {})
        }
    }

    // MARK: 记录

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if hub.items.isEmpty {
                        emptyState
                    }
                    ForEach(hub.items) { item in
                        ConsoleChatRow(item: item, hub: hub).id(item.id)
                    }
                    // 跟到底时滚到这里。底部留白就是它本身：锚点下面再垫 padding，`scrollTo(_, anchor: .bottom)`
                    // 就永远差这一截（同 `AgentTranscriptMessages`）。
                    Color.clear.frame(height: 4).id(Self.bottomID)
                }
                .frame(maxWidth: Self.columnWidth)
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .frame(maxWidth: .infinity)
            }
            // 打开（选中这个控制台）时第一次排版就停在最后一条，不从顶上滚下来；内容不满一屏时从顶上排起。
            .scrollPosition($scrollPosition)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            // 用户自己滚了：停下来时在底部就继续跟，往上翻着就不跟（同 Code 标签页的对话记录）。
            .onScrollPhaseChange { _, phase, context in
                if phase == .tracking || phase == .interacting {
                    followsTail = false
                    tailScroll.cancel()
                    pinRetry?.cancel()
                } else if phase == .idle {
                    followsTail = AgentScrollPolicy.isNearBottom(visibleMaxY: context.geometry.visibleRect.maxY,
                                                                 contentHeight: context.geometry.contentSize.height)
                    if followsTail { lastSeenID = hub.items.last?.id }
                }
            }
            // 跟着的时候内容变高（卡片状态更新、图片）把底边挤出去了：补滚。
            .onScrollGeometryChange(for: AgentScrollPolicy.TailGeometry.self) { geometry in
                AgentScrollPolicy.TailGeometry(contentHeight: geometry.contentSize.height,
                                               containerHeight: geometry.containerSize.height,
                                               visibleMaxY: geometry.visibleRect.maxY)
            } action: { old, new in
                if followsTail, AgentScrollPolicy.needsRepin(from: old, to: new) { pinToBottom(proxy) }
            }
            // 离底部还有多远（精确值；`isNearBottom` 带几十点的容差，判断「落准了没有」不能用它）。
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                max(0, geometry.contentSize.height - geometry.visibleRect.maxY).rounded()
            } action: { _, gap in
                bottomGap = gap
            }
            // 来了新的一条：停在底部（或者是自己刚发的）就跟到底，往上翻着不动。
            .onAppear { lastSeenID = hub.items.last?.id }
            .onChange(of: hub.items.last?.id) { _, last in
                if hub.items.last?.role == .user { followsTail = true }
                if followsTail {
                    lastSeenID = last
                    pinToBottom(proxy)
                }
            }
            // 往上翻着时来了新的：底部给个「新消息 ↓」，点了回到底部、接着跟。
            .overlay(alignment: .bottom) {
                let unseen = followsTail ? 0 : ConsoleUnseenMessages.count(in: hub.items, after: lastSeenID)
                ZStack {
                    if unseen > 0 {
                        ConsoleJumpToLatestButton {
                            followsTail = true
                            lastSeenID = hub.items.last?.id
                            pinToBottom(proxy)
                        }
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                // 只给按钮的出现 / 消失加动画，别挂在整个滚动区上（贴底滚动会跟着动画）。
                .animation(.easeOut(duration: 0.15), value: unseen > 0)
            }
            .onDisappear {
                tailScroll.cancel()
                pinRetry?.cancel()
            }
        }
    }

    /// 滚到底。从上面很远的地方一步跳过去落不准（懒栈没排过的行先按估的高算，排了再修，`docs/scroll-perf-findings.md`
    /// 的 P10）：落下后不在底部就再滚，最多三次。
    private func pinToBottom(_ proxy: ScrollViewProxy, attempts: Int = 3) {
        tailScroll.schedule {
            // 滚到内容的底边（不是滚到底部那个标记的 id：从很远的地方跳过去时，懒栈按估的行高算那个标记的位置，
            // 实测每次都差 50pt、再滚也一样）。
            scrollPosition.scrollTo(edge: .bottom)
            pinRetry?.cancel()
            pinRetry = Task {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                if followsTail, bottomGap > 1, attempts > 1 { pinToBottom(proxy, attempts: attempts - 1) }
            }
        }
    }

    private static let bottomID = "console-chat-bottom"
    /// 记录与输入框的最大宽度：窗口再宽，一行也不拉得太长。
    static let columnWidth: CGFloat = 760

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 28)).foregroundStyle(UD.text4)
            Text("在这里和控制台里的 Claude 对话").font(UD.body).foregroundStyle(UD.text2)
            Text("计划、提醒和需要你确认的操作也会出现在这里。可以拖入图片或文件。")
                .font(UD.caption).foregroundStyle(UD.text3).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    // MARK: 输入

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let sendError {
                Text(sendError).font(UD.caption).foregroundStyle(UD.danger)
            }
            UDAgentComposer(
                text: $draft,
                placeholder: String(localized: "给 Claude 发消息…", comment: "控制台聊天输入框的占位"),
                minLines: 2,
                fontSize: ConsoleMarkdown.fontSize,
                canSend: canSend && !isSending,
                focus: $composerFocused,
                onSend: send,
                accessory: {
                    if !pendingFiles.isEmpty {
                        ScrollView(.horizontal) {
                            HStack(spacing: 6) {
                                ForEach(pendingFiles, id: \.self) { url in
                                    ConsolePendingFileChip(url: url) { pendingFiles.removeAll { $0 == url } }
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                    }
                },
                toolbar: {
                    Button(action: pickFiles) {
                        Image(systemName: "paperclip")
                    }
                    .buttonStyle(UDComposerGhostIconStyle())
                    .udHelp(String(localized: "添加附件", comment: "控制台聊天：附件按钮"))
                })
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

/// 聊天里点了链接：网址交给系统；文件路径（`MarkdownAutolink` 的 `uterm-path:`）按控制台的目录解析成绝对路径，
/// 经本机终端的辅助程序交给系统打开（App 带沙盒，自己打不开用户的文件；同终端里 ⌘ 点路径，`LocalPathOpening`）。
/// 相对路径只按控制台的目录解析：Claude 说的是别的目录下的文件时打不开（找不到就不做什么）。
@MainActor
enum ConsoleLinkOpener {
    enum Outcome: Equatable {
        /// 网址：交给系统。
        case system
        /// Markdown，解析好的绝对路径：在 uTerm 里开在旁边（`ConsoleFileOpening`）。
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

/// 控制台里的 Markdown（Claude 的回复、卡片的说明与草稿）：比侧栏的 Agent 对话字大一号、行距段距放宽
///（`MarkdownStyle.console`）。在 body 里同步取解析结果（`AgentTranscriptMarkdown`），懒栈第一次量高就对。
struct ConsoleMarkdown: View {
    let text: String
    var size: CGFloat = ConsoleMarkdown.fontSize

    static let fontSize: CGFloat = 14

    var body: some View {
        AgentTranscriptMarkdown(text: text, style: .console)
            .font(.system(size: size))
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
private struct ConsolePasteAttachments: ViewModifier {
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

/// 往上翻着时来了新消息：聊天底部的「新消息 ↓」。
private struct ConsoleJumpToLatestButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text("新消息", comment: "控制台聊天：往上翻着时来了新消息，点了回到底部")
                Image(systemName: "arrow.down").font(.system(size: 10, weight: .semibold))
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(UD.accent.opacity(hovering ? 0.9 : 1), in: Capsule())
            .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .pointerStyle(.link)
    }
}

/// 聊天上方的一行提示。
private struct ConsoleBanner: View {
    let systemImage: String
    var tint: Color = UD.text3
    let text: String
    let actionTitle: String?
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage).foregroundStyle(tint)
            Text(text).font(UD.caption).foregroundStyle(UD.text2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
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

/// 输入框上待发的附件。
private struct ConsolePendingFileChip: View {
    let url: URL
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: ConsoleWire.attachmentKind(forMime: ConsoleWire.mimeType(forName: url.lastPathComponent))
                  == ConsoleWire.AttachmentKind.image ? "photo" : "doc")
                .font(.system(size: 10))
            Text(url.lastPathComponent).font(UD.caption).lineLimit(1).truncationMode(.middle)
            Button(action: onRemove) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                .buttonStyle(.plain)
                .help(String(localized: "移除附件"))
                .accessibilityLabel(Text("移除「\(url.lastPathComponent)」", comment: "控制台聊天：移除待发的附件"))
        }
        .foregroundStyle(UD.text2)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(UD.fillMed, in: Capsule())
        .frame(maxWidth: 220)
    }
}

// MARK: - 一条记录

struct ConsoleChatRow: View {
    let item: ConsoleChatItem
    let hub: ConsoleChatHub

    /// 外面包一层 `VStack`：懒栈里每行是一个视图，不是裸 `switch`（裸的走慢路径）。
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
    }

    @ViewBuilder private var content: some View {
        switch item.kind {
        case .status:
            HStack(spacing: 6) {
                Text(item.text)
                Text(item.date, style: .time).foregroundStyle(UD.text4)
            }
            .font(.system(size: 11))
            .foregroundStyle(UD.text3)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
        case .plan:
            ConsolePlanCardView(item: item, hub: hub)
        case .permission:
            ConsolePermissionView(item: item, hub: hub)
        case .message, .notify:
            if item.role == .user {
                userBubble
            } else {
                claudeMessage
            }
        }
    }

    private var userBubble: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 80)
            VStack(alignment: .trailing, spacing: 6) {
                if !item.text.isEmpty {
                    Text(item.text)
                        .font(.system(size: ConsoleMarkdown.fontSize))
                        .lineSpacing(4)
                        .foregroundStyle(UD.text)
                        .textSelection(.enabled)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 14)
                        .background(UD.accentTint)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                ConsoleAttachmentsView(attachments: item.attachments, hub: hub, alignment: .trailing)
                HStack(spacing: 4) {
                    if let delivery = ConsoleCopy.delivery(delivered: item.delivered, receipt: item.receipt) {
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
                    Text(item.date, style: .time)
                }
                .font(.system(size: 10.5))
                .foregroundStyle(UD.text4)
            }
        }
    }

    private var claudeMessage: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: item.kind == .notify ? "bell" : "sparkles").font(.system(size: 10))
                Text(item.kind == .notify ? String(localized: "Claude 提醒", comment: "控制台聊天：主动提醒的标签")
                                          : String(localized: "Claude", comment: "控制台聊天：回复者"))
                    .font(UD.caption)
                Text(item.date, style: .time).font(UD.caption).foregroundStyle(UD.text4)
            }
            .foregroundStyle(UD.text3)
            if !item.text.isEmpty {
                ConsoleMarkdown(text: item.text)
                    .textSelection(.enabled)
            }
            ConsoleAttachmentsView(attachments: item.attachments, hub: hub, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 附件：图片直接画缩略图，其他文件一枚卡片。点开 Markdown 在 uTerm 里开在旁边，别的用默认 App 打开（`ConsoleFileOpening`）。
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
            guard let image = await ConsoleDecodedImage.load(url) else { return }
            ConsoleDecodedImage.cache.setObject(image, forKey: url as NSURL)
            decoded = image
        }
    }
}

/// 解好的缩略图与原图的尺寸（按点算，同原来 `NSImage` 的 72 dpi 尺寸）。`CGImage` 不可变，跨线程交出来没问题。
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
