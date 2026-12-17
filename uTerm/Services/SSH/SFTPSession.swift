import CryptoKit
import Foundation
import NIOCore
import USSHKit

/// `writeRange` 的失败发生在**哪一阶段**。
///
/// 为什么要分：`create` 档用 SSH_FXF_EXCL 打开，撞上已存在的路径时 SFTP v3 只回
/// `SSH_FX_FAILURE` + 依实现而定的文案，所以 handler 落到兜底码时会再 `stat` 一次
/// 确认「是不是已存在」。但 EXCL **打开成功之后**的写失败（磁盘满、配额、连接断）
/// 此时文件已经被建出来了，那次兜底 `stat` 必然成功 —— 「磁盘满」就被误报成
/// `file_exists`，用户照着提示加 `--force` 重传，然后再次失败。
///
/// 于是只给**打开阶段**的失败包这一层；写阶段的错误原样上抛（`ControlFilePayloadBuilder`
/// 还要认服务端状态码），handler 见不到 `.open` 就不做那次 stat 兜底。
nonisolated struct SFTPWriteStageError: Error, Sendable {
    nonisolated enum Stage: Sendable, Equatable {
        /// 打开文件（含 EXCL 冲突、权限、路径不存在）。
        case open
    }

    let stage: Stage
    let underlying: any Error

    /// 剥掉阶段外壳拿原错误；不是本类型就原样返回。错误归类（`errorCode(for:)` /
    /// `errorDetail(for:)`）一律先过这一道，免得包装把服务端状态码藏起来。
    static func unwrap(_ error: any Error) -> any Error {
        (error as? SFTPWriteStageError)?.underlying ?? error
    }

    /// 这个错误是不是「打开阶段」失败。
    static func isOpenFailure(_ error: any Error) -> Bool {
        (error as? SFTPWriteStageError)?.stage == .open
    }
}

/// `SFTPSession` 除了 SFTP 本身还要底下那条连接做的几件事。SSH 是 `ConnectedClient`，Provider 的文件通道是
/// `ProviderFilesLink`：两者共用同一份 `SFTPSession`。
nonisolated protocol SFTPSessionLink: Sendable {
    /// 一次性命令（`SFTPProviding.exec` 的契约：合并输出、至多 64 000 字节、非零退出抛错）。
    func exec(_ command: String) async throws -> String
    /// 用完了，归还 / 断开。
    func close() async
    /// 探活判死：不管别人，直接断开底下的传输，在途与之后的请求立刻失败。
    func closeTransport() async
}

nonisolated extension ConnectedClient: SFTPSessionLink {}

