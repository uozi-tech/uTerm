import Foundation

/// 手机 → Mac：把手机上的一张图片或一段文字粘贴进 Mac 当前的前台 app（`desktopPaste`）。
/// Mac 写进系统剪贴板后替用户按一下 ⌘V，所以只在手机有控制权时生效。`[u8 类型][内容]`。
///
/// 整条消息要放进一帧（`RemoteConstants.maxFrameBytes` 4 MiB），内容上限留出余量；
/// 图片超了由手机端先压（见 `RemoteDesktopPasteSource`）。Mac 认得分块时大内容走 `RemoteDesktopPasteChunk`。
nonisolated enum RemoteDesktopPaste: Equatable, Sendable {
    static let maxContentBytes = 3_800_000

    case text(String)
    case png(Data)
    case jpeg(Data)

    private enum Tag: UInt8 {
        case text = 1, png = 2, jpeg = 3
    }

    func encoded() -> Data {
        var writer = RemoteByteWriter(capacity: 1)
        switch self {
        case .text(let text):
            writer.u8(Tag.text.rawValue)
            writer.bytes(Data(text.utf8))
        case .png(let data):
            writer.u8(Tag.png.rawValue)
            writer.bytes(data)
        case .jpeg(let data):
            writer.u8(Tag.jpeg.rawValue)
            writer.bytes(data)
        }
        return writer.data
    }

    init(decoding payload: Data) throws {
        var reader = RemoteByteReader(payload)
        guard let tag = Tag(rawValue: try reader.u8()) else { throw RemoteProtocolError.malformedMessage }
        let content = reader.rest()
        guard !content.isEmpty, content.count <= Self.maxContentBytes else { throw RemoteProtocolError.malformedMessage }
        switch tag {
        case .text:
            guard let text = String(data: content, encoding: .utf8) else { throw RemoteProtocolError.malformedMessage }
            self = .text(text)
        case .png:
            self = .png(content)
        case .jpeg:
            self = .jpeg(content)
        }
    }
}

/// Mac → 手机：手机控制桌面时 Mac 剪贴板里新拷贝的文字（`desktopClipboard`），手机放进自己的剪贴板。
/// `[u8 类型][内容]`：文字是 UTF-8；太大没回传时只带原文字节数（`u32`），让手机提示一句。
///
/// 只发给 `features` 带 `desktop-clipboard` 的手机。先只做文字：图片等别的内容不回传。
nonisolated enum RemoteDesktopClipboard: Equatable, Sendable {
    /// 文字上限（UTF-8 字节）。超了发 `.tooLarge`，不截断：拷贝的半截代码粘出来比没有更糟。
    static let maxTextBytes = 1_000_000

    case text(String)
    case tooLarge(bytes: Int)

    private enum Tag: UInt8 {
        case text = 1, tooLarge = 2
    }

    /// 剪贴板里的一段文字该发什么：空文字不发（nil），超上限只报大小。
    static func message(for text: String) -> RemoteDesktopClipboard? {
        let bytes = text.utf8.count
        guard bytes > 0 else { return nil }
        return bytes <= maxTextBytes ? .text(text) : .tooLarge(bytes: bytes)
    }

    func encoded() -> Data {
        var writer = RemoteByteWriter(capacity: 5)
        switch self {
        case .text(let text):
            writer.u8(Tag.text.rawValue)
            writer.bytes(Data(text.utf8))
        case .tooLarge(let bytes):
            writer.u8(Tag.tooLarge.rawValue)
            writer.u32(UInt32(clamping: bytes))
        }
        return writer.data
    }

    init(decoding payload: Data) throws {
        var reader = RemoteByteReader(payload)
        guard let tag = Tag(rawValue: try reader.u8()) else { throw RemoteProtocolError.malformedMessage }
        switch tag {
        case .text:
            let content = reader.rest()
            guard !content.isEmpty, content.count <= Self.maxTextBytes,
                  let text = String(data: content, encoding: .utf8) else { throw RemoteProtocolError.malformedMessage }
            self = .text(text)
        case .tooLarge:
            self = .tooLarge(bytes: Int(try reader.u32()))
        }
    }
}

