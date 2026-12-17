import CryptoKit
import Darwin
import Foundation
import USSHKit

/// 在 Provider 目标上执行一条 `RemoteFileRequest`：`mac …` 对 Provider 列出的 Mac（`kind` 为 `mac`）用它，
/// `RemoteMacFileProvider(send:)` 包着它，所以 `ControlHandler+Mac` 与配对过的 Mac 是同一套代码、同一种输出。
///
/// - 能用 SFTP 直接做的都用 SFTP（文件通道，协议第 11 节）：列目录、属性、读写、建删改名、权限、符号链接、改时间、
///   找文件、目录树、占用、废纸篓、等变化（轮询属性）。
/// - 按行读、改文件、哈希：读回来之后用 `RemoteFileService` 的同一份纯逻辑（`textSlice` / `edited` / `sha256Hex`）。
/// - 搜内容、复制、补丁、扩展属性、跑命令要在目标上起程序，走命令通道（第 12 节）；目标没有它就回 `unsupported`。
///   起的都是系统自带的工具，路径、模式一律经 `ControlHandler.shellJoin` 引用，或经标准输入交过去，不拼进命令里。
/// - 整树清单、批量写入（`treeManifest` / `batchApply`，工作区镜像用）回 `unsupported`，客户端会退回逐个文件的同步。
nonisolated struct ControlProviderFiles: Sendable {
    let spec: HostConnectionSpec
    let pool: any ControlConnectionPooling
    /// 目标开放了命令通道。
    let hasExec: Bool

    /// 一次搜索、遍历最多跑多久（同 `RemoteFileService.searchSeconds`），到点把已有的结果回去、标上「截断」。
    static let searchSeconds = RemoteFileService.searchSeconds

    func perform(_ request: RemoteFileRequest, body: Data) async throws -> (reply: RemoteFileReply, body: Data) {
        do {
            return try await pool.withSFTP(for: spec) { sftp in
                let files = Operation(request: request, body: body, sftp: sftp, owner: self)
                return try await files.run()
            }
        } catch let error as RemoteFileError {
            throw error
        } catch let error as ControlConnectError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let busy as SFTPChannelsBusyError {
            throw RemoteFileError(.unreachable, busy.message(host: spec.name))
        } catch {
            throw Self.fileError(error, path: request.path ?? "")
        }
    }

    /// SFTP 的错误归到文件服务那几类（`ControlHandler.macErrorCode` 再翻成命令行的码）。
    static func fileError(_ error: any Error, path: String) -> RemoteFileError {
        let code: RemoteFileError.Code
        switch ControlFilePayloadBuilder.errorCode(for: error) {
        case .file_not_found: code = .notFound
        case .permission_denied: code = .permissionDenied
        case .file_exists: code = .exists
        case .is_directory: code = .isDirectory
        case .file_too_large: code = .tooLarge
        default: code = .failed
        }
        return RemoteFileError(code, String(localized: "\(path)：\(ControlFilePayloadBuilder.errorDetail(for: error))",
                                            comment: "路径：出错原因"))
    }

    static func unsupported(_ op: RemoteFileOp) -> RemoteFileError {
        RemoteFileError(.unsupported, String(localized: "这个 Provider 目标不支持 \(op.rawValue)"))
    }
}

