import AppKit
import SwiftUI
import UAppKitBridge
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
    /// 画廊 / 测试用：一出来输入框里就带着这些待发的附件。App 里恒为空。
    var catalogPendingFiles: [URL] = []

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
    /// 视口里看得见的几条：上面还有没处理的卡片时顶部出「待你处理 ↑」。
    @State private var visibleRows = ConsoleVisibleRows()
    @State private var blankGuard = ConsoleBlankGuard()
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
        .appKitDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            addDropped(providers)
            return true
        }
        .onAppear {
            if pendingFiles.isEmpty, !catalogPendingFiles.isEmpty { pendingFiles = catalogPendingFiles }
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
                            .onScrollVisibilityChange(threshold: 0.2) { [visibleRows] visible in
                                visibleRows.set(item.id, visible: visible)
                            }
                            // 排出来 / 撤掉：白屏的兜底只认这个（`ConsoleBlankGuard`）。
                            .onAppear { [blankGuard] in blankGuard.rowAppeared(item.id) }
                            .onDisappear { if blankGuard.rowDisappeared(item.id) { checkBlank() } }
                    }
                    // 跟到底时滚到这里。底部留白就是它本身：锚点下面再垫 padding，`scrollTo(_, anchor: .bottom)`
                    // 就永远差这一截。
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
            // 懒栈重估高度后一行都没排出来（白屏）：挪一下滚动位置让它排（`ConsoleBlankGuard`）。
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { [blankGuard] _, geometry in
                blankGuard.track(geometry)
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, _ in checkBlank() }
            // 来了新的一条：停在底部（或者是自己刚发的）就跟到底，往上翻着不动。
            .onAppear {
                lastSeenID = hub.items.last?.id
                checkBlank()
            }
            .onChange(of: hub.items.last?.id) { _, last in
                if hub.items.last?.role == .user { followsTail = true }
                if followsTail {
                    lastSeenID = last
                    pinToBottom(proxy)
                }
            }
            // 上面还有等你处理的卡片（计划没批完、权限没答）：顶部给个「待你处理 ↑」，点一下到最近的那张。
            .overlay(alignment: .top) {
                ConsolePendingCardsJump(items: hub.items, rows: visibleRows) { jump(to: $0) }
            }
            // 往上翻着时来了新的：底部给个「新消息 ↓」，点了回到底部、接着跟。
            .overlay(alignment: .bottom) {
                let unseen = followsTail ? 0 : ConsoleUnseenMessages.count(in: hub.items, after: lastSeenID)
                ZStack {
                    if unseen > 0 {
                        ConsoleJumpPill(systemImage: "arrow.down", action: {
                            followsTail = true
                            lastSeenID = hub.items.last?.id
                            pinToBottom(proxy)
                        }) {
                            Text("新消息", comment: "控制台聊天：往上翻着时来了新消息，点了回到底部")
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
                blankGuard.cancel()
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

    /// 有消息却一行都没排出来（懒栈重估高度后）：挪一下滚动位置让它排，跟着底部的再回到底边。
    private func checkBlank() {
        blankGuard.contentChanged(
            isBlank: { [blankGuard] in !hub.items.isEmpty && !blankGuard.hasRows },
            nudge: { scrollPosition.scrollTo(y: $0) },
            settle: { y in
                if followsTail { scrollPosition.scrollTo(edge: .bottom) } else { scrollPosition.scrollTo(y: y) }
            })
    }

    /// 跳到一张卡片，顶边对齐视口顶边。懒栈按估的行高排，远处跳过去可能落不准：落下后那张还不在视口里就再跳一次。
    private func jump(to id: String) {
        followsTail = false
        tailScroll.cancel()
        pinRetry?.cancel()
        withAnimation(.easeOut(duration: 0.25)) { scrollPosition.scrollTo(id: id, anchor: .top) }
        pinRetry = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, !visibleRows.ids.contains(id) else { return }
            scrollPosition.scrollTo(id: id, anchor: .top)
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
                toolbar: {
                    Button(action: pickFiles) {
                        Image(systemName: "paperclip")
                    }
                    .buttonStyle(UDComposerGhostIconStyle())
                    .udHelp(String(localized: "添加附件", comment: "控制台聊天：附件按钮"))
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

/// 聊天里点了链接：网址交给系统；文件路径（`MarkdownAutolink` 的 `uterm-path:`）按控制台的目录解析成绝对路径，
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
/// 顶部的「↑ 待你处理：N」：视口上面还有等你处理的卡片时出现，点一下到最近的那张。只有它读看得见的行。
private struct ConsolePendingCardsJump: View {
    let items: [ConsoleChatItem]
    let rows: ConsoleVisibleRows
    let jump: (String) -> Void

    var body: some View {
        let above = ConsolePendingCards.above(in: items, visible: rows.ids)
        ZStack {
            if let nearest = above.first {
                ConsoleJumpPill(systemImage: "arrow.up", trailingIcon: false, action: { jump(nearest) }) {
                    Text("待你处理：\(above.count)", comment: "控制台聊天：视口上面还有几张没处理的卡片，点了跳过去")
                }
                .padding(.top, 10)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeOut(duration: 0.15), value: above.isEmpty)
    }
}

/// 浮在聊天上的跳转胶囊（底部「新消息 ↓」、顶部「待你处理 ↑」）。白底、细描边、投影，同聊天软件的惯例；
/// 深色下是抬升一层的面（`UD.overlay`），不是一块亮白。
private struct ConsoleJumpPill<Label: View>: View {
    let systemImage: String
    /// 图标在文字后面（「新消息 ↓」）还是前面（「↑ 待你处理」）。
    var trailingIcon = true
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if !trailingIcon { icon }
                label()
                if trailingIcon { icon }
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
        Image(systemName: systemImage).font(.system(size: 10, weight: .semibold)).foregroundStyle(UD.accent)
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
        ConsoleUserMessage(item: item, hub: hub)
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

/// 用户自己的一条消息：悬停时时间旁出「编辑」「撤回」。撤回了的只剩一行说明。
private struct ConsoleUserMessage: View {
    let item: ConsoleChatItem
    let hub: ConsoleChatHub
    @State private var hovering = false
    @State private var editing = false

    /// 排着的消息上的按钮：做不成（比如终端里刚停在确认上）就在聊天里说一声为什么。
    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { hub.note(error.localizedDescription) }
    }

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 80)
            if item.recalled == true {
                HStack(spacing: 4) {
                    Text(ConsoleCopy.recalled(afterRead: item.revisedAfterRead == true))
                    Text(verbatim: "·")
                    Text(item.date, style: .time)
                }
                .font(.system(size: 11))
                .foregroundStyle(UD.text3)
            } else {
                bubble
            }
        }
    }

    private var bubble: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !item.text.isEmpty {
                Text(item.text)
                    .font(.system(size: ConsoleMarkdown.fontSize))
                    .lineSpacing(4)
                    .foregroundStyle(UD.text)
                    .textSelection(.enabled)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 14)
                    .background(UD.fillSoft)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
            ConsoleAttachmentsView(attachments: item.attachments, hub: hub, alignment: .trailing)
            HStack(spacing: 4) {
                if hub.canRevise(item) {
                    // 悬停才显出来（不占读消息时的视线），但一直在：键盘、读屏也能用。
                    HStack(spacing: 8) {
                        Button(ConsoleCopy.editMessage) { editing = true }
                        Button(ConsoleCopy.recallMessage) { try? hub.recall(messageID: item.id) }
                    }
                    .buttonStyle(.udPlain)
                    .foregroundStyle(UD.text3)
                    .opacity(hovering ? 1 : 0)
                    .padding(.trailing, 4)
                }
                if item.isQueued {
                    // 排着的时候一直显示（不等悬停）：要不要插进这一轮、打断，正是这时候决定。
                    // 能不能按由 hub 算好写在记录上（`steerable` / `interruptible`），同手机；按下去做不成的原因记进聊天。
                    HStack(spacing: 8) {
                        if item.attachments.isEmpty, ConsoleWire.bridgeHandlesSteering(hub.bridge?.version) {
                            Button(ConsoleCopy.steerMessage) { perform { try hub.steer(messageID: item.id) } }
                                .help(ConsoleCopy.steerHelp)
                                .disabled(item.steerable == false)
                                .opacity(item.steerable == false ? 0.4 : 1)
                        }
                        Button(ConsoleCopy.interruptMessage) { perform { try hub.interrupt(messageID: item.id) } }
                            .help(ConsoleCopy.interruptHelp)
                            .disabled(item.interruptible == false)
                            .opacity(item.interruptible == false ? 0.4 : 1)
                    }
                    .buttonStyle(.udPlain)
                    .foregroundStyle(UD.accent)
                    .padding(.trailing, 4)
                }
                if let delivery = ConsoleCopy.delivery(delivered: item.delivered, receipt: item.receipt,
                                                       steered: item.steered, leftInTerminal: item.leftInTerminal,
                                                       dropped: item.dropped) {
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
                        .help(ConsoleCopy.editedDetail(afterRead: item.revisedAfterRead == true))
                    Text(verbatim: "·")
                }
                Text(item.date, style: .time)
            }
            .font(.system(size: 10.5))
            .foregroundStyle(UD.text4)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .sheet(isPresented: $editing) {
            ConsoleMessageEditor(current: item.text, receipt: item.receipt) { text in
                try? hub.edit(messageID: item.id, text: text)
            }
        }
    }
}

/// 改自己发过的一条消息。
private struct ConsoleMessageEditor: View {
    let current: String
    let receipt: String?
    let onSubmit: (String) -> Void
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ConsoleCopy.editTitle).font(.headline)
            TextEditor(text: $text)
                .font(.system(size: ConsoleMarkdown.fontSize))
                .frame(minWidth: 520, minHeight: 200)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(UD.inputBg, in: RoundedRectangle(cornerRadius: 8))
            Text(ConsoleCopy.editHint(receipt: receipt))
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
