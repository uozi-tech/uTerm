import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 控制台输入框的「粘贴」：剪贴板里的图片、在「文件」里拷贝的文件变成附件（同「照片」「文件」选进来的），文字照常进输入框。
/// 两个入口：附件菜单里的「从剪贴板粘贴」，和输入框自己的粘贴（长按菜单、键盘候选栏上「粘贴自截屏」那一格、外接键盘 ⌘V）。
///
/// 2026-12-05 用户报：截了图，键盘上出了「照片 · 粘贴自截屏」，点了没反应——SwiftUI 的输入框只收文字，图片被丢掉。
/// 所以输入框底下那个 `UITextView` 由 `MobileConsolePasteHook` 接管图片和文件的粘贴，文字仍交给它自己。
nonisolated enum MobileConsolePaste {
    /// 剪贴板里的一项读出来是什么。
    enum Piece: Sendable {
        case image(Data)
        case file(name: String, data: Data)
    }

    enum Failure: Error, Equatable {
        case unreadableImage
        case unreadableFile(String)
        case tooLarge(String)
    }

    /// 这一项要不要当附件收（图片，或者不是文字、网址的数据）。只看类型，不读内容。
    static func isAttachment(_ identifiers: [String]) -> Bool {
        imageType(in: identifiers) != nil || fileType(in: identifiers) != nil
    }

    static func imageType(in identifiers: [String]) -> String? {
        // 原本就是 PNG / JPEG 的取原样，否则取第一种图片格式（HEIC、TIFF……交给编码那步转）。
        [UTType.png, .jpeg].map(\.identifier).first(where: identifiers.contains)
            ?? identifiers.first { UTType($0)?.conforms(to: .image) == true }
    }

    /// 可以当文件传的类型：数据类型里除掉图片、文字、网址（复制文字、链接时也带着它们，不算文件）。同终端的 `TerminalPasteSource.fileType`。
    static func fileType(in identifiers: [String]) -> String? {
        identifiers.first { identifier in
            guard let type = UTType(identifier), type.conforms(to: .data) else { return false }
            return !type.conforms(to: .image) && !type.conforms(to: .text) && !type.conforms(to: .url)
        }
    }

    /// 读一项：图片转成 JPEG（同相册选的，`MobileConsoleImageEncoding`），文件按原样读，超过上限的不读。
    static func read(_ provider: NSItemProvider, limit: Int) async -> Result<Piece, Failure> {
        let identifiers = provider.registeredTypeIdentifiers
        if let type = imageType(in: identifiers) {
            var data = await loadData(provider, type: type)
            if data == nil, provider.canLoadObject(ofClass: UIImage.self) {
                // 只有 `UIImage` 对象、没有数据（别的 App 在进程里放的图）。
                data = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: UIImage.self) { object, _ in
                        continuation.resume(returning: (object as? UIImage)?.pngData())
                    }
                }
            }
            guard let data, let jpeg = await MobileConsoleImageEncoding.jpeg(from: data) else {
                return .failure(.unreadableImage)
            }
            return .success(.image(jpeg))
        }
        guard let type = fileType(in: identifiers) else { return .failure(.unreadableFile(provider.suggestedName ?? "")) }
        let suggested = provider.suggestedName
        // 系统给的文件只在回调里有效：在回调里读完（先看大小，超过上限不读）。
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                guard let url else {
                    continuation.resume(returning: .failure(.unreadableFile(suggested ?? "")))
                    return
                }
                let name = fileName(suggested: suggested, file: url, type: type)
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
                    continuation.resume(returning: .failure(.tooLarge(name)))
                    return
                }
                guard let data = try? Data(contentsOf: url) else {
                    continuation.resume(returning: .failure(.unreadableFile(name)))
                    return
                }
                continuation.resume(returning: data.count > limit ? .failure(.tooLarge(name)) : .success(.file(name: name, data: data)))
            }
        }
    }

    /// 剪贴板里的文件名常常是一串临时编号：有建议的名字就用它，扩展名跟着文件（或类型）走。
    static func fileName(suggested: String?, file: URL, type: String) -> String {
        let ext = file.pathExtension.isEmpty ? (UTType(type)?.preferredFilenameExtension ?? "") : file.pathExtension
        guard let suggested, !suggested.isEmpty else { return file.lastPathComponent }
        let base = (suggested as NSString).deletingPathExtension
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    private static func loadData(_ provider: NSItemProvider, type: String) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }
}

/// 挂在控制台输入框旁边，找到 SwiftUI 输入框底下那个 `UITextView`，接管它的图片 / 文件粘贴，文字照它原来的办：
/// - 长按菜单的「粘贴」、外接键盘 ⌘V 走 `paste(_:)`。系统的输入框剪贴板里只有图片时干脆不给「粘贴」（只改
///   `pasteConfiguration` 没用，实测），所以给这个输入框换一个运行时子类（同 KVO 的做法），只改 `canPerformAction` 与
///   `paste(_:)` 两个方法：剪贴板里有图片、文件时给「粘贴」，粘的时候交给 `onAttachments`；别的情况原样调回去。
/// - 按条目粘贴（`paste(itemProviders:)`，拖进来的也走这里）经 `UITextPasteDelegate`：图片、文件交给 `onAttachments`。
struct MobileConsolePasteHook: UIViewRepresentable {
    let onAttachments: @MainActor ([NSItemProvider]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.coordinator = context.coordinator
        probe.isUserInteractionEnabled = false
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        context.coordinator.onAttachments = onAttachments
        probe.attach()
    }