/// 真实 SFTP 会话：在一条已经接好的通道上跑 USSHCore 的 SFTP 客户端（SSH 的 `sftp` 子系统，或 Provider 的文件通道）。
actor SFTPSession: SFTPProviding {
    private let connected: any SFTPSessionLink
    /// 不是 private：命令行对 Provider 目标做文件操作（`ControlProviderFiles`）要用 `SFTPProviding` 之外的几样
    /// （lstat、符号链接、改时间、posix-rename、statvfs）。
    let sftp: SFTPClient
    /// 上传（`upload`）按节奏传（`SFTPUploadPacer`）。连接与同主机的终端共用时必须开：一传大文件，终端的按键要排在
    /// 几 MB 上传数据后面才发得出去。命令行的传输走自己的连接、上面没有终端，关掉换满速。
    private let pacesUploads: Bool

    init(connected: ConnectedClient, pacesUploads: Bool = true) async throws {
        // openSFTP 失败时，已建立的 SSH 传输（target + 可选 bastion）没人持有、
        // 不会被释放（actor 还没初始化完成、没有 deinit，调用方也拿不到实例去关）。
        // 故失败时先关闭 connected（关 target，再关 bastion），再把错误抛出去。
        let sftp: SFTPClient
        do {
            sftp = try await connected.target.openSFTP()
        } catch {
            await connected.close()
            throw error
        }
        self.init(sftp: sftp, link: connected, pacesUploads: pacesUploads)
    }

    /// `sftp` 已经在 `link` 的通道上启动好了。
    init(sftp: SFTPClient, link: any SFTPSessionLink, pacesUploads: Bool) {
        self.connected = link
        self.sftp = sftp
        self.pacesUploads = pacesUploads
    }

    nonisolated var escapesRawNames: Bool { true }

    /// 界面 / 调用方给的路径 → 发给服务器的字节。路径里的名字用的是 `RemoteName` 的无损写法：
    /// 不是 UTF-8 的名字显示成带转义的字符串，这里原样还原成服务器上的字节；其余路径（包括用户手打、
    /// 命令行传来的）就是它的 UTF-8，和以前一样。
    nonisolated func sftpPath(_ path: String) -> SFTPPath {
        SFTPPath(bytes: RemoteName.bytes(path))
    }

    func list(path: String) async throws -> [RemoteEntry] {
        // 不带 "." / ".."（`includingDotEntries` 默认 false）。
        let listed = try await sftp.listDirectory(sftpPath(path))
        return listed.map { entry in
            let attributes = entry.attributes
            return RemoteEntry(
                // 无损写法：不是 UTF-8 的名字各显示各的（不会几个都成了 `����.txt`），拿回来还原得出原样字节。
                name: RemoteName.display(entry.name.bytes),
                posixPermissions: attributes.permissions,
                size: attributes.size,
                modifiedAt: attributes.modificationDate,
                uid: attributes.owner?.userID,
                gid: attributes.owner?.groupID
            )
        }
    }

    func realPath(_ path: String) async throws -> String {
        RemoteName.display(try await sftp.realPath(sftpPath(path)).bytes)
    }

    func download(remotePath: String) async throws -> Data {
        try await download(remotePath: remotePath, onProgress: nil, maximumBytes: nil)
    }

    func download(remotePath: String, maximumBytes: Int) async throws -> Data {
        try await download(remotePath: remotePath, onProgress: nil,
                           maximumBytes: max(0, maximumBytes))
    }

    func upload(data: Data, toRemotePath: String) async throws {
        try await upload(data: data, toRemotePath: toRemotePath, onProgress: nil)
    }

    /// 编辑器保存：原地写（不换 inode，挂载进容器的单个文件、硬链接照样看得到改动）。
    func write(_ path: String, data: Data) async throws {
        try await writeRange(path, offset: 0, data: data, mode: .overwrite)
    }

    // MARK: - 区间读写（分片 / 断点续传的基础原语）

    /// 本地分段大小：每段先攒到内存，再交给流水线按服务器的单请求上限切片并发发出去。
    /// 4 MiB 让内存占用有界，同时不小于通道窗口（2 MiB），保证段内一直有活干。
    static let segmentBytes = 4 * 1_048_576

    func writeRange(_ path: String, offset: UInt64, data: Data,
                    mode: SFTPWriteMode) async throws {
        let flags: SFTPOpenFlags
        switch mode {
        // SSH_FXF_EXCL：路径已存在时服务端直接拒绝，绝不截断既有文件。
        case .create: flags = [.write, .create, .exclusive]
        case .overwrite: flags = [.write, .create, .truncate]
        // 不带 TRUNC / APPEND —— 分片并行写同一文件靠的就是这一档。
        case .write: flags = [.write, .create]
        }
        let file: SFTPFile
        do {
            file = try await sftp.openFile(sftpPath(path), flags: flags)
        } catch {
            // 打开阶段失败：包上阶段标记，handler 才敢做「是不是已存在」的 stat 兜底。
            throw SFTPWriteStageError(stage: .open, underlying: error)
        }
        do {
            var buffer = ByteBuffer()
            buffer.writeBytes(data)
            try await SFTPPipeline.write(USSHPipelineFile(file), data: buffer, at: offset)
            try await file.close()
        } catch {
            // 写阶段失败原样上抛（文件已经建出来了，此时的 stat 兜底只会误报 file_exists）。
            try? await file.close()
            throw error
        }
    }

    func readRange(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let file = try await sftp.openFile(sftpPath(path), flags: .read)
        do {
            let buffer = try await SFTPPipeline.read(
                USSHPipelineFile(file), offset: offset, length: length)
            try await file.close()
            return Data(buffer.readableBytesView)
        } catch {
            try? await file.close()
            throw error
        }
    }

    /// 取属性和打开同时发出去（同一条通道上的请求各有编号，应答不串），读完之后关闭不等应答：
    /// 四次往返（取属性、打开、读、关闭）并成两次。延迟 50 ms 的链路上打开一份对话记录少等约 100 ms。
    func readTail(_ path: String, maxLength: Int) async throws -> (data: Data, size: UInt64) {
        let remote = sftpPath(path)
        async let attributes = sftp.stat(remote)
        let file = try await sftp.openFile(remote, flags: .read)
        do {
            let size = UInt64(max(0, Self.clampedSize(try await attributes.size)))
            let length = Int(min(UInt64(max(0, maxLength)), size))
            var data = Data()
            if length > 0 {
                let buffer = try await SFTPPipeline.read(
                    USSHPipelineFile(file), offset: size - UInt64(length), length: length)
                data = Data(buffer.readableBytesView)
            }
            // 只读句柄，关闭失败也没有要补救的；请求照样按先后发出去，服务端在处理之后的请求前就关掉它了。
            Task { try? await file.close() }
            return (data, size)
        } catch {
            try? await file.close()
            throw error
        }
    }

    func openTransferHandle(_ path: String, writeMode: SFTPWriteMode?) async throws -> SFTPTransferHandle {
        let flags: SFTPOpenFlags
        switch writeMode {
        case nil: flags = .read
        // SSH_FXF_EXCL：路径已存在时服务端直接拒绝，绝不截断既有文件。
        case .create: flags = [.write, .create, .exclusive]
        case .overwrite: flags = [.write, .create, .truncate]
        // 不截断：并行写 / 续传都落在这档。
        case .write: flags = [.write, .create]
        }
        let file: SFTPFile
        do {
            file = try await sftp.openFile(sftpPath(path), flags: flags)
        } catch where writeMode != nil {
            throw SFTPWriteStageError(stage: .open, underlying: error)
        }
        let pipelined = USSHPipelineFile(file)
        return SFTPTransferHandle(file: pipelined, close: { await pipelined.close() })
    }

    func stat(_ path: String) async throws -> RemoteStat {
        let attrs = try await sftp.stat(sftpPath(path))
        let size = Self.clampedSize(attrs.size)
        let mtime = attrs.modificationDate ?? Date()
        return RemoteStat(size: size, mtime: mtime, permissions: attrs.permissions)
    }

    /// 一次性命令 exec —— 委托给底下的连接（SSH：复用目标连接开 exec channel，与 SFTP 子系统多路复用，
    /// 不干扰终端 PTY；Provider：另开一条命令通道）。
    func exec(_ command: String) async throws -> String {
        try await connected.exec(command)
    }

    // MARK: 目录 / 改名 / 删除

    func rename(_ path: String, to newPath: String) async throws {
        // 标准 RENAME（目标已存在时服务器拒绝），与以前一样不覆盖。
        try await sftp.rename(sftpPath(path), to: sftpPath(newPath))
    }
    func removeFile(_ path: String) async throws {
        try await sftp.remove(sftpPath(path))
    }
    func removeDirectory(_ path: String) async throws {
        try await sftp.removeDirectory(sftpPath(path))
    }
    func createDirectory(_ path: String) async throws {
        try await sftp.createDirectory(sftpPath(path))
    }

    /// 新建空文件：`.create | .exclusive`（SSH_FXF_CREAT | SSH_FXF_EXCL）——
    /// EXCL 让服务器在路径已存在时直接拒绝，绝不截断既有文件。开成功即关闭，
    /// 留下一个 0 字节文件。
    func createFile(_ path: String) async throws {
        let file = try await sftp.openFile(sftpPath(path),
            flags: [.write, .create, .exclusive]
        )
        try await file.close()
    }

    func setPermissions(path: String, mode: UInt32) async throws {
        // SFTP setstat：只带权限位（`& 0o777`），保留文件类型位不动。
        var attrs = SFTPFileAttributes()
        attrs.permissions = mode & 0o777
        try await sftp.setAttributes(attrs, at: sftpPath(path))
    }

    // MARK: 带进度传输

    func upload(data: Data, toRemotePath: String,
                onProgress: (@Sendable (TransferProgress) -> Void)?) async throws {
        let total = Int64(data.count)
        try await replacing(toRemotePath) { file in
            let pipelined = USSHPipelineFile(file)
            var offset = 0
            var pacer = pacesUploads ? SFTPUploadPacer() : nil
            var progressEmitter = TransferProgressEmitter(totalBytes: total)
            func emitProgress(_ bytesDone: Int64) {
                if progressEmitter.shouldEmit(bytesDone: bytesDone) {
                    onProgress?(TransferProgress(bytesDone: bytesDone, bytesTotal: total))
                }
            }
            emitProgress(0)
            while offset < data.count {
                try Task.checkCancellation()
                let end = min(offset + Self.segmentBytes, data.count)
                var buffer = ByteBuffer()
                buffer.writeBytes(data[(data.startIndex + offset)..<(data.startIndex + end)])
                try await SFTPPipeline.write(pipelined, data: buffer, at: UInt64(offset), pacer: &pacer)
                offset = end
                emitProgress(Int64(offset))
            }
            emitProgress(total)
        }
    }

    func upload(localURL: URL, toRemotePath: String,
                onProgress: (@Sendable (TransferProgress) -> Void)?) async throws {
        // 先确认本地文件读得到，再在远端建文件（读不到就别把远端的同名文件截断了）。
        let total = Int64(max(0, try localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0))
        try FileHandle(forReadingFrom: localURL).close()
        try await replacing(toRemotePath) { remoteFile in
            var progressEmitter = TransferProgressEmitter(totalBytes: total)
            // 一次读一段本地文件（内存有界），整段交给流水线并发写出去。写完最后一片时报到总数（emitter 必放行）。
            try await SFTPPipeline.write(USSHPipelineFile(remoteFile), contentsOf: localURL,
                                         segmentBytes: Self.segmentBytes, paced: pacesUploads) { written, _ in
                if progressEmitter.shouldEmit(bytesDone: written) {
                    onProgress?(TransferProgress(bytesDone: written, bytesTotal: total))
                }
            }
        }
    }

    // MARK: 整份写（上传、保存）

    /// 把 `remotePath` 整份写成 `write` 写出的内容。
    ///
    /// - **目标已经在**（任何类型，或者说不清在不在）：原地写（`[.write, .create, .truncate]`），和迁移之前一模一样。
    ///   不换 inode：Docker / Kubernetes 单文件挂载、硬链接、开着它的进程与文件监听看到的都是同一个文件，属主、
    ///   权限、ACL、扩展属性、SELinux 标签不动，只读文件照样写不进去；代价也和以前一样，写到一半失败时目标是半截的。
    /// - **新建文件**：先写同目录的临时文件 `.<名字>.uterm-upload.tmp`（独占创建），写完再改名到目标；失败、取消、
    ///   断线时目标位置上什么都没有，临时文件就地删掉（关句柄和删文件在同一个不继承取消、有时限的任务里）。
    ///
    /// 临时文件名是固定的：断线时删不掉的那一个，下次往同一个名字上传时发现它（普通文件）就先删掉再用，
    /// 所以每个名字最多残留一个，直到下一次上传同名文件。见 `claimTemporary`。
    private func replacing(_ remotePath: String,
                           write: (SFTPFile) async throws -> Void) async throws {
        let target = sftpPath(remotePath)
        let isNew: Bool
        do {
            _ = try await sftp.lstat(target)
            isNew = false
        } catch let error as SFTPError where error.statusCode == .noSuchFile || error.statusCode == .noSuchPath {
            isNew = true
        } catch {
            // 说不清目标在不在（权限之类）：交给原地写，让真正的错误在打开时报出来。
            try Task.checkCancellation()
            isNew = false
        }
        guard isNew else { return try await writeInPlace(target, write: write) }

        let temporary = Self.temporaryUploadPath(for: target)
        guard let file = try await claimTemporary(temporary) else {
            // 临时文件建不出来（名字太长、有人在那儿放了别的东西……）：独占地直接建目标，失败时删掉的也只是自己建的。
            return try await writeNewFileDirectly(target, write: write)
        }
        do {
            try await write(file)
            try await file.close()
            // `.standard`：这期间别人在同一个名字上建了文件，就报错而不是盖掉它。
            try await sftp.rename(temporary, to: target, mode: .standard)
        } catch {
            await discard(file, at: temporary)
            throw error
        }
    }

    /// 独占地建临时文件。已经有一个普通文件（上次断线留下的）就删掉再建一次；是别的东西（符号链接、目录）就不碰，
    /// 返回 nil。建不出来也返回 nil。
    private func claimTemporary(_ temporary: SFTPPath) async throws -> SFTPFile? {
        for attempt in 0..<2 {
            do {
                return try await sftp.openFile(temporary, flags: [.write, .create, .exclusive])
            } catch {
                try Task.checkCancellation()
                guard attempt == 0,
                      let stale = try? await sftp.lstat(temporary),
                      (stale.permissions ?? 0) & 0o170000 == 0o100000,
                      (try? await sftp.remove(temporary)) != nil
                else { return nil }
            }
        }
        return nil
    }

    private func writeNewFileDirectly(_ target: SFTPPath, write: (SFTPFile) async throws -> Void) async throws {
        let file: SFTPFile
        do {
            file = try await sftp.openFile(target, flags: [.write, .create, .exclusive])
        } catch let error as SFTPError where error.statusCode == .fileAlreadyExists || error.statusCode == .failure {
            // 期间有人建了它（SFTP v3 撞上 EXCL 只回 failure）：退回原地写。别的错误（权限、路径不在……）照实报。
            try Task.checkCancellation()
            return try await writeInPlace(target, write: write)
        }
        do {
            try await write(file)
            try await file.close()
        } catch {
            await discard(file, at: target)
            throw error
        }
    }

    private func writeInPlace(_ target: SFTPPath, write: (SFTPFile) async throws -> Void) async throws {
        let file = try await sftp.openFile(target, flags: [.write, .create, .truncate])
        do {
            try await write(file)
            try await file.close()
        } catch {
            await discard(file, at: nil)
            throw error
        }
    }

    /// 失败、取消之后的收尾：关句柄、删掉自己建的文件。在不继承取消的任务里做，最多等 `cleanupDeadline`
    /// （连接已经断了时两个请求都不会有回音，不能让调用方一直等）。
    static let cleanupDeadline: Duration = .seconds(3)

    private func discard(_ file: SFTPFile, at path: SFTPPath?) async {
        let sftp = sftp
        await Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    try? await file.close()
                    if let path { try? await sftp.remove(path) }
                }
                group.addTask { try? await Task.sleep(for: Self.cleanupDeadline) }
                await group.next()
                group.cancelAll()
            }
        }.value
    }

    /// 目标旁边的隐藏临时文件：`<目录>/.<名字>.uterm-upload.tmp`（按字节拼，不是 UTF-8 的名字照样对）。
    ///
    /// 文件名最多 255 字节（ext4 / XFS / APFS 的 NAME_MAX）：名字长到加上前后缀会超的（超过 237 字节，比如 80 来个
    /// 汉字），截短成「前一段 + `~` + 整个名字 SHA-256 的前 16 位十六进制」，不同的长名字不会撞到同一个临时文件。
    /// 截短按字符边界来（名字是合法 UTF-8 时）。
    nonisolated static func temporaryUploadPath(for target: SFTPPath) -> SFTPPath {
        let bytes = Array(target.bytes)
        let slash = bytes.lastIndex(of: UInt8(ascii: "/"))
        let directory = slash.map { Array(bytes[...$0]) } ?? []
        let name = slash.map { Array(bytes[($0 + 1)...]) } ?? bytes
        let suffix = Array(".uterm-upload.tmp".utf8)
        let budget = maximumNameBytes - 1 - suffix.count
        var stem = name
        if name.count > budget {
            let digest = CryptoKit.SHA256.hash(data: Data(name)).prefix(8).map { String(format: "%02x", $0) }.joined()
            let tag = Array("~\(digest)".utf8)
            stem = truncatedOnCharacterBoundary(name, toBytes: budget - tag.count) + tag
        }
        return SFTPPath(bytes: directory + Array(".".utf8) + stem + suffix)
    }

    /// 一个文件名最多多少字节。
    nonisolated static let maximumNameBytes = 255

    /// 截到最多 `limit` 字节；是合法 UTF-8 时不切断字符（不是的话按字节截，反正本来就不是字符）。
    nonisolated static func truncatedOnCharacterBoundary(_ bytes: [UInt8], toBytes limit: Int) -> [UInt8] {
        guard bytes.count > limit else { return bytes }
        guard let text = String(validating: bytes, as: UTF8.self) else { return Array(bytes.prefix(limit)) }
        var result: [UInt8] = []
        for character in text {
            let size = String(character).utf8.count
            guard result.count + size <= limit else { break }
            result += Array(String(character).utf8)
        }
        return result
    }

    func download(remotePath: String,
                  onProgress: (@Sendable (TransferProgress) -> Void)?) async throws -> Data {
        try await download(remotePath: remotePath, onProgress: onProgress,
                           maximumBytes: nil)
    }

    func download(remotePath: String, toLocalURL localURL: URL,
                  onProgress: (@Sendable (TransferProgress) -> Void)?) async throws {
        let attrs = try await sftp.stat(sftpPath(remotePath))
        let total = Self.clampedSize(attrs.size)
        let remoteFile = try await sftp.openFile(sftpPath(remotePath), flags: .read)
        var remoteClosed = false
        let destination: AtomicDownloadDestination
        do {
            destination = try AtomicDownloadDestination(for: localURL)
        } catch {
            try? await remoteFile.close()
            throw error
        }
        defer { destination.cleanup() }
        do {
            let localFile = try destination.openTemporaryFileHandle()
            do {
                let pipelined = USSHPipelineFile(remoteFile)
                var offset: UInt64 = 0
                var progressEmitter = TransferProgressEmitter(totalBytes: total)
                func emitProgress(_ bytesDone: Int64) {
                    if progressEmitter.shouldEmit(bytesDone: bytesDone) {
                        onProgress?(TransferProgress(bytesDone: bytesDone, bytesTotal: total))
                    }
                }
                emitProgress(0)
                // 按 stat 的 size 精确分段（每段必须读满），再把传输期间长出来的尾巴读完。
                _ = try await readWholeFile(
                    pipelined, declaredSize: total, maximumBytes: nil
                ) { buffer in
                    try localFile.write(contentsOf: Data(buffer.readableBytesView))
                    offset += UInt64(buffer.readableBytes)
                    emitProgress(Int64(clamping: offset))
                }
                try localFile.synchronize()
                try localFile.close()
                try await remoteFile.close()
                remoteClosed = true
                try destination.commit()
                emitProgress(Int64(clamping: offset))
            } catch {
                try? localFile.close()
                throw error
            }
        } catch {
            if !remoteClosed {
                try? await remoteFile.close()
            }
            throw error
        }
    }

    /// 真正的流式下载内核。`maximumBytes` 非 nil 时同时在 stat 后与每个 chunk
    /// append 前检查，既挡已知大文件，也挡下载期间被替换/错误上报 size 的对象。
    private func download(
        remotePath: String,
        onProgress: (@Sendable (TransferProgress) -> Void)?,
        maximumBytes: Int?
    ) async throws -> Data {
        let attrs = try await sftp.stat(sftpPath(remotePath))
        let total = Self.clampedSize(attrs.size)
        if let maximumBytes, total > Int64(maximumBytes) {
            throw SFTPDownloadLimitExceeded(observedBytes: total,
                                            maximumBytes: maximumBytes)
        }
        let file = try await sftp.openFile(sftpPath(remotePath), flags: .read)
        do {
            var data = Data()
            let pipelined = USSHPipelineFile(file)
            var offset: UInt64 = 0
            var progressEmitter = TransferProgressEmitter(totalBytes: total)
            func emitProgress(_ bytesDone: Int64) {
                if progressEmitter.shouldEmit(bytesDone: bytesDone) {
                    onProgress?(TransferProgress(bytesDone: bytesDone, bytesTotal: total))
                }
            }
            emitProgress(0)
            _ = try await readWholeFile(
                pipelined, declaredSize: total, maximumBytes: maximumBytes
            ) { buffer in
                data.append(contentsOf: buffer.readableBytesView)
                offset += UInt64(buffer.readableBytes)
                emitProgress(Int64(clamping: offset))
            }
            emitProgress(Int64(data.count))
            try await file.close()
            return data
        } catch {
            try? await file.close()
            throw error
        }
    }

    /// 整文件读的**唯一**内核：先按 `declaredSize`（stat 的大小）精确分段读，每段
    /// 必须读满；`declaredSize` 之后再用非严格模式把「stat 之后文件又长大」的尾巴读完。
    ///
    /// 这两句合起来堵的是一个数据完整性事故：以前的判据是「这一段返回的字节数少于
    /// 请求 = EOF，收工」。服务端一次短读 / 空读（网络抖动、并发写、实现偷懒）就能让
    /// 12 MiB 的下载在 116 KiB 处**报成功**。现在长度已知的部分一律
    /// `requireFullLength`，短了就抛 `SFTPShortReadError`，绝不静默收尾。
    ///
    /// `onSegment` 逐段消费（写本地文件 / 追加进内存），保证内存有界。
    /// 返回实际读到的总字节数。
    private func readWholeFile(
        _ file: some SFTPPipelineFile,
        declaredSize: Int64,
        maximumBytes: Int?,
        onSegment: (ByteBuffer) throws -> Void
    ) async throws -> Int64 {
        var offset: UInt64 = 0
        var produced: Int64 = 0
        var remaining = max(0, declaredSize)
        while remaining > 0 {
            try Task.checkCancellation()
            let want = Int(min(Int64(Self.segmentBytes), remaining))
            try Self.checkDownloadLimit(maximumBytes, produced: produced, incoming: want)
            let buffer = try await SFTPPipeline.read(
                file, offset: offset, length: want, requireFullLength: true)
            try onSegment(buffer)
            offset += UInt64(want)
            produced += Int64(want)
            remaining -= Int64(want)
        }
        // stat 之后还在长（日志文件之类）：非严格地续读，读不满才是真的到头。
        // 第一发只探一个请求那么长 —— 绝大多数文件没在长，拿整段 4 MiB 去探
        // 等于每次下载白发几十上百个必然落空的并发 READ。确认在长了再切回整段。
        var want = SFTPPipeline.chunkLength(serverLimit: file.maximumReadLength)
        while true {
            try Task.checkCancellation()
            let buffer = try await SFTPPipeline.read(file, offset: offset, length: want)
            let count = buffer.readableBytes
            if count > 0 {
                try Self.checkDownloadLimit(maximumBytes, produced: produced, incoming: count)
                try onSegment(buffer)
                offset += UInt64(count)
                produced += Int64(count)
            }
            if count < want { break }
            want = Self.segmentBytes
        }
        return produced
    }

    /// 有界下载的闸：**追加之前**判，绝不先把超限的数据收进内存再说。
    private nonisolated static func checkDownloadLimit(
        _ maximumBytes: Int?,
        produced: Int64,
        incoming: Int
    ) throws {
        guard let maximumBytes else { return }
        let after = produced + Int64(incoming)
        guard after > Int64(maximumBytes) else { return }
        throw SFTPDownloadLimitExceeded(observedBytes: after, maximumBytes: maximumBytes)
    }

    /// SFTP size 是 UInt64；恶意/损坏服务端可回报大于 Int64.max 的值。直接
    /// `Int64(value)` 会 trap，把网络输入变成进程级 DoS，因此统一饱和转换。
    nonisolated static func clampedSize(_ size: UInt64?) -> Int64 {
        guard let size else { return 0 }
        return size > UInt64(Int64.max) ? Int64.max : Int64(size)
    }

    func close() async {
        await sftp.close()
        await connected.close()
    }

    // MARK: - 存活探测

    /// 主动探测底层 SSH 传输是否存活（看门狗在系统唤醒 / 网络恢复后调用）。
    ///
    /// 用 SFTP 协议自身的 REALPATH（"."）当探测包 —— 走既有 SFTP channel、
    /// 不依赖 exec（SFTP-only 受限账户也安全）、对端必须应答：
    /// - 任何应答（含 SFTP 状态错误）都证明传输活着；
    /// - 超时 / 传输层错误 → 强制关闭底层连接（本地操作、立即完成），让
    ///   后续操作立刻拿到「通道已关」错误而非无限挂死，由
    ///   `FileBrowserModel.refresh` 的自动重连路径接管。
    func verifyConnectionAlive() async -> Bool {
        await withTaskGroup(of: Bool?.self) { group in
            group.addTask { await self.probeRoundTrip() }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return nil   // nil = 超时
            }
            let first = await group.next() ?? nil
            if first != true {
                // 判死：关掉底层通道。这同时解除可能挂死的探测子任务
                // （REALPATH 拿到「通道已关」错误后返回），TaskGroup 才能收尾。
                // 共享连接上的终端也会收到断开、各自重连。
                await connected.closeTransport()
            }
            group.cancelAll()
            return first == true
        }
    }

    /// 一次探测往返。应用层错误（SFTP 状态码等）= 对端在应答 = 活；
    /// 只有传输层错误才判死。
    private func probeRoundTrip() async -> Bool {
        do {
            _ = try await sftp.realPath(".")
            return true
        } catch {
            return !SSHTransportFailure.isTransportFailure(error)
        }
    }
}
