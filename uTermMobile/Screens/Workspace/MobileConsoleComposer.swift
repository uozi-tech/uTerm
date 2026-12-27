import PhotosUI
import SwiftData
import SwiftUI
import UDesignKit
import UIKit
import UniformTypeIdentifiers

// MARK: - 输入区

/// 输入框、附件（照片、文件）、发送。附件每个最多 `RemoteConsoleLimits.attachmentBytes`；照片转成 JPEG 再发
///（HEIC 之类 Claude 不一定读得了），长边超过 2048 先缩。
/// 输入框的底边距：键盘没弹时压进 Home 指示条那一截（`composerBottomPadding`），键盘占着底边时离键盘 8。
/// 看的是键盘，不是焦点：焦点是当场变的，键盘晚一拍才动，按焦点切的话输入框会先自己跳 21pt、停一下再跟键盘上去
/// （2026-12-04 用户报）。所以在键盘要动的那一刻换，带一段和键盘差不多的动画，两样一起走。
struct MobileConsoleComposerDock: ViewModifier {
    let bottomSafeArea: CGFloat
    @State private var keyboardUp = false

    /// 键盘的起落接近临界阻尼的弹簧（Duo 录屏逐帧量的：第 3–4 帧最快，之后每帧约 ×0.74）。
    static let keyboardAnimation = Animation.spring(response: 0.3, dampingFraction: 1)

    /// 键盘（或者外接键盘时底下那条快捷栏）占着屏幕底边：这时安全区是它，不是 Home 指示条。
    nonisolated static func keyboardTakesBottom(frame: CGRect, screenHeight: CGFloat) -> Bool {
        screenHeight - frame.minY > 1
    }

    func body(content: Content) -> some View {
        content
            .padding(.bottom, keyboardUp ? 8 : MobileConsoleView.composerBottomPadding(safeArea: bottomSafeArea))
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
                guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                      let screen = note.object as? UIScreen else { return }
                let up = Self.keyboardTakesBottom(frame: frame, screenHeight: screen.bounds.height)
                guard up != keyboardUp else { return }
                withAnimation(Self.keyboardAnimation) { keyboardUp = up }
            }
    }
}

struct MobileConsoleComposer: View {
    let chat: ConsoleRemoteChat
    @Binding var focused: Bool
    /// 附件右边的模型、审批方式（`MobileBotTurnMenus`）。
    var menus: AnyView? = nil
    /// 测试用：每变一次就走一遍和按发送键一样的 `send()`（合成触摸点不动 SwiftUI 的按钮）。App 里不传。
    var sendSignal = 0
    @State private var text = ""
    @State private var files: [MobileConsolePendingFile] = []
    @State private var picker = MobileAttachmentPicker()
    @State private var problem: String?
    @State private var sending = false