extension ControlProviderFiles {
    /// 一条请求的执行：借到的 SFTP 会话、按需取一次的主目录。
    nonisolated final class Operation: @unchecked Sendable {
        let request: RemoteFileRequest
        let body: Data
        let sftp: any SFTPProviding
        let owner: ControlProviderFiles
        var reply: RemoteFileReply
        var output = Data()
        private var home: String?

        init(request: RemoteFileRequest, body: Data, sftp: any SFTPProviding, owner: ControlProviderFiles) {
            self.request = request
            self.body = body
            self.sftp = sftp
            self.owner = owner
            reply = RemoteFileReply(id: request.id)
        }

        func run() async throws -> (reply: RemoteFileReply, body: Data) {
            try await dispatch()
            return (reply, output)
        }

        private func dispatch() async throws {
            switch request.op {
            case .realpath:
                reply.path = try await sftp.realPath(resolve(request.path ?? "~"))
            case .list:
                let path = try await resolve(request.path)
                reply.path = path
                reply.entries = try await list(path)
            case .stat:
                let path = try await resolve(request.path)
                reply.entry = try await entry(at: path, follow: !request.has(RemoteFileOption.noFollow))
            case .read: try await read()
            case .write: try await write()
            case .mkdir: try await makeDirectory()
            case .remove:
                try await remove(resolve(request.path), recursive: request.has(RemoteFileOption.recursive))
            case .rmdir:
                try await sftp.removeDirectory(resolve(request.path))
            case .rename: try await rename()
            case .chmod: try await changeMode()
            case .createFile:
                let path = try await resolve(request.path)
                try await sftp.createFile(path)
                if let mode = request.mode { try await sftp.setPermissions(path: path, mode: mode) }
            case .readText: try await readText()
            case .hash:
                let path = try await resolve(request.path)
                let (digest, size) = try await hash(path)
                reply.sha256 = digest
                reply.size = size
            case .edit: try await edit()
            case .symlink: try await makeSymlink()
            case .readlink:
                let path = try await resolve(request.path)
                reply.path = try await raw().sftp.readLink(raw().sftpPath(path)).string
            case .touch: try await touch()
            case .trash: try await trash()
            case .df: try await diskFree()
            case .roots:
                // 没有限定：Provider 给的账户能碰的都能碰。
                break
            case .find: try await find()
            case .tree: try await tree()
            case .du: try await diskUsage()
            case .waitChange: try await waitChange()
            case .grep: try await grep()
            case .copy: try await copy()
            case .patch: try await patch()
            case .xattr: try await extendedAttribute()
            case .exec: try await exec()
            case .treeManifest, .batchApply:
                throw ControlProviderFiles.unsupported(request.op)
            }
        }

        // MARK: - 路径

        /// `~`、`~/…`、相对路径（相对主目录）都换成绝对路径；只按字面去掉 `.` 与 `..`，不解析符号链接
        /// （同 `RemoteFileService.resolve`，但这是对方的文件系统，不能用本机的 `standardizingPath`）。
        func resolve(_ raw: String?) async throws -> String {
            guard let raw, !raw.isEmpty else { throw RemoteFileError(.invalid, String(localized: "缺少路径")) }
            guard !raw.utf8.contains(0) else { throw RemoteFileError(.invalid, String(localized: "路径里有空字符")) }
            var path = raw
            if path == "~" || path.hasPrefix("~/") || !path.hasPrefix("/") {
                let base = try await homeDirectory()
                if path == "~" {
                    path = base
                } else if path.hasPrefix("~/") {
                    path = base + String(path.dropFirst(1))
                } else {
                    path = base + "/" + path
                }
            }
            return Self.normalized(path)
        }

        static func normalized(_ path: String) -> String {
            var parts: [Substring] = []
            for part in path.split(separator: "/", omittingEmptySubsequences: true) {
                switch part {
                case ".": continue
                case "..": _ = parts.popLast()
                default: parts.append(part)
                }
            }
            return "/" + parts.joined(separator: "/")
        }

        private func homeDirectory() async throws -> String {
            if let home { return home }
            let found = try await sftp.realPath(".")
            home = found
            return found
        }

        /// SFTP 本身有、`SFTPProviding` 没有的几样（lstat、符号链接、改时间、statvfs）。
        func raw() throws -> SFTPSession {
            guard let session = sftp as? SFTPSession else { throw ControlProviderFiles.unsupported(request.op) }
            return session
        }

        // MARK: - 属性

        static func isDirectory(_ mode: UInt32) -> Bool { mode & UInt32(S_IFMT) == UInt32(S_IFDIR) }
        static func isLink(_ mode: UInt32) -> Bool { mode & UInt32(S_IFMT) == UInt32(S_IFLNK) }
        static func isRegular(_ mode: UInt32) -> Bool { mode & UInt32(S_IFMT) == UInt32(S_IFREG) }

        /// 属性。`follow` 为 false 时不跟符号链接（lstat）；跟过去是悬空链接时退回链接本身。
        func attributes(_ path: String, follow: Bool) async throws -> SFTPFileAttributes {
            let session = try raw()
            let link = try await session.sftp.lstat(session.sftpPath(path))
            guard follow, Self.isLink(link.permissions ?? 0) else { return link }
            return (try? await session.sftp.stat(session.sftpPath(path))) ?? link
        }

        static func entry(name: String, path: String?, _ attributes: SFTPFileAttributes) -> RemoteFileEntry {
            let mode = attributes.permissions ?? 0
            return RemoteFileEntry(
                name: name, path: path, isDirectory: isDirectory(mode),
                size: Int64(clamping: attributes.size ?? 0),
                mtime: Double(attributes.times?.modificationSeconds ?? 0), mode: mode,
                uid: attributes.owner?.userID ?? 0, gid: attributes.owner?.groupID ?? 0,
                owner: nil, group: nil, linkTarget: nil, sha256: nil)
        }

        func entry(at path: String, follow: Bool) async throws -> RemoteFileEntry {
            let session = try raw()
            let link = try await session.sftp.lstat(session.sftpPath(path))
            let attributes = try await self.attributes(path, follow: follow)
            var item = Self.entry(name: (path as NSString).lastPathComponent, path: path, attributes)
            if Self.isLink(link.permissions ?? 0) {
                item.linkTarget = try? await session.sftp.readLink(session.sftpPath(path)).string
            }
            return item
        }

        /// 一层目录，按名字排（同 `RemoteFileService.list`：不分大小写、数字按大小）。
        func list(_ path: String) async throws -> [RemoteFileEntry] {
            let listed = try await sftp.list(path: path)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            var entries: [RemoteFileEntry] = []
            for item in listed {
                var entry = RemoteFileEntry(
                    name: item.name, path: nil, isDirectory: item.isDirectory, size: Int64(clamping: item.size ?? 0),
                    mtime: item.modifiedAt?.timeIntervalSince1970 ?? 0, mode: item.permissions ?? 0,
                    uid: item.uid ?? 0, gid: item.gid ?? 0, owner: nil, group: nil, linkTarget: nil, sha256: nil)
                if item.isSymlink, let session = try? raw() {
                    entry.linkTarget = try? await session.sftp.readLink(session.sftpPath(path + "/" + item.name)).string
                }
                entries.append(entry)
            }
            return entries
        }

        // MARK: - 读写

        private func read() async throws {
            let path = try await resolve(request.path)
            let info = try await sftp.stat(path)
            if Self.isDirectory(info.permissions ?? 0) {
                throw RemoteFileError(.isDirectory, String(localized: "\(path)：是目录"))
            }
            let offset = request.offset ?? 0
            let length = min(max(0, request.length ?? RemoteFileLimits.transferChunkBytes), RemoteFileLimits.maxChunkBytes)
            output = length > 0 ? try await sftp.readRange(path, offset: offset, length: length) : Data()
            reply.size = info.size
            reply.eof = offset + UInt64(output.count) >= UInt64(max(0, info.size))
        }

        private func write() async throws {
            let path = try await resolve(request.path)
            guard body.count <= RemoteFileLimits.maxChunkBytes else {
                throw RemoteFileError(.tooLarge, String(localized: "一次最多写 \(RemoteFileLimits.maxChunkBytes) 字节，分片再发"))
            }
            if let expected = request.ifMatch { try await requireMatch(path, expected) }
            if request.has(RemoteFileOption.atomic) {
                if request.writeMode == "create", await exists(path) {
                    throw RemoteFileError(.exists, String(localized: "\(path)：已经存在"))
                }
                try await writeAtomically(body, to: path, mode: request.mode)
                reply.sha256 = RemoteFileService.sha256Hex(body)
                reply.size = Int64(body.count)
                return
            }
            let mode: SFTPWriteMode
            switch request.writeMode ?? "write" {
            case "create": mode = .create
            case "overwrite": mode = .overwrite
            case "write": mode = .write
            default: throw RemoteFileError(.invalid, String(localized: "writeMode 只能是 create / overwrite / write"))
            }
            // 先按要的语义打开一次（建、截断、或只是确保存在），再按偏移写：空正文也要把文件建出来。
            let handle = try await sftp.openTransferHandle(path, writeMode: mode)
            await handle.close()
            if !body.isEmpty { try await sftp.writeRange(path, offset: request.offset ?? 0, data: body, mode: .write) }
            if let mode = request.mode, request.writeMode == "create" { try await sftp.setPermissions(path: path, mode: mode) }
            // 续传到最后一片时把多出来的尾巴切掉（上一次传的是更长的旧版本）。
            if let total = request.length, total >= 0 {
                let session = try raw()
                try await session.sftp.setAttributes(SFTPFileAttributes(size: UInt64(total)), at: session.sftpPath(path))
            }
        }

        func exists(_ path: String) async -> Bool {
            if let session = try? raw() {
                return (try? await session.sftp.lstat(session.sftpPath(path))) != nil
            }
            return (try? await sftp.stat(path)) != nil
        }

        func requireMatch(_ path: String, _ expected: String) async throws {
            let actual = try await hash(path).digest
            guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
                throw RemoteFileError(.conflict, String(localized: "\(path)：文件已经变了（现在的 sha256 是 \(actual)），重新读一遍再改"))
            }
        }

