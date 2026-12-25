import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 存进 `agentd` 那边的一个附件（`attachment.add`）。
nonisolated struct AgentdAttachment: Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    /// 在那台机器上的位置：编码工具自己的记录里会带着它。
    var path: String

    init?(json: [String: Any]) {
        guard let id = json["attachmentId"] as? String, let name = json["name"] as? String else { return nil }
        self.id = id
        self.name = name
        path = json["path"] as? String ?? ""
    }

    static func list(_ json: Any?) -> [AgentdAttachment] { (json as? [[String: Any]] ?? []).compactMap(AgentdAttachment.init(json:)) }
}

/// 输入框里待发的一个附件。
nonisolated struct AgentdDraftFile: Equatable, Sendable, Identifiable {
    nonisolated enum Content: Equatable, Sendable {
        /// 这台 Mac 上的文件，发的时候才读。
        case file(URL)
        case data(Data)
        /// 已经传过去的（排着的消息撤回了）。
        case uploaded(AgentdAttachment)
    }

    let id = UUID()
    var name: String
    var content: Content

    init(name: String, content: Content) {
        self.name = name
        self.content = content
    }

    init(_ url: URL) { self.init(name: url.lastPathComponent, content: .file(url)) }

    // MARK: 能不能发

    /// 同 `agentd` 的上限。
    static let maxFiles = 10
    static let maxBytes = 50 * 1024 * 1024

    nonisolated enum Refusal: Error, Equatable {
        case directory, tooLarge, unreadable, tooMany
    }

    /// 本机的一个文件收不收。
    static func check(_ url: URL) -> Refusal? {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) else { return .unreadable }
        if values.isDirectory == true { return .directory }
        return values.fileSize ?? 0 > maxBytes ? .tooLarge : nil
    }

    /// 音频、视频：编码工具都看不了，只拿得到文件的位置。
    var isMedia: Bool {
        UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .audiovisualContent) == true
    }

    // MARK: 传过去

    /// 一次传多少。经远控链路的一次请求最多 1 MB（`RemoteAgentLimits.requestBytes`），base64 之后要放得下。
    private static let chunkBytes = 512 * 1024
    /// 编码工具看不了、但系统解得开的图片：换成 JPEG。
    private static let converted: Set<UTType> = [.heic, .heif, .tiff, .bmp, UTType("public.avif")].reduce(into: []) { types, type in
        if let type { types.insert(type) }
    }

    /// 读出来，要换格式的换好。
    @concurrent
    private func load() async throws -> (name: String, data: Data) {
        var data: Data
        switch content {
        case .data(let bytes): data = bytes
        case .file(let url):
            if let refusal = Self.check(url) { throw refusal }
            guard let bytes = try? Data(contentsOf: url) else { throw Refusal.unreadable }
            data = bytes
        case .uploaded: throw Refusal.unreadable
        }
        guard data.count <= Self.maxBytes else { throw Refusal.tooLarge }
        let base = name as NSString
        guard let type = UTType(filenameExtension: base.pathExtension), Self.converted.contains(type),
              let image = RemoteImageGuard.decode(data, maxPixelSize: 4096) else { return (name, data) }
        let jpeg = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else { return (name, data) }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return (name, data) }
        return (base.deletingPathExtension + ".jpg", jpeg as Data)
    }

    /// 传到 `agentd` 那边，返回它在那边的编号。
    @MainActor
    func upload(through client: AgentdClient) async throws -> AgentdAttachment {
        if case .uploaded(let attachment) = content { return attachment }
        guard client.capabilities.contains(AgentdWire.attachmentsCapability) else { throw AgentdWire.Failure.lacksAttachments }
        let file: (name: String, data: Data)
        do { file = try await load() } catch let refusal as Refusal { throw AgentdAttachmentError(name: name, refusal: refusal) }
        var attachment: AgentdAttachment?
        var offset = 0
        repeat {
            let chunk = file.data.dropFirst(offset).prefix(Self.chunkBytes)
            var params: [String: Any] = ["offset": offset, "data": chunk.base64EncodedString()]
            if let attachment { params["attachmentId"] = attachment.id } else {
                params["name"] = file.name
                params["size"] = file.data.count
            }
            guard let stored = try await client.request("attachment.add", params).attachment else { throw AgentdWire.Failure.malformed }
            attachment = stored
            offset += chunk.count
        } while offset < file.data.count
        return attachment!
    }
}

extension AgentdDraftFile {
    /// 缩略图画什么。已经传过去的只画文件名。
    var previewURL: URL {
        if case .file(let url) = content { return url }
        return URL(fileURLWithPath: "/" + name)
    }
}

extension [AgentdDraftFile] {
    /// 加进来；加不了的返回给人看的原因。
    @MainActor
    mutating func add(_ urls: [URL], takesAttachments: Bool) -> String? {
        guard takesAttachments else { return AgentSessionText.message(for: AgentdWire.Failure.lacksAttachments) }
        var problem: String?
        for url in urls where !contains(where: { $0.content == .file(url) }) {
            let refusal = AgentdDraftFile.check(url) ?? (count >= AgentdDraftFile.maxFiles ? .tooMany : nil)
            if let refusal { problem = AgentdAttachmentError(name: url.lastPathComponent, refusal: refusal).errorDescription } else { append(.init(url)) }
        }
        return problem
    }
}

/// 一个附件发不了，和为什么。
nonisolated struct AgentdAttachmentError: LocalizedError, Equatable {
    var name: String
    var refusal: AgentdDraftFile.Refusal

    var errorDescription: String? {
        switch refusal {
        case .directory: String(localized: "「\(name)」是文件夹，不能当附件发。可以直接在消息里写它的路径。", comment: "Code 会话：拖进来的是文件夹")
        case .tooLarge: String(localized: "「\(name)」太大（上限 \(AgentdDraftFile.maxBytes / 1024 / 1024) MB）", comment: "控制台聊天：附件超过上限")
        case .unreadable: String(localized: "读不出「\(name)」", comment: "控制台聊天：附件读取失败")
        case .tooMany: String(localized: "一条消息最多带 \(AgentdDraftFile.maxFiles) 个附件", comment: "Code 会话：附件太多")
        }
    }
}

/// 用户说的一句：排着的，或者插进了正在做的那一轮。
nonisolated struct AgentdUserMessage: Equatable, Sendable, Identifiable {
    var id: String
    var prompt: String
    var files: [AgentdAttachment] = []
    /// 插进去的那一刻，这一轮已经写到哪一段。
    var afterPart: String?

    init(id: String, prompt: String, files: [AgentdAttachment] = []) {
        self.id = id
        self.prompt = prompt
        self.files = files
    }

    init?(json: [String: Any]) {
        guard let id = json["messageId"] as? String, let prompt = json["prompt"] as? String else { return nil }
        self.init(id: id, prompt: prompt, files: AgentdAttachment.list(json["attachments"]))
        afterPart = json["afterPart"] as? String
    }

    static func list(_ json: Any?) -> [AgentdUserMessage] { (json as? [[String: Any]] ?? []).compactMap(AgentdUserMessage.init(json:)) }
}