    private var canSend: Bool {
        !sending && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MRadius.concentric(34 / 2, inset: 8), style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            // 聊天还没读出来时，原因写在上面那一页（`MobileConsoleTranscript`），这里不再写一遍。
            if let message = problem ?? (chat.hasLoaded ? chat.error : nil) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(M.sans(12.5)).foregroundStyle(M.warning)
                    .padding(.leading, 10)
            }
            VStack(alignment: .leading, spacing: 2) {
                // 待发的附件：文字上面一排方的缩略图（同 Claude / Codex），不是一枚枚文件条。
                if !files.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(files) { pending in
                                MobileConsolePendingTile(pending: pending) {
                                    files.removeAll { $0.id == pending.id }
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 10)
                    }
                    .scrollIndicators(.never)
                }
                MComposerField(placeholder: placeholder, text: $text, isFocused: $focused,
                               accessibilityName: placeholder, onReturn: send, onEscape: dismissKeyboard)
                    // 粘贴图片、文件（长按菜单、键盘上的「粘贴自截屏」、⌘V）变成附件；文字照常进输入框。
                    .background { MobileConsolePasteHook { picker.addPasted($0) } }
                    .padding(.horizontal, 16).padding(.top, 13).padding(.bottom, 4)
                HStack(spacing: 2) {
                    MobileAttachmentMenu(picker: picker) { text += $0; focused = true }
                    menus
                    Spacer(minLength: 4)
                    Button(action: send) {
                        // 画出来 34pt 的圆，能点的是 44pt（frame 要在 label 里面才算进点击区）。
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background { Circle().fill(canSend ? M.accent : M.text4.opacity(0.5)) }
                            .frame(width: M.minTarget, height: M.minTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(MPressStyle())
                    .disabled(!canSend)
                    .accessibilityLabel(Text("发送"))
                }
                .padding(.leading, 2).padding(.trailing, 3).padding(.bottom, 3)
            }
            .mComposerSurface(shape)
            .contentShape(shape)
            .onTapGesture {
                if !focused { focused = true }
            }
        }
        .modifier(MobileAttachmentPicking(picker: picker, onFile: append, onProblem: { problem = $0 }))
        .onChange(of: sendSignal) { _, _ in send() }
    }

    private var placeholder: String { String(localized: "给 \(chat.agentName) 发消息…", comment: "Code 会话输入框的占位；参数是 Claude Code / Codex") }

    private func dismissKeyboard() {
        focused = false
    }

    private func send() {
        guard canSend else { return }
        let message = text
        let attached = files.map(\.file)
        sending = true
        problem = nil
        Task {
            if await chat.send(text: message, files: attached) {
                text = ""
                files = []
            }
            sending = false
        }
    }

    private func append(_ file: RemoteConsoleRequest.File) {
        problem = nil
        let pending = MobileConsolePendingFile(file: file)
        files.append(pending)
        guard pending.isImage else { return }
        Task {
            guard let thumbnail = await MobileConsolePendingFile.thumbnail(file.data),
                  let index = files.firstIndex(where: { $0.id == pending.id }) else { return }
            files[index].thumbnail = thumbnail
        }
    }
}

/// 选、粘贴附件（照片、文件、剪贴板）：bot 和 Code 会话的输入框共用。读好一个给一个（`onFile`），读不了的说原因。
@MainActor
@Observable
final class MobileAttachmentPicker {
    var photos: [PhotosPickerItem] = []
    var isPickingPhotos = false
    var isImporting = false
    @ObservationIgnored var onFile: (RemoteConsoleRequest.File) -> Void = { _ in }
    @ObservationIgnored var onProblem: (String) -> Void = { _ in }

    private func append(_ file: RemoteConsoleRequest.File) {
        if file.data.count <= RemoteConsoleLimits.attachmentBytes { onFile(file) } else { onProblem(tooLarge(file.name)) }
    }

    func addPhotos(_ items: [PhotosPickerItem]) async {
        for item in items {
            // 解码、缩放、压 JPEG 不在主线程（一张原图要几百毫秒，一次最多 6 张）。
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let jpeg = await MobileConsoleImageEncoding.jpeg(from: data) else {
                onProblem(String(localized: "有一张照片读不出来", comment: "控制台聊天：照片读取失败"))
                continue
            }
            append(RemoteConsoleRequest.File(name: "IMG-\(String(UUID().uuidString.prefix(6))).jpg", data: jpeg))
        }
    }

    /// 附件菜单「从剪贴板粘贴」：图片、在「文件」里拷贝的文件加成附件；只有文字就接到输入框里（同终端键盘条的粘贴）。
    /// 只看类型决定走哪条，读内容时系统照常问「允许粘贴」。
    func pasteFromClipboard(_ board: UIPasteboard = .general, onText: (String) -> Void) {
        let attachments = board.itemProviders.filter { MobileConsolePaste.isAttachment($0.registeredTypeIdentifiers) }
        if !attachments.isEmpty {
            addPasted(attachments)
        } else if board.hasStrings, let pasted = board.string, !pasted.isEmpty {
            onText(pasted)
        } else {
            onProblem(String(localized: "剪贴板里没有可以粘贴的内容"))
        }
    }

