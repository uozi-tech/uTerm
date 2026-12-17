import Darwin
import Foundation
import USSHKit

/// `ControlProviderFiles` 的遍历与搜索：在本端遍历对方的目录（同 `RemoteFileService.Walker` 的口径），在 git 仓库里按
/// `.gitignore` 列文件（`eachFile`，同 `RemoteFileService.eachFile`）；搜内容把候选文件经 SFTP 读回本端，用
/// `RemoteFileService.grep` 同一份匹配代码，同一个模式在配对过的 Mac 与 Provider 目标上结果一样。
extension ControlProviderFiles.Operation {

    // MARK: - 遍历

    /// 遍历到的一项。
    nonisolated struct WalkItem: Sendable {
        let relativePath: String
        let name: String
        let absolutePath: String
        let mode: UInt32
        let size: Int64
        let mtime: Double
        let depth: Int

        /// 交给 `RemoteFileService.passesFilters`（只看名字与相对路径）。
        var serviceItem: RemoteFileService.Walker.Item {
            var info = Darwin.stat()
            info.st_mode = mode_t(truncatingIfNeeded: mode)
            info.st_size = off_t(size)
            info.st_mtimespec.tv_sec = Int(mtime)
            return .init(relativePath: relativePath, name: name, absolutePath: absolutePath, info: info, depth: depth)
        }
    }

    /// 同 `RemoteFileService.Walker`：按名字顺序先序遍历，根是文件时只访问它自己；符号链接不跟进去；读不了的目录跳过。
    /// 回是否撞了时限。
    func walk(root: String, includeHidden: Bool, respectIgnore: Bool, maxDepth: Int?, deadline: Date?,
              _ visit: (WalkItem) async throws -> RemoteFileService.Walker.Step) async throws -> Bool {
        let info = try await sftp.stat(root)
        let rootMode = info.permissions ?? 0
        guard Self.isDirectory(rootMode) else {
            let name = (root as NSString).lastPathComponent
            _ = try await visit(WalkItem(relativePath: name, name: name, absolutePath: root, mode: rootMode,
                                         size: info.size, mtime: info.mtime.timeIntervalSince1970, depth: 0))
            return false
        }
        var visited = 0
        var stopped = false
        var hitDeadline = false

        func descend(_ directory: String, relative: String, depth: Int) async throws {
            guard let listed = try? await sftp.list(path: directory) else { return }
            for item in listed.sorted(by: { $0.name < $1.name }) {
                if stopped { return }
                if !includeHidden, item.name.hasPrefix(".") { continue }
                visited += 1
                if visited % 256 == 0 {
                    IOActivity.touch()
                    if let deadline, Date() > deadline {
                        hitDeadline = true
                        stopped = true
                        return
                    }
                }
                if item.isDirectory, respectIgnore, RemoteFileService.skippedDirectories.contains(item.name) { continue }
                let path = directory + "/" + item.name
                let relativePath = relative.isEmpty ? item.name : relative + "/" + item.name
                let walked = WalkItem(relativePath: relativePath, name: item.name, absolutePath: path,
                                      mode: item.permissions ?? 0, size: Int64(clamping: item.size ?? 0),
                                      mtime: item.modifiedAt?.timeIntervalSince1970 ?? 0, depth: depth)
                switch try await visit(walked) {
                case .stop:
                    stopped = true
                    return
                case .skipChildren:
                    continue
                case .next:
                    if item.isDirectory, maxDepth.map({ depth < $0 }) ?? true {
                        try await descend(path, relative: relativePath, depth: depth + 1)
                    }
                }
            }
        }
        try await descend(root, relative: "", depth: 1)
        return hitDeadline
    }

    private func searchDeadline() -> Date { Date().addingTimeInterval(ControlProviderFiles.searchSeconds) }

