import AppKit
import UniformTypeIdentifiers

extension UTType {
    /// 文件预览 tab 拖拽载荷的专属类型。仅用于应用内拖拽。
    nonisolated static let utermFileBufferID = UTType(
        exportedAs: "com.uozi.uterm.file-buffer-id")
}

/// 预览区标签拖出来时拖拽板上的内容：标签的 id。
nonisolated enum FileBufferDragPayload {
    static func id(in pasteboard: NSPasteboard) -> UUID? {
        pasteboard.data(forType: NSPasteboard.PasteboardType(UTType.utermFileBufferID.identifier)).flatMap { String(data: $0, encoding: .utf8) }.flatMap(UUID.init(uuidString:))
    }
}