/// 大内容粘贴的一块：`[u32 编号][u32 偏移][u32 总长][内容]`。拼起来是 `RemoteDesktopPaste.encoded()`。
nonisolated struct RemoteDesktopPasteChunk: Equatable, Sendable {
    static let headerBytes = 12
    /// 拼完不能超过这么多：一个字节的类型加内容上限。
    static let maxTotalBytes = RemoteDesktopPaste.maxContentBytes + 1

    var pasteID: UInt32
    var offset: UInt32
    var total: UInt32
    var bytes: Data

    func encoded() -> Data {
        var writer = RemoteByteWriter(capacity: Self.headerBytes + bytes.count)
        writer.u32(pasteID)
        writer.u32(offset)
        writer.u32(total)
        writer.bytes(bytes)
        return writer.data
    }

    init(pasteID: UInt32, offset: UInt32, total: UInt32, bytes: Data) {
        self.pasteID = pasteID
        self.offset = offset
        self.total = total
        self.bytes = bytes
    }

    init(decoding payload: Data) throws {
        var reader = RemoteByteReader(payload)
        pasteID = try reader.u32()
        offset = try reader.u32()
        total = try reader.u32()
        bytes = reader.rest()
    }
}

/// Mac 这边把分块拼回一次粘贴。链路可靠有序，所以偏移必须正好接上；接不上就是对端出错，整个扔掉。
nonisolated struct RemoteDesktopPasteAssembler {
    private var pasteID: UInt32?
    private var total = 0
    private var buffer = Data()

    /// 拼完了返回内容。
    mutating func receive(_ chunk: RemoteDesktopPasteChunk) -> RemoteDesktopPaste? {
        if chunk.offset == 0 {
            // 新的一次粘贴顶掉没传完的那次。
            guard chunk.total > 0, chunk.total <= UInt32(RemoteDesktopPasteChunk.maxTotalBytes) else {
                reset()
                return nil
            }
            pasteID = chunk.pasteID
            total = Int(chunk.total)
            buffer = Data()
        }
        guard chunk.pasteID == pasteID, Int(chunk.total) == total, Int(chunk.offset) == buffer.count,
              buffer.count + chunk.bytes.count <= total else {
            reset()
            return nil
        }
        buffer.append(chunk.bytes)
        guard buffer.count == total else { return nil }
        defer { reset() }
        return try? RemoteDesktopPaste(decoding: buffer)
    }

    private mutating func reset() {
        pasteID = nil
        total = 0
        buffer = Data()
    }
}

/// 主控端 → Mac：把主控端上的一个文件（视频）传过去，贴进 Mac 当前的前台 app（`desktopPasteFile`）。
/// `[u32 编号][u64 偏移][u64 总长][u16 文件名长度][文件名][内容]`。
///
/// 文件比图片大得多，不能像 `RemoteDesktopPaste` 那样整份放在内存里拼：一块一块发，Mac 边收边写进文件
///（`RemotePastedFileReceiver`），收齐后把文件放进剪贴板、按 ⌘V。文件名每块都带（就几十个字节），接收端只认第一块的。
nonisolated struct RemoteDesktopPasteFileChunk: Equatable, Sendable {
    /// 一个文件最多这么大。
    static let maxTotalBytes: UInt64 = 4 << 30
    static let maxNameBytes = 255

    var pasteID: UInt32
    var offset: UInt64
    var total: UInt64
    var name: String
    var bytes: Data

    func encoded() -> Data {
        let name = Data(self.name.utf8.prefix(Self.maxNameBytes))
        var writer = RemoteByteWriter(capacity: 22 + name.count + bytes.count)
        writer.u32(pasteID)
        writer.u64(offset)
        writer.u64(total)
        writer.u16(UInt16(name.count))
        writer.bytes(name)
        writer.bytes(bytes)
        return writer.data
    }

    init(pasteID: UInt32, offset: UInt64, total: UInt64, name: String, bytes: Data) {
        self.pasteID = pasteID
        self.offset = offset
        self.total = total
        self.name = name
        self.bytes = bytes
    }

    init(decoding payload: Data) throws {
        var reader = RemoteByteReader(payload)
        pasteID = try reader.u32()
        offset = try reader.u64()
        total = try reader.u64()
        let length = Int(try reader.u16())
        guard length <= Self.maxNameBytes else { throw RemoteProtocolError.malformedMessage }
        // 文件名在 UTF-8 的字节上截过，末尾可能是半个字：按容错解。
        name = String(decoding: try reader.bytes(length), as: UTF8.self)
        bytes = reader.rest()
    }
}

/// 要粘贴到 Mac 的一样东西：图片 / 文字（整份在内存里），或一个文件（视频，按路径边读边传）。
nonisolated enum RemoteDesktopPasteItem: Equatable, Sendable {
    case content(RemoteDesktopPaste)
    case file(url: URL, name: String)
}

nonisolated enum RemoteDesktopPasteFileError: LocalizedError, Equatable {
    case macTooOld
    case unreadable
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .macTooOld: return String(localized: "Mac 上的 uTerm 版本太旧，不支持粘贴视频。请先更新。")
        case .unreadable: return String(localized: "无法读取这个视频")
        case .tooLarge: return String(localized: "视频太大，一次最多粘贴 4 GB")
        }
    }
}