    func find() async throws {
        let root = try await resolve(request.path ?? "~")
        let limit = min(max(1, request.limit ?? 500), 5000)
        let wantsFiles = request.has(RemoteFileOption.files)
        let wantsDirectories = request.has(RemoteFileOption.directories)
        let wantsHash = request.has(RemoteFileOption.hash)
        let caseFlag = request.has(RemoteFileOption.ignoreCase) ? FNM_CASEFOLD : 0
        let newerThan = request.seconds.map { Date().timeIntervalSince1970 - $0 }
        var entries: [RemoteFileEntry] = []
        var truncated = false
        func consider(_ item: WalkItem) async -> Bool {
            if let pattern = request.pattern, !pattern.isEmpty,
               fnmatch(pattern, pattern.contains("/") ? item.relativePath : item.name, caseFlag) != 0 { return true }
            guard RemoteFileService.passesFilters(item.serviceItem, include: request.include,
                                                  exclude: request.exclude) else { return true }
            if let newerThan, item.mtime < newerThan.rounded(.down) { return true }
            var found = RemoteFileEntry(name: item.name, path: item.relativePath, isDirectory: Self.isDirectory(item.mode),
                                        size: item.size, mtime: item.mtime, mode: item.mode, uid: 0, gid: 0,
                                        owner: nil, group: nil, linkTarget: nil, sha256: nil)
            if wantsHash, Self.isRegular(item.mode) { found.sha256 = try? await hash(item.absolutePath).digest }
            entries.append(found)
            if entries.count >= limit {
                truncated = true
                return false
            }
            return true
        }
        let hitDeadline: Bool
        if wantsFiles, !wantsDirectories {
            // 只要文件：和配对过的 Mac 一样走 `eachFile`（在 git 仓库里按 `.gitignore`）。
            hitDeadline = try await eachFile(root: root, deadline: searchDeadline()) { await consider($0) }
        } else {
            hitDeadline = try await walk(root: root, includeHidden: request.has(RemoteFileOption.hidden),
                                         respectIgnore: !request.has(RemoteFileOption.noIgnore), maxDepth: request.depth,
                                         deadline: searchDeadline()) { item in
                if wantsDirectories, !wantsFiles, !Self.isDirectory(item.mode) { return .next }
                return await consider(item) ? .next : .stop
            }
        }
        reply.path = root
        reply.entries = entries
        reply.truncated = truncated || hitDeadline
    }

    func tree() async throws {
        let root = try await resolve(request.path ?? "~")
        guard Self.isDirectory(try await sftp.stat(root).permissions ?? 0) else {
            throw RemoteFileError(.notDirectory, String(localized: "\(root)：路径里有一段不是目录"))
        }
        let maxDepth = min(max(1, request.depth ?? 3), 12)
        let limit = min(max(1, request.limit ?? 400), 5000)
        let includeHidden = request.has(RemoteFileOption.hidden)
        let respectIgnore = !request.has(RemoteFileOption.noIgnore)
        var lines = [root + "/"]
        var listed = 0
        var truncated = false

        func descend(_ directory: String, prefix: String, depth: Int) async {
            guard let all = try? await sftp.list(path: directory) else { return }
            let items = all.filter { includeHidden || !$0.name.hasPrefix(".") }.sorted { $0.name < $1.name }
            for (index, item) in items.enumerated() {
                if truncated { return }
                if listed >= limit {
                    truncated = true
                    lines.append(prefix + "└── …")
                    return
                }
                let isLast = index == items.count - 1
                var label = item.name
                if item.isDirectory { label += "/" }
                if item.isSymlink, let session = try? raw(),
                   let target = try? await session.sftp.readLink(session.sftpPath(directory + "/" + item.name)).string {
                    label += " -> " + target
                }
                lines.append(prefix + (isLast ? "└── " : "├── ") + label)
                listed += 1
                guard item.isDirectory else { continue }
                // 被跳过的目录列出名字、不展开。
                if respectIgnore, RemoteFileService.skippedDirectories.contains(item.name) { continue }
                if depth < maxDepth {
                    await descend(directory + "/" + item.name, prefix: prefix + (isLast ? "    " : "│   "), depth: depth + 1)
                }
            }
        }
        await descend(root, prefix: "", depth: 1)
        output = Data(lines.joined(separator: "\n").utf8)
        reply.path = root
        reply.count = listed
        reply.truncated = truncated
    }

    func diskUsage() async throws {
        let root = try await resolve(request.path ?? "~")
        var bytes: Int64 = 0
        var files = 0
        var directories = 0
        let hitDeadline = try await walk(root: root, includeHidden: true, respectIgnore: false, maxDepth: nil,
                                         deadline: searchDeadline()) { item in
            if Self.isDirectory(item.mode) {
                directories += 1
            } else {
                files += 1
                bytes += item.size
            }
            return .next
        }
        reply.path = root
        reply.bytes = bytes
        reply.files = files
        reply.directories = directories
        reply.truncated = hitDeadline
    }

    // MARK: - 列文件（按 `.gitignore`）