    /// 粘贴进来的图片、文件（剪贴板或输入框的粘贴）加成待发的附件。
    func addPasted(_ providers: [NSItemProvider]) {
        Task {
            for provider in providers {
                switch await MobileConsolePaste.read(provider, limit: RemoteConsoleLimits.attachmentBytes) {
                case .success(.image(let jpeg)):
                    append(RemoteConsoleRequest.File(name: "IMG-\(String(UUID().uuidString.prefix(6))).jpg", data: jpeg))
                case .success(.file(let name, let data)):
                    append(RemoteConsoleRequest.File(name: name, data: data))
                case .failure(.unreadableImage):
                    onProblem(String(localized: "有一张照片读不出来", comment: "控制台聊天：照片读取失败"))
                case .failure(.unreadableFile(let name)):
                    onProblem(name.isEmpty ? String(localized: "无法读取这个文件")
                        : String(localized: "读不出「\(name)」", comment: "控制台聊天：附件读取失败"))
                case .failure(.tooLarge(let name)):
                    onProblem(tooLarge(name))
                }
            }
        }
    }

    func addFiles(_ urls: [URL]) async {
        for url in urls {
            switch await MobileConsoleFileReading.read(url, limit: RemoteConsoleLimits.attachmentBytes) {
            case .success(let data):
                append(RemoteConsoleRequest.File(name: url.lastPathComponent, data: data))
            case .failure(.tooLarge):
                onProblem(tooLarge(url.lastPathComponent))
            case .failure(.unreadable):
                onProblem(String(localized: "读不出「\(url.lastPathComponent)」", comment: "控制台聊天：附件读取失败"))
            }
        }
    }

    private func tooLarge(_ name: String) -> String {
        String(localized: "「\(name)」太大了，从手机最多发 \(RemoteConsoleLimits.attachmentBytes / 1_000_000) MB",
               comment: "iOS 控制台：附件超过上限")
    }
}

struct MobileAttachmentPicking: ViewModifier {
    @Bindable var picker: MobileAttachmentPicker
    let onFile: (RemoteConsoleRequest.File) -> Void
    let onProblem: (String) -> Void

    func body(content: Content) -> some View {
        picker.onFile = onFile
        picker.onProblem = onProblem
        return content
            .photosPicker(isPresented: $picker.isPickingPhotos, selection: $picker.photos, maxSelectionCount: 6, matching: .images)
            .onChange(of: picker.photos) { _, picked in
                guard !picked.isEmpty else { return }
                picker.photos = []
                Task { await picker.addPhotos(picked) }
            }
            .fileImporter(isPresented: $picker.isImporting, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                Task { await picker.addFiles(urls) }
            }
    }
}

/// 输入框左下角的「＋」。
struct MobileAttachmentMenu: View {
    let picker: MobileAttachmentPicker
    /// 剪贴板上只有文字：接到输入框里。
    let onText: (String) -> Void

