import Darwin
import Foundation

/// 读代码用的那一组：按行读、搜内容、找文件、目录树、占用。都在被控端做完、只回结果，
/// 链路窄的时候不用把文件拉回来再搜。
nonisolated extension RemoteFileService {
    /// 一次搜索最多跑多久。到点就把已有的结果回去，标上「截断」。
    static let searchSeconds: TimeInterval = 20

    /// 不看 `.gitignore`（不在 git 仓库里、或没装 git）时默认跳过的目录：版本库内部和常见的依赖、构建产物。
    static let skippedDirectories: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", ".build", "build", "DerivedData", "Pods", "__pycache__", ".venv",
        "venv", ".gradle", ".next", "dist", "target", ".idea", ".cache",
    ]

    // MARK: - 遍历

    /// 按名字顺序、先序遍历一棵目录树。根是文件时只访问它自己。符号链接不跟进去。
    nonisolated struct Walker {
        struct Item {
            /// 相对根的路径；根是文件时就是文件名。
            let relativePath: String
            let name: String
            let absolutePath: String
            let info: Darwin.stat
            let depth: Int

            var isDirectory: Bool { info.st_mode & S_IFMT == S_IFDIR }
            var isRegularFile: Bool { info.st_mode & S_IFMT == S_IFREG }
        }

        enum Step {
            case next
            /// 不进这个目录。
            case skipChildren
            case stop
        }

        let root: String
        let includeHidden: Bool
        let respectIgnore: Bool
        /// 根下面第一层是 1。nil = 不限。
        let maxDepth: Int?
        var deadline: Date?
        private(set) var hitDeadline = false
        private var visited = 0
        private var stopped = false

        init(root: String, includeHidden: Bool, respectIgnore: Bool, maxDepth: Int?, deadline: Date? = nil) {
            self.root = root
            self.includeHidden = includeHidden
            self.respectIgnore = respectIgnore
            self.maxDepth = maxDepth
            self.deadline = deadline
        }

        mutating func run(_ visit: (Item) throws -> Step) throws {
            var info = Darwin.stat()
            guard stat(root, &info) == 0 else { throw RemoteFileService.posixError(root) }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                let name = (root as NSString).lastPathComponent
                _ = try visit(Item(relativePath: name, name: name, absolutePath: root, info: info, depth: 0))
                return
            }
            try descend(root, relative: "", depth: 1, visit)
        }

        private mutating func descend(_ directory: String, relative: String, depth: Int,
                                      _ visit: (Item) throws -> Step) throws {
            // 读不了的子目录跳过：一棵树里有一个没权限的目录不该让整次搜索失败。
            guard let names = try? RemoteFileService.directoryNames(directory) else { return }
            for name in names.sorted() {
                if stopped { return }
                if !includeHidden, name.hasPrefix(".") { continue }
                visited += 1
                if visited % 256 == 0, let deadline, Date() > deadline {
                    hitDeadline = true
                    stopped = true
                    return
                }
                let path = directory + "/" + name
                var info = Darwin.stat()
                guard lstat(path, &info) == 0 else { continue }
                let isDirectory = info.st_mode & S_IFMT == S_IFDIR
                if isDirectory, respectIgnore, RemoteFileService.skippedDirectories.contains(name) { continue }
                let relativePath = relative.isEmpty ? name : relative + "/" + name
                switch try visit(Item(relativePath: relativePath, name: name, absolutePath: path, info: info, depth: depth)) {
                case .stop:
                    stopped = true
                    return
                case .skipChildren:
                    continue
                case .next:
                    if isDirectory, maxDepth.map({ depth < $0 }) ?? true {
                        try descend(path, relative: relativePath, depth: depth + 1, visit)
                    }
                }
            }
        }
    }

    /// 根目录在 git 仓库里、机器上又有 git 时，按 git 的口径列文件（已跟踪的加上没被忽略的新文件），
    /// `.gitignore` 才算得准。不在仓库里或没有 git 回 nil，调用方退回按名字跳过的遍历。
    static func gitFiles(root: String) -> [String]? {
        guard let git = gitExecutable() else { return nil }
        guard let result = try? spawn(executable: git, arguments: ["git", "-C", root, "ls-files", "-z", "-co",
                                                                    "--exclude-standard"],
                                      directory: nil, idleSeconds: 10, maxDuration: 15, maxBytes: 64 * 1024 * 1024),
              result.result.exitCode == 0, !result.result.truncated else { return nil }
        return result.output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    /// 去哪里找 git。不碰 `/usr/bin/git`：没装命令行工具的 Mac 上它是个垫片，一跑就弹「安装开发者工具」的框。
    /// 命令行在 Provider 的 Mac 上列文件（`ControlProviderFiles`）用同一张表。
    static let gitCandidates = ["/Library/Developer/CommandLineTools/usr/bin/git",
                                "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
                                "/opt/homebrew/bin/git", "/usr/local/bin/git"]

    private static func gitExecutable() -> String? {
        gitCandidates.first { access($0, X_OK) == 0 }
    }

    /// 挨个给出根下面的普通文件（相对路径、绝对路径、属性）。`visit` 回 false 就停。回是否撞了时限。
    private static func eachFile(root: String, request: RemoteFileRequest, deadline: Date,
                                 _ visit: (Walker.Item) throws -> Bool) throws -> Bool {
        let respectIgnore = !request.has(RemoteFileOption.noIgnore)
        var rootInfo = Darwin.stat()
        guard stat(root, &rootInfo) == 0 else { throw posixError(root) }
        if respectIgnore, request.depth == nil, !request.has(RemoteFileOption.noGit),
           rootInfo.st_mode & S_IFMT == S_IFDIR, let files = gitFiles(root: root) {
            for (index, relative) in files.enumerated() {
                if index % 256 == 255, Date() > deadline { return true }
                let path = root + "/" + relative
                var info = Darwin.stat()
                // 索引里有、磁盘上已经删了的不算。
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
                let item = Walker.Item(relativePath: relative, name: (relative as NSString).lastPathComponent,
                                       absolutePath: path, info: info, depth: relative.split(separator: "/").count)
                if try !visit(item) { return false }
            }
            return false
        }
        var walker = Walker(root: root, includeHidden: request.has(RemoteFileOption.hidden), respectIgnore: respectIgnore,
                            maxDepth: request.depth, deadline: deadline)
        try walker.run { item in
            guard item.isRegularFile else { return .next }
            return try visit(item) ? .next : .stop
        }
        return walker.hitDeadline
    }

    /// 文件名过不过 `include` / `exclude`。通配符里带 `/` 的按相对路径比，不带的按文件名比。
    static func passesFilters(_ item: Walker.Item, include: [String]?, exclude: [String]?) -> Bool {
        func matches(_ pattern: String) -> Bool {
            fnmatch(pattern, pattern.contains("/") ? item.relativePath : item.name, 0) == 0
        }
        if let exclude, exclude.contains(where: matches) { return false }
        if let include, !include.isEmpty { return include.contains(where: matches) }
        return true
    }

    // MARK: - 按行读

    static func readText(_ request: RemoteFileRequest, reply: inout RemoteFileReply, output: inout Data) throws {
        let path = try resolve(request.path)
        let data = try loadText(path)
        reply.sha256 = try sha256(of: path)
        guard let slice = textSlice(data, request: request, reply: &reply) else { return }
        output = slice
        reply.path = path
    }

    /// 按行取一段（`startLine` / `endLine` / `tailLines`，正文不超过 `maxBytes`）：填 `totalLines` / `size` / `count` /
    /// `truncated`。没有可回的行时回 nil（`count` 为 0）。纯函数：Provider 目标的文件经 SFTP 读回来后也用它。
    static func textSlice(_ data: Data, request: RemoteFileRequest, reply: inout RemoteFileReply) -> Data? {
        var starts: [Int] = [0]
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for (index, byte) in raw.enumerated() where byte == 0x0A { starts.append(index + 1) }
        }
        // 最后一行以换行结尾时，换行后面没有新的一行。
        if starts.last == data.count, starts.count > 1 { starts.removeLast() }
        let total = data.isEmpty ? 0 : starts.count
        var first = max(1, request.startLine ?? 1)
        var last = min(total, request.endLine ?? total)
        if let tail = request.tailLines {
            first = max(1, total - max(0, tail) + 1)
            last = total
        }
        reply.totalLines = total
        reply.size = Int64(data.count)
        guard total > 0, first <= last else {
            reply.count = 0
            return nil
        }
        let limit = min(max(1, request.maxBytes ?? 256 * 1024), RemoteFileLimits.maxChunkBytes)
        func end(ofLine line: Int) -> Int { line < starts.count ? starts[line] : data.count }
        var lastKept = last
        while lastKept > first, end(ofLine: lastKept) - starts[first - 1] > limit { lastKept -= 1 }
        var slice = data.subdata(in: starts[first - 1]..<end(ofLine: lastKept))
        // 单独一行就超过上限：按字节截断。
        if slice.count > limit { slice = slice.prefix(limit) }
        reply.count = lastKept - first + 1
        reply.truncated = lastKept < last || slice.count == limit && end(ofLine: lastKept) - starts[first - 1] > limit
        return slice
    }

    /// 读一份文本文件。太大的、看起来是二进制的不读。
    static func loadText(_ path: String) throws -> Data {
        let size = try fileSize(path)
        var info = Darwin.stat()
        if stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { throw posixError(path, EISDIR) }
        try requireTextSize(size, path: path)
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
        } catch {
            throw foundationError(path, error)
        }
        try requireText(data, path: path)
        return data
    }

    /// 按行读 / 改文件肯处理的大小（`RemoteFileLimits.maxTextFileBytes`）。
    static func requireTextSize(_ size: Int64, path: String) throws {
        guard size <= Int64(RemoteFileLimits.maxTextFileBytes) else {
            throw RemoteFileError(.tooLarge, String(localized: "\(path) 有 \(Int(size)) 字节，按行读最多 \(RemoteFileLimits.maxTextFileBytes) 字节；用 tail / head 之外的 read 分段读，或者下载下来"))
        }
    }

    /// 开头 8 KiB 里有 0 字节的当二进制文件，不按行读。
    static func requireText(_ data: Data, path: String) throws {
        guard !data.prefix(8192).contains(0) else {
            throw RemoteFileError(.invalid, String(localized: "\(path) 看起来是二进制文件，不能按行读"))
        }
    }

    // MARK: - 搜内容

    static func grep(_ request: RemoteFileRequest, reply: inout RemoteFileReply) throws {
        let root = try resolve(request.path ?? "~")
        let query = try grepQuery(request)
        var matches: [RemoteFileMatch] = []
        var searched = 0
        var truncated = false
        let hitDeadline = try eachFile(root: root, request: request, deadline: Date().addingTimeInterval(searchSeconds)) { item in
            guard passesFilters(item, include: request.include, exclude: request.exclude),
                  item.info.st_size <= Int64(RemoteFileLimits.maxGrepFileBytes),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: item.absolutePath), options: .mappedIfSafe),
                  isSearchableText(data) else { return true }
            searched += 1
            guard grep(data, path: item.relativePath, query: query, into: &matches) else {
                truncated = true
                return false
            }
            return true
        }
        reply.path = root
        reply.matches = matches
        reply.count = searched
        reply.truncated = truncated || hitDeadline
    }

    /// 一次搜索的正则与上限。配对过的 Mac 与命令行里的 Provider 目标（`ControlProviderFiles`，文件读回本端再匹配）共用，
    /// 同一个模式在两边的结果一样。
    nonisolated struct GrepQuery {
        let regex: NSRegularExpression
        /// 字面量且区分大小写时先在字节上找，没有就不必解码、分行。
        let needle: Data?
        let limit: Int
        let context: Int
    }

    static func grepQuery(_ request: RemoteFileRequest) throws -> GrepQuery {
        guard let pattern = request.pattern, !pattern.isEmpty else { throw RemoteFileError(.invalid, String(localized: "缺少要搜的内容")) }
        let fixed = request.has(RemoteFileOption.fixed)
        let ignoreCase = request.has(RemoteFileOption.ignoreCase)
        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(pattern: fixed ? NSRegularExpression.escapedPattern(for: pattern) : pattern,
                                            options: ignoreCase ? [.caseInsensitive] : [])
        } catch {
            throw RemoteFileError(.invalid, String(localized: "正则写得不对：\(error.localizedDescription)"))
        }
        return GrepQuery(regex: regex, needle: fixed && !ignoreCase ? Data(pattern.utf8) : nil,
                         limit: min(max(1, request.limit ?? 200), 2000), context: min(max(0, request.context ?? 0), 10))
    }

    /// 开头 8 KiB 里没有 0 字节：当文本搜。
    static func isSearchableText(_ data: Data) -> Bool {
        !data.prefix(8192).contains(0)
    }

    /// 在一个文件里找，命中的追加进 `matches`。够了 `limit` 条回 false（别再找了）。
    static func grep(_ data: Data, path: String, query: GrepQuery, into matches: inout [RemoteFileMatch]) -> Bool {
        if let needle = query.needle, data.range(of: needle) == nil { return true }
        let regex = query.regex
        let text = String(decoding: data, as: UTF8.self)
        guard regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil else { return true }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        // 以换行结尾的文件，最后那段空的不是一行（不然上下文里会多出一行空的）。
        if lines.last?.isEmpty == true { lines.removeLast() }
        for (index, line) in lines.enumerated() {
            let string = String(line)
            guard regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)) != nil else { continue }
            var match = RemoteFileMatch(path: path, line: index + 1, text: clipped(string))
            if query.context > 0 {
                match.before = lines[max(0, index - query.context)..<index].map { clipped(String($0)) }
                match.after = lines[min(lines.count, index + 1)..<min(lines.count, index + 1 + query.context)]
                    .map { clipped(String($0)) }
            }
            matches.append(match)
            if matches.count >= query.limit { return false }
        }
        return true
    }

    /// 压缩过的单行文件一行就有几 MB，回去没有意义。
    static func clipped(_ line: String) -> String {
        line.count > 500 ? String(line.prefix(500)) + "…" : line
    }

    // MARK: - 找文件

    static func find(_ request: RemoteFileRequest, reply: inout RemoteFileReply) throws {
        let root = try resolve(request.path ?? "~")
        let limit = min(max(1, request.limit ?? 500), 5000)
        let wantsFiles = request.has(RemoteFileOption.files)
        let wantsDirectories = request.has(RemoteFileOption.directories)
        let wantsHash = request.has(RemoteFileOption.hash)
        let caseFlag = request.has(RemoteFileOption.ignoreCase) ? FNM_CASEFOLD : 0
        let newerThan = request.seconds.map { Date().timeIntervalSince1970 - $0 }
        var entries: [RemoteFileEntry] = []
        var names = OwnerNames()
        var truncated = false

        func consider(_ item: Walker.Item) -> Bool {
            if let pattern = request.pattern, !pattern.isEmpty,
               fnmatch(pattern, pattern.contains("/") ? item.relativePath : item.name, caseFlag) != 0 { return true }
            guard passesFilters(item, include: request.include, exclude: request.exclude) else { return true }
            if let newerThan, Double(item.info.st_mtimespec.tv_sec) < newerThan { return true }
            var found = entry(name: item.name, item.info, names: &names)
            found.path = item.relativePath
            if wantsHash, item.isRegularFile { found.sha256 = try? sha256(of: item.absolutePath) }
            entries.append(found)
            if entries.count >= limit {
                truncated = true
                return false
            }
            return true
        }

        let deadline = Date().addingTimeInterval(searchSeconds)
        let hitDeadline: Bool
        if wantsFiles, !wantsDirectories {
            hitDeadline = try eachFile(root: root, request: request, deadline: deadline, consider)
        } else {
            var walker = Walker(root: root, includeHidden: request.has(RemoteFileOption.hidden),
                                respectIgnore: !request.has(RemoteFileOption.noIgnore), maxDepth: request.depth,
                                deadline: deadline)
            try walker.run { item in
                if wantsDirectories, !wantsFiles, !item.isDirectory { return .next }
                return consider(item) ? .next : .stop
            }
            hitDeadline = walker.hitDeadline
        }
        reply.path = root
        reply.entries = entries
        reply.truncated = truncated || hitDeadline
    }

    // MARK: - 目录树

    static func tree(_ request: RemoteFileRequest, reply: inout RemoteFileReply, output: inout Data) throws {
        let root = try resolve(request.path ?? "~")
        var info = Darwin.stat()
        guard stat(root, &info) == 0 else { throw posixError(root) }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw posixError(root, ENOTDIR) }
        let maxDepth = min(max(1, request.depth ?? 3), 12)
        let limit = min(max(1, request.limit ?? 400), 5000)
        let includeHidden = request.has(RemoteFileOption.hidden)
        let respectIgnore = !request.has(RemoteFileOption.noIgnore)
        var lines = [root + "/"]
        var listed = 0
        var truncated = false

        func descend(_ directory: String, prefix: String, depth: Int) {
            guard let all = try? directoryNames(directory) else { return }
            let names = all.filter { includeHidden || !$0.hasPrefix(".") }.sorted()
            for (index, name) in names.enumerated() {
                if truncated { return }
                if listed >= limit {
                    truncated = true
                    lines.append(prefix + "└── …")
                    return
                }
                let path = directory + "/" + name
                var item = Darwin.stat()
                guard lstat(path, &item) == 0 else { continue }
                let isDirectory = item.st_mode & S_IFMT == S_IFDIR
                let isLast = index == names.count - 1
                var label = name
                if isDirectory { label += "/" }
                if item.st_mode & S_IFMT == S_IFLNK, let target = linkTarget(path) { label += " -> " + target }
                lines.append(prefix + (isLast ? "└── " : "├── ") + label)
                listed += 1
                guard isDirectory else { continue }
                // 被跳过的目录列出名字、不展开。
                if respectIgnore, skippedDirectories.contains(name) { continue }
                if depth < maxDepth { descend(path, prefix: prefix + (isLast ? "    " : "│   "), depth: depth + 1) }
            }
        }
        descend(root, prefix: "", depth: 1)
        output = Data(lines.joined(separator: "\n").utf8)
        reply.path = root
        reply.count = listed
        reply.truncated = truncated
    }

    // MARK: - 占用

    static func diskUsage(_ request: RemoteFileRequest, reply: inout RemoteFileReply) throws {
        let root = try resolve(request.path ?? "~")
        var bytes: Int64 = 0
        var files = 0
        var directories = 0
        var walker = Walker(root: root, includeHidden: true, respectIgnore: false, maxDepth: nil,
                            deadline: Date().addingTimeInterval(searchSeconds))
        try walker.run { item in
            if item.isDirectory {
                directories += 1
            } else {
                files += 1
                bytes += Int64(item.info.st_size)
            }
            return .next
        }
        reply.path = root
        reply.bytes = bytes
        reply.files = files
        reply.directories = directories
        reply.truncated = walker.hitDeadline
    }

    // MARK: - 工作区整树清单与小文件批包原子同步

    /// 热镜像默认跳过的构建缓存与临时目录（绝不跨机互刷编译垃圾或嵌套 worktree）。
    static let workspaceSyncSkipped: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", ".build", "build", "DerivedData", "Index.noindex",
        "Pods", "__pycache__", ".venv", "venv", ".gradle", ".next", "dist", "target", ".cache",
        ".uterm", ".uterm-sync",
    ]

    static func treeManifest(_ request: RemoteFileRequest, reply: inout RemoteFileReply, output: inout Data) throws {
        let root = try resolve(request.path ?? "~")
        var rootStat = Darwin.stat()
        guard stat(root, &rootStat) == 0 else { throw posixError(root) }
        guard rootStat.st_mode & S_IFMT == S_IFDIR else { throw posixError(root, ENOTDIR) }

        let limit = min(max(1, request.limit ?? 200_000), 250_000)
        let includeGit = request.has(RemoteFileOption.includeGit)
        let respectIgnore = !request.has(RemoteFileOption.noIgnore)
        let wantsHash = request.has(RemoteFileOption.hash)
        let deadline = Date().addingTimeInterval(30)
        let encoder = JSONEncoder()
        var buffer = Data(capacity: 64 * 1024)
        var count = 0
        var truncated = false
        var visited = 0
        // 读不了的子目录要报回去：客户端拿清单做三向对账，漏列的文件会被当成「对端删了」。
        var unreadable: [String] = []

        func shouldSkipDir(name: String, relPath: String) -> Bool {
            if relPath == ".claude/worktrees" { return true }
            if !includeGit && name == ".git" { return true }
            if respectIgnore && workspaceSyncSkipped.contains(name) { return true }
            if let exclude = request.exclude {
                for pat in exclude where fnmatch(pat, pat.contains("/") ? relPath : name, 0) == 0 {
                    return true
                }
            }
            return false
        }

        func walk(_ dir: String, relPrefix: String) throws {
            if truncated { return }
            let names: [String]
            do {
                names = try directoryNames(dir)
            } catch {
                if relPrefix.isEmpty { throw error }
                unreadable.append(relPrefix)
                return
            }
            for name in names.sorted() {
                if truncated { return }
                if name.hasPrefix(".uterm-") { continue }
                visited += 1
                if visited % 512 == 0 && Date() > deadline {
                    truncated = true
                    return
                }
                let full = dir + "/" + name
                let rel = relPrefix.isEmpty ? name : relPrefix + "/" + name
                var st = Darwin.stat()
                guard lstat(full, &st) == 0 else { continue }
                if let exclude = request.exclude,
                   exclude.contains(where: { fnmatch($0, $0.contains("/") ? rel : name, 0) == 0 }) {
                    continue
                }
                let fmt = st.st_mode & S_IFMT
                let mtimeNanos = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
                let perms = UInt32(st.st_mode & 0o7777)
                if fmt == S_IFDIR {
                    if shouldSkipDir(name: name, relPath: rel) { continue }
                    let rec = RemoteFileManifestItem(p: rel, k: "d", s: 0, t: mtimeNanos, m: perms, l: nil, h: nil)
                    if let line = try? encoder.encode(rec) {
                        buffer.append(line)
                        buffer.append(0x0A)
                        count += 1
                    }
                    if count >= limit { truncated = true; return }
                    try walk(full, relPrefix: rel)
                } else if fmt == S_IFLNK {
                    let rec = RemoteFileManifestItem(p: rel, k: "l", s: Int64(st.st_size), t: mtimeNanos,
                                                     m: perms, l: linkTarget(full), h: nil)
                    if let line = try? encoder.encode(rec) {
                        buffer.append(line)
                        buffer.append(0x0A)
                        count += 1
                    }
                    if count >= limit { truncated = true; return }
                } else if fmt == S_IFREG {
                    let digest = wantsHash ? (try? sha256(of: full)) : nil
                    let rec = RemoteFileManifestItem(p: rel, k: "f", s: Int64(st.st_size), t: mtimeNanos,
                                                     m: perms, l: nil, h: digest)
                    if let line = try? encoder.encode(rec) {
                        buffer.append(line)
                        buffer.append(0x0A)
                        count += 1
                    }
                    if count >= limit { truncated = true; return }
                }
            }
        }

        try walk(root, relPrefix: "")
        output = buffer
        reply.path = root
        reply.count = count
        reply.truncated = truncated
        reply.unreadable = unreadable
    }

    static func batchApply(_ request: RemoteFileRequest, body: Data, reply: inout RemoteFileReply) throws {
        guard body.count <= RemoteFileLimits.maxBatchBytes * 4 else {
            throw RemoteFileError(.tooLarge, String(localized: "一次批量写入的数据太大"))
        }
        let rawRoot = try resolve(request.path)
        if request.has(RemoteFileOption.parents) {
            try makeDirectory(rawRoot, parents: true, mode: 0o755)
        }
        let canonicalRoot = try realPath(rawRoot)
        let items = try RemoteFileBatchCodec.decode(body)
        let confinesLinks = request.has(RemoteFileOption.confinedLinks)

        for item in items {
            let target = try validatedBatchSubpath(root: canonicalRoot, relative: item.relativePath)
            switch item.kind {
            case .mkdir:
                try makeDirectory(target, parents: true, mode: item.mode == 0 ? 0o755 : item.mode)
                applyMtimeNanos(path: target, nanos: item.mtimeNanos, followSymlinks: false)

            case .writeFile:
                let parent = (target as NSString).deletingLastPathComponent
                if parent != canonicalRoot {
                    try makeDirectory(parent, parents: true, mode: 0o755)
                }
                let perms = item.mode == 0 ? 0o644 : (item.mode & 0o7777)
                let tmp = target + ".uterm-b-\(UUID().uuidString.prefix(8))"
                let fd = Darwin.open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(perms))
                guard fd >= 0 else { throw posixError(target) }
                do {
                    try writeBytes(fd, item.payload, offset: 0, path: target)
                    _ = Darwin.fchmod(fd, mode_t(perms))
                    if item.mtimeNanos > 0 {
                        let ts = timespec(tv_sec: time_t(item.mtimeNanos / 1_000_000_000),
                                          tv_nsec: Int(item.mtimeNanos % 1_000_000_000))
                        _ = [ts, ts].withUnsafeBufferPointer { buf in
                            Darwin.futimens(fd, buf.baseAddress)
                        }
                    }
                    Darwin.close(fd)
                } catch {
                    Darwin.close(fd)
                    Darwin.unlink(tmp)
                    throw error
                }
                var existing = Darwin.stat()
                if Darwin.lstat(target, &existing) == 0, (existing.st_mode & S_IFMT) == S_IFDIR {
                    Darwin.unlink(tmp)
                    throw posixError(target, EISDIR)
                }
                guard Darwin.rename(tmp, target) == 0 else {
                    let err = posixError(target)
                    Darwin.unlink(tmp)
                    throw err
                }

            case .symlink:
                guard let linkDest = String(data: item.payload, encoding: .utf8), !linkDest.isEmpty else {
                    throw RemoteFileError(.invalid, String(localized: "缺少链接的指向"))
                }
                if confinesLinks {
                    try requireBatchLinkInside(root: canonicalRoot, link: target, destination: linkDest)
                }
                let parent = (target as NSString).deletingLastPathComponent
                if parent != canonicalRoot {
                    try makeDirectory(parent, parents: true, mode: 0o755)
                }
                var existing = Darwin.stat()
                if Darwin.lstat(target, &existing) == 0 {
                    if (existing.st_mode & S_IFMT) == S_IFDIR {
                        // 只换空目录：目录里可能有没同步的内容（构建产物、嵌套仓库），不能连带删掉。
                        guard Darwin.rmdir(target) == 0 else { throw posixError(target) }
                    } else {
                        Darwin.unlink(target)
                    }
                }
                guard Darwin.symlink(linkDest, target) == 0 else { throw posixError(target) }
                applyMtimeNanos(path: target, nanos: item.mtimeNanos, followSymlinks: false)

            case .remove:
                var existing = Darwin.stat()
                if Darwin.lstat(target, &existing) == 0 {
                    try Self.remove(target, recursive: true)
                }

            case .rmdir:
                var existing = Darwin.stat()
                guard Darwin.lstat(target, &existing) == 0 else { break }
                if (existing.st_mode & S_IFMT) == S_IFDIR {
                    // 非空（ENOTEMPTY / EEXIST）就留着：里面是没参与同步的东西。
                    if Darwin.rmdir(target) != 0, errno != ENOTEMPTY, errno != EEXIST {
                        throw posixError(target)
                    }
                } else if Darwin.unlink(target) != 0, errno != ENOENT {
                    throw posixError(target)
                }
            }
        }
        reply.path = canonicalRoot
        reply.count = items.count
    }

    private static func validatedBatchSubpath(root: String, relative: String) throws -> String {
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.utf8.contains(0) else {
            throw RemoteFileError(.invalid, String(localized: "批量写入里的路径不安全：\(relative)"))
        }
        let segments = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else {
            throw RemoteFileError(.invalid, String(localized: "批量写入里的路径不安全：\(relative)"))
        }
        var current = root
        for (idx, segSub) in segments.enumerated() {
            let seg = String(segSub)
            if seg.isEmpty || seg == "." || seg == ".." {
                throw RemoteFileError(.permissionDenied, String(localized: "批量写入里的路径不安全：\(relative)"))
            }
            current = current == "/" ? "/" + seg : current + "/" + seg
            // 中间父目录若已存在，严禁穿过符号链接逃出 root
            if idx < segments.count - 1 {
                var st = Darwin.stat()
                if Darwin.lstat(current, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
                    throw RemoteFileError(.permissionDenied, String(localized: "批量写入里的路径不安全：\(relative)"))
                }
            }
        }
        return current
    }

    /// 共享文件夹里批量建的符号链接：指向（相对链接所在目录解析）必须落在批量写入的根目录里面，
    /// 与单条 `symlink` 在 `confine` 里的规则一致（不然被控的那台 Mac 能在共享文件夹里种一个指到外面的链接）。
    private static func requireBatchLinkInside(root: String, link: String, destination: String) throws {
        guard !destination.hasPrefix("~") else {
            throw RemoteFileError(.permissionDenied, String(localized: "共享文件夹里的符号链接不能用 ~ 开头的指向"))
        }
        let joined = destination.hasPrefix("/")
            ? destination
            : (link as NSString).deletingLastPathComponent + "/" + destination
        // 逐段解析：已存在的部分按真实路径（跟着已有的符号链接走），不存在的部分按字面拼上。
        var resolved: [String] = []
        for part in joined.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            switch part {
            case ".":
                continue
            case "..":
                if !resolved.isEmpty { resolved.removeLast() }
            default:
                resolved.append(part)
                let current = "/" + resolved.joined(separator: "/")
                if let real = try? realPath(current) {
                    resolved = real.split(separator: "/").map(String.init)
                }
            }
        }
        let resolvedPath = "/" + resolved.joined(separator: "/")
        guard resolvedPath == root || resolvedPath.hasPrefix(root + "/") else {
            throw RemoteFileError(.permissionDenied,
                                  String(localized: "符号链接只能指向同一个共享文件夹里面：\(destination) 指到了外面"))
        }
    }

    private static func applyMtimeNanos(path: String, nanos: Int64, followSymlinks: Bool) {
        guard nanos > 0 else { return }
        let ts = timespec(tv_sec: time_t(nanos / 1_000_000_000), tv_nsec: Int(nanos % 1_000_000_000))
        let flags: Int32 = followSymlinks ? 0 : AT_SYMLINK_NOFOLLOW
        _ = [ts, ts].withUnsafeBufferPointer { buf in
            Darwin.utimensat(AT_FDCWD, path, buf.baseAddress, flags)
        }
    }
}