        /// 写到同目录的临时文件再改名（posix-rename，原子地换掉旧文件）。原文件的权限保留。
        func writeAtomically(_ data: Data, to path: String, mode: UInt32?) async throws {
            let existing = try? await sftp.stat(path)
            if let existing, Self.isDirectory(existing.permissions ?? 0) {
                throw RemoteFileError(.isDirectory, String(localized: "\(path)：是目录"))
            }
            let temporary = path + ".uterm-\(UUID().uuidString.prefix(8))"
            let permissions = mode ?? existing?.permissions.map { $0 & 0o7777 } ?? 0o644
            do {
                let handle = try await sftp.openTransferHandle(temporary, writeMode: .create)
                await handle.close()
                if !data.isEmpty { try await sftp.writeRange(temporary, offset: 0, data: data, mode: .write) }
                try await sftp.setPermissions(path: temporary, mode: permissions)
                let session = try raw()
                try await session.sftp.rename(session.sftpPath(temporary), to: session.sftpPath(path), mode: .posixIfSupported)
            } catch {
                try? await sftp.removeFile(temporary)
                throw error
            }
        }

        /// 读回整份文件算 sha256（1 MiB 一段，内存有界）。
        func hash(_ path: String) async throws -> (digest: String, size: Int64) {
            let info = try await sftp.stat(path)
            if Self.isDirectory(info.permissions ?? 0) {
                throw RemoteFileError(.isDirectory, String(localized: "\(path)：是目录"))
            }
            var hasher = SHA256()
            var offset: UInt64 = 0
            while true {
                let chunk = try await sftp.readRange(path, offset: offset, length: 1 << 20)
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
                offset += UInt64(chunk.count)
                IOActivity.touch()
            }
            return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), Int64(offset))
        }

        // MARK: - 按行读、改文件

        /// 读一份文本文件（同 `RemoteFileService.loadText`：太大的、看起来是二进制的不读）。
        func loadText(_ path: String) async throws -> Data {
            let info = try await sftp.stat(path)
            if Self.isDirectory(info.permissions ?? 0) {
                throw RemoteFileError(.isDirectory, String(localized: "\(path)：是目录"))
            }
            try RemoteFileService.requireTextSize(info.size, path: path)
            let data = try await sftp.download(remotePath: path, maximumBytes: RemoteFileLimits.maxTextFileBytes)
            try RemoteFileService.requireText(data, path: path)
            return data
        }

        private func readText() async throws {
            let path = try await resolve(request.path)
            let data = try await loadText(path)
            reply.sha256 = RemoteFileService.sha256Hex(data)
            guard let slice = RemoteFileService.textSlice(data, request: request, reply: &reply) else { return }
            output = slice
            reply.path = path
        }

        private func edit() async throws {
            let path = try await resolve(request.path)
            _ = try RemoteFileService.editTexts(request)
            let data = try await loadText(path)
            let (updated, count) = try RemoteFileService.edited(data, request: request, path: path)
            try await writeAtomically(updated, to: path, mode: nil)
            reply.count = count
            reply.sha256 = RemoteFileService.sha256Hex(updated)
            reply.size = Int64(updated.count)
            reply.path = path
        }
    }
}