    var body: some View {
        MMenu {
            Button { picker.pasteFromClipboard(onText: onText) } label: {
                Label(String(localized: "从剪贴板粘贴"), systemImage: "doc.on.clipboard")
            }
            Button { picker.isPickingPhotos = true } label: {
                Label(String(localized: "照片", comment: "控制台聊天：附加照片"), systemImage: "photo")
            }
            Button { picker.isImporting = true } label: {
                Label(String(localized: "文件", comment: "控制台聊天：附加文件"), systemImage: "doc")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(M.text2)
                .frame(width: M.minTarget, height: M.minTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("添加附件", comment: "控制台聊天：附件按钮"))
    }
}

/// 输入区里待发的一个附件。线格式 `RemoteConsoleRequest.File` 没有 id，这里另给一个，删掉一个时别的不换身份。
struct MobileConsolePendingFile: Identifiable {
    let id = UUID()
    let file: RemoteConsoleRequest.File
    /// 图片的缩略图，加进来之后在主线程外解好再填上；解好之前、不是图片时画文件块。
    var thumbnail: UIImage?

    var isImage: Bool {
        ConsoleWire.attachmentKind(forMime: ConsoleWire.mimeType(forName: file.name)) == ConsoleWire.AttachmentKind.image
    }

    /// 缩到长边 240 像素（72pt 的方块，3 倍屏）。声明的像素太多的不解（`RemoteImageGuard`）。
    @concurrent
    nonisolated static func thumbnail(_ data: Data) async -> UIImage? {
        RemoteImageGuard.decode(data, maxPixelSize: 240).map { UIImage(cgImage: $0) }
    }
}

/// 输入区里待发的一个附件：一块方的缩略图。图片铺满裁方，别的文件画图标、文件名与扩展名；右上角一直有移除钮
///（手机上没有悬停）。
struct MobileConsolePendingTile: View {
    let pending: MobileConsolePendingFile
    let onRemove: () -> Void

    /// 边长。
    static let side: CGFloat = 72

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Group {
            if let thumbnail = pending.thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: Self.side, height: Self.side)
                    .clipped()
            } else {
                fileFace
            }
        }
        .frame(width: Self.side, height: Self.side)
        .clipShape(shape)
        .overlay { shape.strokeBorder(M.border) }
        .overlay(alignment: .topTrailing) {
            // 画出来 20pt 的圆，能点的是 36pt 见方的右上角（再大就盖住整块了）。
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background { Circle().fill(.black.opacity(0.6)) }
                    .padding(5)
                    .frame(width: 36, height: 36, alignment: .topTrailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MPressStyle())
            .accessibilityLabel(Text("移除「\(pending.file.name)」", comment: "控制台聊天：移除待发的附件"))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: pending.file.name))
    }

    private var fileFace: some View {
        let name = pending.file.name as NSString
        return VStack(alignment: .leading, spacing: 0) {
            Image(systemName: pending.isImage ? "photo" : "doc")
                .font(.system(size: 15)).foregroundStyle(M.text3)
            Spacer(minLength: 4)
            Text(verbatim: name.deletingPathExtension)
                .font(M.sans(11)).foregroundStyle(M.text)
                .lineLimit(2).truncationMode(.middle)
            if !name.pathExtension.isEmpty {
                Text(verbatim: name.pathExtension.uppercased())
                    .font(M.sans(9.5, weight: .medium)).foregroundStyle(M.text4)
                    .lineLimit(1)
                    .padding(.top, 1)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// 读用户挑的文件：先看大小（超过上限就不读，免得把一整个视频读进内存），读在主线程外。
nonisolated enum MobileConsoleFileReading {
    enum Failure: Error, Equatable {
        case tooLarge
        case unreadable
    }

    @concurrent
    static func read(_ url: URL, limit: Int) async -> Result<Data, Failure> {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
            return .failure(.tooLarge)
        }
        guard let data = try? Data(contentsOf: url) else { return .failure(.unreadable) }
        // 拿不到大小（某些文件提供者）时读完再核一次。
        return data.count > limit ? .failure(.tooLarge) : .success(data)
    }
}

/// 照片转 JPEG（长边超过 2048 先缩）；还超过上限就再压一档。
nonisolated enum MobileConsoleImageEncoding {
    static let maxSide: CGFloat = 2048

    @concurrent
    static func jpeg(from data: Data) async -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let longest = max(image.size.width, image.size.height)
        let scale = longest > maxSide ? maxSide / longest : 1
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        for quality in [0.85, 0.7, 0.5] as [CGFloat] {
            if let jpeg = resized.jpegData(compressionQuality: quality), jpeg.count <= RemoteConsoleLimits.attachmentBytes {
                return jpeg
            }
        }
        return nil
    }
}
