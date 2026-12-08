import Darwin
import Foundation

/// 流式下载的原子落盘暂存：先把字节写进沙盒可写的替换目录，全部落盘后再换到目标路径。
///
/// 为什么不在 `destinationURL` 同目录建 `.<文件名>.part`：
/// macOS 开启 App Sandbox 时，`NSSavePanel`（Powerbox）只把读写权限授给用户选定的**那一个文件路径**，
/// 并不授权它的父目录；往同目录新建兄弟临时文件会被沙盒直接拒绝（`EPERM`）。
/// `FileManager.url(for: .itemReplacementDirectory, …, appropriateFor:)` 由系统在同卷的沙盒临时区分配独立目录，
/// 不碰目标父目录，仍可同卷原子 `replaceItemAt` / `moveItem`。某些网络盘或外置卷拿不到同卷替换目录时，
/// 退回本进程的 `temporaryDirectory`。
nonisolated struct AtomicDownloadDestination: Sendable {
    let destinationURL: URL
    let stagingDirectory: URL
    let temporaryURL: URL

    init(for destinationURL: URL,
         stagingDirectoryProvider: ((URL) throws -> URL)? = nil) throws {
        let fileManager = FileManager.default
        let directory: URL
        if let stagingDirectoryProvider {
            directory = try stagingDirectoryProvider(destinationURL)
        } else if let replacement = try? fileManager.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: destinationURL,
            create: true
        ) {
            directory = replacement
        } else {
            let fallback = fileManager.temporaryDirectory
                .appendingPathComponent("uterm-downloads", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fileManager.createDirectory(
                at: fallback,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            directory = fallback
        }
        self.destinationURL = destinationURL
        self.stagingDirectory = directory
        self.temporaryURL = directory.appendingPathComponent(
            ExternalFileStager.sanitizedFileName(destinationURL.lastPathComponent),
            isDirectory: false)
    }

    func openTemporaryFileDescriptor(mode: mode_t = 0o666) throws -> Int32 {
        let fd = Darwin.open(temporaryURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return fd
    }

    func openTemporaryFileHandle(mode: mode_t = 0o666) throws -> FileHandle {
        FileHandle(fileDescriptor: try openTemporaryFileDescriptor(mode: mode), closeOnDealloc: true)
    }

    /// 把已写完并关好句柄的临时文件安装到 `destinationURL`。
    func commit() throws {
        let fileManager = FileManager.default
        if Self.entryExists(at: destinationURL) {
            do {
                _ = try fileManager.replaceItemAt(destinationURL, withItemAt: temporaryURL)
            } catch {
                // 跨卷（如网络共享盘 / 外置卷退回到了本机临时目录）导致 `replaceItemAt` 无法在目标卷建交换项时，
                // 直接向已获授权的目标普通文件覆写字节：先不带 O_TRUNC 打开确认可写，再截断拷入，打开失败不伤原文件。
                guard Self.isRegularFile(at: destinationURL) else { throw error }
                try Self.overwriteExistingFile(at: destinationURL, from: temporaryURL)
            }
        } else {
            try fileManager.moveItem(at: temporaryURL, to: destinationURL)
        }
    }

    /// 清理本次分配的独立暂存目录（成功提交后收走空目录，失败或取消时一并清掉半截临时文件）。
    func cleanup() {
        let parent = destinationURL.deletingLastPathComponent().standardizedFileURL
        if stagingDirectory.standardizedFileURL != parent {
            try? FileManager.default.removeItem(at: stagingDirectory)
        } else {
            try? FileManager.default.removeItem(at: temporaryURL)
        }
    }

    private static func entryExists(at url: URL) -> Bool {
        var info = Darwin.stat()
        return Darwin.lstat(url.path, &info) == 0
    }

    private static func isRegularFile(at url: URL) -> Bool {
        var info = Darwin.stat()
        guard Darwin.lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    static func overwriteExistingFile(at destinationURL: URL, from sourceURL: URL) throws {
        let readFD = Darwin.open(sourceURL.path, O_RDONLY | O_CLOEXEC)
        guard readFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(readFD) }

        let writeFD = Darwin.open(destinationURL.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW)
        guard writeFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(writeFD) }

        guard Darwin.ftruncate(writeFD, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let bufferSize = 256 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { buffer.deallocate() }

        while true {
            let bytesRead = Darwin.read(readFD, buffer, bufferSize)
            if bytesRead == 0 { break }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var writtenTotal = 0
            while writtenTotal < bytesRead {
                let written = Darwin.write(writeFD, buffer.advanced(by: writtenTotal), bytesRead - writtenTotal)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                writtenTotal += written
            }
        }
        if Darwin.fsync(writeFD) != 0, errno != ENOTSUP {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
