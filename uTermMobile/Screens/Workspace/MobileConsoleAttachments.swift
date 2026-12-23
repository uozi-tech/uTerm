import PhotosUI
import SwiftData
import SwiftUI
import UDesignKit
import UIKit
import UniformTypeIdentifiers

// MARK: - 附件

/// 图片按需从 Mac 取来画缩略图（点开看大图），别的文件一枚卡片；Markdown 的卡片点开在 uTerm 里整屏看（`ConsoleFileOpening`）。
struct MobileConsoleAttachments: View {
    let attachments: [ConsoleStoredAttachment]
    let chat: ConsoleRemoteChat
    let alignment: HorizontalAlignment

    var body: some View {
        if !attachments.isEmpty {
            VStack(alignment: alignment, spacing: 6) {
                ForEach(attachments) { attachment in
                    if attachment.info.isImage {
                        MobileConsoleImage(info: attachment.info, chat: chat)
                    } else if ConsoleFileOpening.isMarkdown(attachment.info.name) {
                        MobileConsoleDocumentChip(info: attachment.info, chat: chat)
                    } else {
                        MobileConsoleFileChip(name: attachment.info.name, size: attachment.info.size)
                    }
                }
            }
        }
    }
}

private struct MobileConsoleImage: View {
    let info: ConsoleAttachmentInfo
    let chat: ConsoleRemoteChat
    @State private var image: UIImage?
    @State private var failed = false
    @State private var viewing = false

    var body: some View {
        Group {
            if let image {
                Button { viewing = true } label: {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: min(260, image.size.width), maxHeight: min(220, image.size.height))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(M.border) }
                }
                .buttonStyle(MPressStyle())
                .accessibilityLabel(Text(verbatim: info.name))
                .fullScreenCover(isPresented: $viewing) {
                    MobileConsoleImageViewer(image: image, name: info.name)
                }
            } else if failed {
                MobileConsoleFileChip(name: info.name, size: info.size)
            } else {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(M.fillFaint)
                    .frame(width: 160, height: 110)
                    .overlay { ProgressView() }
            }
        }
        .task(id: info.id) {
            guard image == nil else { return }
            if let data = await chat.attachment(info), let decoded = UIImage(data: data) {
                image = decoded
            } else {
                failed = true
            }
        }
    }
}

private struct MobileConsoleImageViewer: View {
    let image: UIImage
    let name: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .navigationTitle(Text(verbatim: name))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "完成")) { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: Image(uiImage: image), preview: SharePreview(name, image: Image(uiImage: image)))
                    }
                }
        }
    }
}

/// Markdown 附件的卡片：点开整屏看（`MobileConsoleDocumentViewer`）。
private struct MobileConsoleDocumentChip: View {
    let info: ConsoleAttachmentInfo
    let chat: ConsoleRemoteChat
    @State private var viewing = false

    var body: some View {
        Button { viewing = true } label: {
            MobileConsoleFileChip(name: info.name, size: info.size).contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
        .accessibilityLabel(Text(verbatim: info.name))
        .fullScreenCover(isPresented: $viewing) {
            MobileConsoleDocumentViewer(info: info, chat: chat)
        }
    }
}

/// Markdown 附件整屏看：打开时从 Mac 取（`ConsoleRemoteChat.attachment`，取过的有缓存），排成 Markdown；
/// 右上角能分享给别的 App（存成同名的临时文件）。
struct MobileConsoleDocumentViewer: View {
    let info: ConsoleAttachmentInfo
    let chat: ConsoleRemoteChat
    @State private var phase: Phase = .loading
    @Environment(\.dismiss) private var dismiss

    enum Phase {
        case loading
        case loaded(text: String, file: URL?)
        case failed
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(M.surface)
                .navigationTitle(Text(verbatim: info.name))
                .navigationBarTitleDisplayMode(.inline)
                // 横屏时 iOS 27 跟着手指把标题栏滑走，「完成」也跟着没了（2026-11-29 用户报）：钉住。
                .modifier(MPinnedHeader(isPinned: true))
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "完成")) { dismiss() }
                    }
                    if case .loaded(_, let file?) = phase {
                        ToolbarItem(placement: .primaryAction) { ShareLink(item: file) }
                    }
                }
        }
        .task(id: info.id) { await load() }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .loading:
            ProgressView()
        case .failed:
            MEmptyState(icon: "warn", title: String(localized: "无法预览"),
                        message: String(localized: "没能从 Mac 取到这个文件。", comment: "控制台：手机上打开 Markdown 附件失败"),
                        actionTitle: String(localized: "关闭"), action: { dismiss() })
        case .loaded(let text, _):
            // 铺满上下两头：标题栏下面也画字、栏是磨玻璃（栏占的高交给文档，页面顶停在栏下面）；底下不留 Home 条那一截，
            // 滚到底时最后一行由文档自己停在 Home 条上面。
            // 读标题栏高的 `GeometryReader` 要留在安全区里：它自己也伸到栏下面时读到的是 0，标题栏就压在正文上。
            GeometryReader { proxy in
                let barHeight = proxy.safeAreaInsets.top
                MarkdownDocument(source: text, documentID: info.id, style: .preview, topInset: barHeight)
                    .overlay(alignment: .top) {
                        Rectangle().fill(.bar).frame(height: barHeight)
                    }
                    .ignoresSafeArea(edges: .vertical)
            }
        }
    }

    private func load() async {
        guard case .loading = phase else { return }
        guard let data = await chat.attachment(info) else {
            phase = .failed
            return
        }
        let text = String(decoding: data, as: UTF8.self)
        phase = .loaded(text: text, file: Self.shareFile(data, name: info.name))
    }

    /// 分享用的临时文件（同名，别的 App 看到的就是这个名字）。写不了就不给分享。
    private static func shareFile(_ data: Data, name: String) -> URL? {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "console-share/\(UUID().uuidString)", directoryHint: .isDirectory)
        let url = directory.appending(path: ConsoleWire.safeName(name))
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        } catch {
            return nil
        }
    }
}

private struct MobileConsoleFileChip: View {
    let name: String
    let size: Int64

    var body: some View {
        HStack(spacing: 8) {
            MIcon(name: "file", size: 15, color: M.text3)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: name).font(M.sans(13.5)).foregroundStyle(M.text).lineLimit(1).truncationMode(.middle)
                Text(verbatim: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .font(M.sans(11.5)).foregroundStyle(M.text4)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 12)
        .padding(.vertical, 8)
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(M.border))
    }
}
