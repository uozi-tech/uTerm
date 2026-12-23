import AppKit
import UniformTypeIdentifiers

/// Mac 控 Mac 的剪贴板：本机剪贴板 → 粘贴到那台 Mac（`RemoteDesktopPaste`），那台 Mac 拷贝的文字 → 本机剪贴板。
///
/// 这里只认图片与文字；文件、文件夹和放不进一条消息的图由 `RemoteShareController` 互传。那台 Mac 不认得互传时，拷贝的是
/// 文件就不接管 ⌘V，照常把按键发过去：粘出来的是那台 Mac 自己剪贴板里的东西。怎么打包（太大的图怎么压）与手机端共用 `RemoteDesktopPasteEncoding`。
nonisolated enum RemoteDesktopMacPasteSource {
    /// 按了 ⌘V：把本机剪贴板里的东西粘贴到那台 Mac。文件、文件夹、大图走互传（两端都认得时），文字与小图片走一条消息。
    /// 回 false = 没有能粘的，调用方照常把按键发过去。
    @MainActor
    static func paste(into session: RemoteDesktopSession) async throws -> Bool {
        if let share = RemoteShareController.attached(to: session) {
            do {
                if try await share.paste(into: session) { return true }
            } catch {
                share.report(error)
                return true
            }
        }
        guard let content = try await read() else { return false }
        session.paste(content)
        return true
    }

    /// 剪贴板里能粘过去的内容。没有图片也没有文字（或拷贝的是文件）返回 nil。
    @MainActor
    static func read(_ board: NSPasteboard = .general) async throws -> RemoteDesktopPaste? {
        let types = board.types ?? []
        if types.contains(.fileURL) { return nil }
        if let data = board.data(forType: .png) ?? board.data(forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
            ?? board.data(forType: .tiff) {
            return try await RemoteDesktopPasteEncoding.image(data: data)
        }
        if let text = board.string(forType: .string), !text.isEmpty {
            return try RemoteDesktopPasteEncoding.text(text)
        }
        return nil
    }

    /// 那台 Mac 上拷贝的文字放进本机剪贴板。返回给用户看的一句提示。
    @MainActor
    @discardableResult
    static func receive(_ content: RemoteDesktopClipboard, into board: NSPasteboard = .general) -> String {
        // 同一台 Mac 开着几扇窗口时，同一次拷贝每一路画面都回传一遍：已经是它了就不再写。
        if case .text(let text) = content, board.string(forType: .string) != text {
            board.clearContents()
            board.setString(text, forType: .string)
            RemotePasteboard.mark(board)
        }
        return RemoteDesktopPasteEncoding.receivedNote(content, source: String(localized: "那台 Mac"),
                                                       here: String(localized: "这台 Mac"))
    }
}