    /// 挨个给出根下面的普通文件，`visit` 回 false 就停；回是否撞了时限。同 `RemoteFileService.eachFile`：
    /// 按 `.gitignore`（没给 `noIgnore`）、没限深度、没给 `noGit`、根是目录、在 git 仓库里时按 git 列，否则遍历。
    func eachFile(root: String, deadline: Date, _ visit: (WalkItem) async throws -> Bool) async throws -> Bool {
        let respectIgnore = !request.has(RemoteFileOption.noIgnore)
        let rootMode = try await sftp.stat(root).permissions ?? 0
        if respectIgnore, request.depth == nil, !request.has(RemoteFileOption.noGit), Self.isDirectory(rootMode),
           let session = try? raw(), let files = await gitFiles(root: root) {
            // 属性一批批并发取（同一条文件通道上并发请求），按 git 给的顺序交出去。
            var index = 0
            while index < files.count {
                if Date() > deadline { return true }
                IOActivity.touch()
                let batch = Array(files[index..<min(files.count, index + 64)])
                index += batch.count
                let items = await withTaskGroup(of: (Int, WalkItem?).self) { group in
                    for (offset, relative) in batch.enumerated() {
                        group.addTask {
                            let path = root + "/" + relative
                            // 索引里有、磁盘上已经删了的不算；只要普通文件。
                            guard let info = try? await session.sftp.lstat(session.sftpPath(path)),
                                  Self.isRegular(info.permissions ?? 0) else { return (offset, nil) }
                            return (offset, WalkItem(relativePath: relative, name: (relative as NSString).lastPathComponent,
                                                     absolutePath: path, mode: info.permissions ?? 0,
                                                     size: Int64(clamping: info.size ?? 0),
                                                     mtime: Double(info.times?.modificationSeconds ?? 0),
                                                     depth: relative.split(separator: "/").count))
                        }
                    }
                    var ordered = [WalkItem?](repeating: nil, count: batch.count)
                    for await (offset, item) in group { ordered[offset] = item }
                    return ordered
                }
                for case let item? in items {
                    guard try await visit(item) else { return false }
                }
            }
            return false
        }
        return try await walk(root: root, includeHidden: request.has(RemoteFileOption.hidden), respectIgnore: respectIgnore,
                              maxDepth: request.depth, deadline: deadline) { item in
            guard Self.isRegular(item.mode) else { return .next }
            return try await visit(item) ? .next : .stop
        }
    }

    // MARK: - 搜内容

    /// 一次搜索最多读回这么多字节，超过就停下、标上「截断」（候选文件多时不把整棵树都搬回来）。
    static let grepTransferLimit: Int64 = 256 << 20
    /// 同时读回几个候选文件。
    static let grepParallelReads = 8

    func grep() async throws {
        let root = try await resolve(request.path ?? "~")
        let query = try RemoteFileService.grepQuery(request)
        let deadline = Date().addingTimeInterval(ControlProviderFiles.searchSeconds)
        var candidates: [WalkItem] = []
        var hitDeadline = try await eachFile(root: root, deadline: deadline) { item in
            if RemoteFileService.passesFilters(item.serviceItem, include: request.include, exclude: request.exclude),
               item.size <= Int64(RemoteFileLimits.maxGrepFileBytes) {
                candidates.append(item)
            }
            return true
        }
        var matches: [RemoteFileMatch] = []
        var searched = 0
        var truncated = false
        var transferred: Int64 = 0
        var index = 0
        search: while index < candidates.count {
            if Date() > deadline || transferred > Self.grepTransferLimit {
                hitDeadline = true
                break
            }
            let batch = Array(candidates[index..<min(candidates.count, index + Self.grepParallelReads)])
            index += batch.count
            let contents = await withTaskGroup(of: (Int, Data?).self) { group in
                for (offset, item) in batch.enumerated() {
                    group.addTask {
                        (offset, try? await self.sftp.download(remotePath: item.absolutePath,
                                                               maximumBytes: RemoteFileLimits.maxGrepFileBytes))
                    }
                }
                var ordered = [Data?](repeating: nil, count: batch.count)
                for await (offset, data) in group { ordered[offset] = data }
                return ordered
            }
            IOActivity.touch()
            for (item, data) in zip(batch, contents) {
                guard let data else { continue }
                transferred += Int64(data.count)
                guard RemoteFileService.isSearchableText(data) else { continue }
                searched += 1
                guard RemoteFileService.grep(data, path: item.relativePath, query: query, into: &matches) else {
                    truncated = true
                    break search
                }
            }
        }
        reply.path = root
        reply.matches = matches
        reply.count = searched
        reply.truncated = truncated || hitDeadline
    }
}
