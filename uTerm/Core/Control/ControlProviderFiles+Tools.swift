import Darwin
import Foundation
import USSHKit

/// `ControlProviderFiles` 的目录、删除、改名、权限、链接、时间、废纸篓、空间与等变化：都用 SFTP。
extension ControlProviderFiles.Operation {
    private typealias Files = ControlProviderFiles

    // MARK: - 目录、删除、改名、权限

    func makeDirectory() async throws {
        let path = try await resolve(request.path)
        guard request.has(RemoteFileOption.parents) else {
            try await sftp.createDirectory(path)
            if let mode = request.mode { try await sftp.setPermissions(path: path, mode: mode) }
            return
        }
        var current = ""
        for part in path.split(separator: "/") {
            current += "/" + part
            if await exists(current) { continue }
            try await sftp.createDirectory(current)
            if let mode = request.mode { try await sftp.setPermissions(path: current, mode: mode) }
        }
    }

    /// 目录要 `recursive` 才删；符号链接只删链接本身（lstat 认类型），不跟进去删到别处。
    func remove(_ path: String, recursive: Bool) async throws {
        let mode = try await attributes(path, follow: false).permissions ?? 0
        guard Self.isDirectory(mode) else { return try await sftp.removeFile(path) }
        guard recursive else { throw RemoteFileError(.isDirectory, String(localized: "\(path)：是目录")) }
        try await removeTree(path)
    }

    private func removeTree(_ directory: String) async throws {
        for item in try await sftp.list(path: directory) {
            let child = directory + "/" + item.name
            if item.isDirectory {
                try await removeTree(child)
            } else {
                try await sftp.removeFile(child)
            }
        }
        try await sftp.removeDirectory(directory)
    }

    func rename() async throws {
        let path = try await resolve(request.path)
        let destination = try await resolve(request.newPath)
        if request.has(RemoteFileOption.replace) {
            let session = try raw()
            try await session.sftp.rename(session.sftpPath(path), to: session.sftpPath(destination), mode: .posixIfSupported)
            return
        }
        if await exists(destination) { throw RemoteFileError(.exists, String(localized: "\(destination)：已经存在")) }
        try await sftp.rename(path, to: destination)
    }

    func changeMode() async throws {
        let path = try await resolve(request.path)
        guard let mode = request.mode else { throw RemoteFileError(.invalid, String(localized: "缺少 mode")) }
        try await sftp.setPermissions(path: path, mode: mode)
        guard request.has(RemoteFileOption.recursive) else { return }
        _ = try await walk(root: path, includeHidden: true, respectIgnore: false, maxDepth: nil, deadline: nil) { item in
            // 符号链接不改：会跟过去改到树外面的东西。
            if !Self.isLink(item.mode) { try await self.sftp.setPermissions(path: item.absolutePath, mode: mode) }
            return .next
        }
    }

    func makeSymlink() async throws {
        let path = try await resolve(request.path)
        guard let target = request.newPath, !target.isEmpty else {
            throw RemoteFileError(.invalid, String(localized: "缺少链接的指向"))
        }
        let session = try raw()
        if request.has(RemoteFileOption.replace),
           let existing = try? await session.sftp.lstat(session.sftpPath(path)), Self.isLink(existing.permissions ?? 0) {
            try await sftp.removeFile(path)
        }
        // 指向原样写进链接（可以是相对路径），不按本端的规则解析。
        try await session.sftp.createSymlink(at: session.sftpPath(path), pointingTo: SFTPPath(target))
    }

    func touch() async throws {
        let path = try await resolve(request.path)
        if !(await exists(path)) { try await sftp.createFile(path) }
        let date = request.seconds.map(Date.init(timeIntervalSince1970:)) ?? Date()
        let session = try raw()
        try await session.sftp.setAttributes(SFTPFileAttributes(times: SFTPFileTimes(accessDate: date, modificationDate: date)),
                                             at: session.sftpPath(path))
    }

    /// 移到主目录的 `.Trash`（Mac 的废纸篓）；重名时名字后面加上时刻。
    func trash() async throws {
        let path = try await resolve(request.path)
        guard await exists(path) else { throw RemoteFileError(.notFound, String(localized: "\(path)：不存在")) }
        let bin = try await resolve("~/.Trash")
        if !(await exists(bin)) { try await sftp.createDirectory(bin) }
        let name = (path as NSString).lastPathComponent
        var destination = bin + "/" + name
        if await exists(destination) {
            let stem = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            let stamp = String(Int(Date().timeIntervalSince1970))
            destination = bin + "/" + stem + " " + stamp + (ext.isEmpty ? "" : "." + ext)
        }
        try await sftp.rename(path, to: destination)
        reply.path = destination
    }

    func diskFree() async throws {
        let path = try await resolve(request.path ?? "~")
        reply.path = path
        do {
            let session = try raw()
            let stats = try await session.sftp.statVFS(session.sftpPath(path))
            let unit = Int64(clamping: stats.fragmentSize == 0 ? stats.blockSize : stats.fragmentSize)
            reply.bytes = Int64(clamping: stats.availableBlocks) * unit
            reply.totalBytes = Int64(clamping: stats.totalBlocks) * unit
        } catch {
            // 文件通道不认 statvfs 扩展：有命令通道就问 `df`（POSIX 格式，1024 字节一块）。
            guard owner.hasExec else { throw error }
            let result = try await tool(ControlHandler.shellJoin(["df", "-Pk", path]))
            let fields = result.output.split(separator: "\n").dropFirst().first?.split(separator: " ") ?? []
            guard fields.count >= 4, let total = Int64(fields[1]), let available = Int64(fields[3]) else {
                throw RemoteFileError(.failed, String(localized: "\(path)：读不出磁盘空间"))
            }
            reply.bytes = available * 1024
            reply.totalBytes = total * 1024
        }
    }

    /// 文件通道没有变化通知：每半秒看一次属性（目录看它下面一层的名字、大小、修改时间），有变化就回变了的路径。
    func waitChange() async throws {
        let path = try await resolve(request.path)
        let seconds = min(max(0.1, request.seconds ?? 30), 600)
        let initial = try await snapshot(path)
        let deadline = Date().addingTimeInterval(seconds)
        reply.path = path
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(500))
            IOActivity.touch()
            let current = (try? await snapshot(path)) ?? [:]
            let changed = Set(initial.keys).union(current.keys).filter { initial[$0] != current[$0] }
            if !changed.isEmpty {
                reply.timedOut = false
                reply.names = changed.sorted()
                return
            }
        }
        reply.timedOut = true
        reply.names = []
    }

    private nonisolated struct Signature: Equatable {
        let size: Int64
        let mtime: Double
        let mode: UInt32
    }

    private func snapshot(_ path: String) async throws -> [String: Signature] {
        let info = try await sftp.stat(path)
        var result = [path: Signature(size: info.size, mtime: info.mtime.timeIntervalSince1970, mode: info.permissions ?? 0)]
        guard Self.isDirectory(info.permissions ?? 0) else { return result }
        for item in try await sftp.list(path: path) {
            result[path + "/" + item.name] = Signature(size: Int64(clamping: item.size ?? 0),
                                                        mtime: item.modifiedAt?.timeIntervalSince1970 ?? 0,
                                                        mode: item.permissions ?? 0)
        }
        // 目录本身的修改时间随里面增删变，已经由下面的各项说明了；只留下面的，回的路径才准。
        if result.count > 1 { result[path] = nil }
        return result
    }
}