    /// 不画东西的一块：进了窗口、重新排版时往上找最近的那个 `UITextView` 挂上去（SwiftUI 可能换掉它）。
    final class Probe: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attach()
        }

        func attach() {
            guard window != nil, let coordinator else { return }
            if let current = coordinator.textView, current.window != nil { return }
            guard let textView = nearestTextView() else { return }
            coordinator.install(on: textView)
        }

        /// 一层层往上，第一个下面有 `UITextView` 的祖先里找（输入区里只有这一个输入框）。
        private func nearestTextView() -> UITextView? {
            var ancestor = superview
            for _ in 0 ..< 8 {
                guard let current = ancestor else { return nil }
                if let found = Self.firstTextView(in: current) { return found }
                ancestor = current.superview
            }
            return nil
        }

        private static func firstTextView(in root: UIView) -> UITextView? {
            if let match = root as? UITextView { return match }
            for subview in root.subviews {
                if let found = firstTextView(in: subview) { return found }
            }
            return nil
        }
    }

    final class Coordinator: NSObject, UITextPasteDelegate {
        var onAttachments: (@MainActor ([NSItemProvider]) -> Void)?
        weak var textView: UITextView?

        /// 按条目粘贴时认的类型：它原来认的（文字）再加上图片和任意数据（文件）。
        static let acceptedTypes = [UTType.image.identifier, UTType.data.identifier]

        func install(on textView: UITextView) {
            self.textView = textView
            textView.pasteDelegate = self
            var types = textView.pasteConfiguration?.acceptableTypeIdentifiers ?? [UTType.plainText.identifier]
            for type in Self.acceptedTypes where !types.contains(type) { types.append(type) }
            textView.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: types)
            MobileConsolePasteTextView.adopt(textView, coordinator: self)
        }

        /// 剪贴板里有要当附件收的（图片、文件）就交给 `onAttachments`、返回 true；没有返回 false，照原样粘文字。
        func pasteAttachments(from board: UIPasteboard) -> Bool {
            let providers = board.itemProviders.filter { MobileConsolePaste.isAttachment($0.registeredTypeIdentifiers) }
            guard !providers.isEmpty else { return false }
            onAttachments?(providers)
            return true
        }

        func textPasteConfigurationSupporting(_ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
                                              transform item: any UITextPasteItem) {
            let provider = item.itemProvider
            guard MobileConsolePaste.isAttachment(provider.registeredTypeIdentifiers) else {
                item.setDefaultResult()
                return
            }
            item.setNoResult()
            let onAttachments = onAttachments
            Task { @MainActor in onAttachments?([provider]) }
        }
    }
}

/// 给输入框换的运行时子类：只覆盖 `canPerformAction(_:withSender:)` 与 `paste(_:)`，别的都是 SwiftUI 原来那个类的。
/// 每个原类只建一次子类；接管它的 `Coordinator` 挂在实例上（关联对象）。
enum MobileConsolePasteTextView {
    private static let prefix = "uTermConsolePaste_"
    nonisolated(unsafe) private static var coordinatorKey: UInt8 = 0

    private typealias CanPerform = @convention(c) (AnyObject, Selector, Selector, Any?) -> Bool
    private typealias Paste = @convention(c) (AnyObject, Selector, Any?) -> Void

    static func adopt(_ textView: UITextView, coordinator: MobileConsolePasteHook.Coordinator) {
        objc_setAssociatedObject(textView, &coordinatorKey, coordinator, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        guard let original = object_getClass(textView) else { return }
        let originalName = NSStringFromClass(original)
        guard !originalName.hasPrefix(prefix), let subclass = subclass(of: original, named: prefix + originalName) else { return }
        object_setClass(textView, subclass)
    }

    /// 剪贴板里有没有要当附件收的（只看类型，不读内容，不会弹「允许粘贴」）。
    static func boardHasAttachments(_ board: UIPasteboard) -> Bool {
        board.hasImages || MobileConsolePaste.isAttachment(board.types)
    }

    private static func subclass(of original: AnyClass, named name: String) -> AnyClass? {
        if let existing = NSClassFromString(name) { return existing }
        guard let subclass = objc_allocateClassPair(original, name, 0) else { return nil }

        let canSelector = #selector(UIResponder.canPerformAction(_:withSender:))
        let pasteSelector = #selector(UIResponderStandardEditActions.paste(_:))
        guard let canMethod = class_getInstanceMethod(original, canSelector),
              let pasteMethod = class_getInstanceMethod(original, pasteSelector) else {
            objc_disposeClassPair(subclass)
            return nil
        }
        let superCan = unsafeBitCast(method_getImplementation(canMethod), to: CanPerform.self)
        let superPaste = unsafeBitCast(method_getImplementation(pasteMethod), to: Paste.self)

        let can: @convention(block) (AnyObject, Selector, Any?) -> Bool = { object, action, sender in
            if action == pasteSelector, boardHasAttachments(.general) { return true }
            return superCan(object, canSelector, action, sender)
        }
        let paste: @convention(block) (AnyObject, Any?) -> Void = { object, sender in
            let coordinator = objc_getAssociatedObject(object, &coordinatorKey) as? MobileConsolePasteHook.Coordinator
            if let coordinator, coordinator.pasteAttachments(from: .general) { return }
            superPaste(object, pasteSelector, sender)
        }
        class_addMethod(subclass, canSelector, imp_implementationWithBlock(can), method_getTypeEncoding(canMethod))
        class_addMethod(subclass, pasteSelector, imp_implementationWithBlock(paste), method_getTypeEncoding(pasteMethod))
        objc_registerClassPair(subclass)
        return subclass
    }
}
