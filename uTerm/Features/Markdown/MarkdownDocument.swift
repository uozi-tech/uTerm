import SwiftUI

/// 一篇 Markdown 整篇画成一个 Metal 文档（`MarkdownDocumentView`，markdown-core）：文件预览（Mac 的 `MarkdownBody`、iOS 的
/// 文件标签与控制台的附件）用的 SwiftUI 那一层，两端共用（同会话记录的 `AgentTranscriptMetalMessages`）。
///
/// - 源码变了（「编辑」那一面改了字、文件重读了）增量地交给核心：只重排变了的块，读者的位置、选区都留着。连着改的时候
///   最多每 100 ms 交一次（`updateInterval`），停下来时交最后那一版。`documentID` 变了是另一篇：清掉选区、回到顶上、丢掉读过的图。
/// - 链接：网页链接（`TerminalLink` 认作网址的）交给系统打开；`#标题` 跳到那个标题；别的不动。
/// - 图：`imageSource` 给源码里的地址回一张图（读、解码由它在后台做），没有来源的画核心的小方框。
/// - 大纲、跳到标题经 `control`（`MarkdownDocumentControl`）。
struct MarkdownDocument: View {
    let source: String
    /// 哪一篇（文件路径）：变了就当另一篇。
    var documentID: AnyHashable = 0
    var style: MarkdownDocumentStyle
    var imageSource: MarkdownImageSource?
    var control: MarkdownDocumentControl?

    var body: some View {
        MarkdownDocumentRepresentable(source: source, documentID: documentID, style: style, imageSource: imageSource,
                                      control: control)
    }
}

/// SwiftUI 那一侧拿得到的宿主视图：读大纲、跳到标题。
@MainActor
final class MarkdownDocumentControl {
    weak var view: MarkdownDocumentView?

    /// 大纲（顶层的标题，见 `MarkdownOutline`）。还没挂上视图时是空的。
    var outline: [MarkdownOutline.Entry] {
        guard let view else { return [] }
        return MarkdownOutline.entries(from: view.headings, source: view.sourceText)
    }

    /// 把第 `index` 个标题（`MarkdownOutline.Entry.index`）滚到顶上。
    func scrollToHeading(_ index: Int) {
        view?.scrollToHeading(index)
    }
}

#if canImport(AppKit)
private typealias DocumentViewRepresentable = NSViewRepresentable
#else
private typealias DocumentViewRepresentable = UIViewRepresentable
#endif

private struct MarkdownDocumentRepresentable: DocumentViewRepresentable {
    let source: String
    let documentID: AnyHashable
    let style: MarkdownDocumentStyle
    let imageSource: MarkdownImageSource?
    let control: MarkdownDocumentControl?
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator { Coordinator() }

    #if canImport(AppKit)
    func makeNSView(context: Context) -> MarkdownDocumentView { makeView(context: context) }
    func updateNSView(_ view: MarkdownDocumentView, context: Context) { update(view, context: context) }
    #else
    func makeUIView(context: Context) -> MarkdownDocumentView { makeView(context: context) }
    func updateUIView(_ view: MarkdownDocumentView, context: Context) { update(view, context: context) }
    #endif

    private func makeView(context: Context) -> MarkdownDocumentView {
        let view = MarkdownDocumentView(frame: .zero, style: style)
        let coordinator = context.coordinator
        view.onLink = { [weak coordinator] link in coordinator?.linkClicked(link) }
        coordinator.view = view
        return view
    }

    private func update(_ view: MarkdownDocumentView, context: Context) {
        control?.view = view
        let coordinator = context.coordinator
        coordinator.openURL = openURL
        coordinator.update(source: source, documentID: documentID, imageSource: imageSource)
    }

    @MainActor
    final class Coordinator {
        /// 连着改字时最多多久交一次（同之前的预览的重解析节流）。
        static let updateInterval: Duration = .milliseconds(100)

        weak var view: MarkdownDocumentView?
        var openURL: OpenURLAction?
        private var documentID: AnyHashable?
        /// 交给核心的那一版、还没交的最新一版。
        private var given: String?
        private var latest = ""
        private var lastGiven: ContinuousClock.Instant?
        private var pending: Task<Void, Never>?

        func update(source: String, documentID: AnyHashable, imageSource: MarkdownImageSource?) {
            guard let view else { return }
            latest = source
            if documentID != self.documentID {
                // 另一篇（同一个视图换了文件）：同一个相对地址指的可能是别的图，核心手里的尺寸、像素也丢掉。
                if self.documentID != nil { view.forgetImages() }
                self.documentID = documentID
                pending?.cancel()
                pending = nil
                view.imageSource = imageSource
                give(source, isNew: true)
                return
            }
            guard source != given, pending == nil else { return }
            let now = ContinuousClock.now
            if let last = lastGiven, now - last < Self.updateInterval {
                pending = Task { @MainActor [weak self] in
                    try? await Task.sleep(until: last + Self.updateInterval, clock: .continuous)
                    guard let self, !Task.isCancelled else { return }
                    pending = nil
                    if latest != given { give(latest, isNew: false) }
                }
            } else {
                give(source, isNew: false)
            }
        }

        private func give(_ source: String, isNew: Bool) {
            given = source
            lastGiven = .now
            view?.setMarkdown(source, isNewDocument: isNew, scrollsToEnd: false)
        }

        func linkClicked(_ link: String) {
            guard let view else { return }
            switch MarkdownDocumentLink.action(for: link, headings: { view.headings }) {
            case .heading(let index): view.scrollToHeading(index)
            case .open(let url): openURL?(url)
            case .none: break
            }
        }
    }
}

/// 预览里点了链接做什么：网页链接（`TerminalLink` 认作网址的：http、https、mailto）交给系统打开；`#锚点` 跳到那个标题；
/// 别的（相对路径、`file:`、自定义 scheme）不动——文档在主机上，里面的链接谁都能写。
nonisolated enum MarkdownDocumentLink: Equatable {
    case heading(Int)
    case open(URL)
    case none

    static func action(for link: String, headings: () -> [MarkdownCoreHandle.Heading]) -> MarkdownDocumentLink {
        if link.hasPrefix("#") {
            return MarkdownOutline.heading(forAnchor: String(link.dropFirst()), in: headings()).map { .heading($0) } ?? .none
        }
        if case .web(let url) = TerminalLink.classify(link) { return .open(url) }
        return .none
    }
}
