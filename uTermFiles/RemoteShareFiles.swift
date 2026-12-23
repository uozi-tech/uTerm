import Darwin
import Foundation

// 两台 Mac 互传剪贴板 / 拖放内容时的本地读写：一份「来源」（用户刚拷贝的那几样东西）和一份「落点」（暂存目录）。
// 两个方向、两端共用：发的一方读来源，收的一方写落点。沙盒里的主程序、远控进程直接在进程内用，不经辅助程序。
//
// 路径只有「第几样东西 / 里面的相对路径」这一种写法，由 `RemoteShareEntryPath` 解析；打开时一律带
// `O_NOFOLLOW_ANY`：路上任何一段是符号链接都打不开，检查和打开之间被换成链接也没用。

nonisolated enum RemoteShareFileError: Error, Equatable, Sendable {
    /// 对端给的路径不对（越界、`..`、绝对路径、空段）。
    case badPath(String)
    case unreadable(String, Int32)
    case unwritable(String, Int32)
    case noSpace
    /// 东西太多（条目数超限）。
    case tooMany
    /// 一次选中的太多。
    case tooManySelected
    /// 对端写的比说好的多。
    case overQuota
    /// 拷贝的东西里有几样已经不在了，或读不了。
    case missing([String])
    /// 太大，不自动取（粘贴时再取）。
    case tooLargeToPrefetch
}

/// 条目在一次共享里的位置：`<第几样>` 或 `<第几样>/<相对路径>`。
nonisolated struct RemoteShareEntryPath: Equatable, Sendable {
    var index: Int
    /// 相对那一样东西的路径；空 = 那一样东西自己。
    var relative: String

    init(index: Int, relative: String = "") {
        self.index = index
        self.relative = relative
    }

    /// 对端给的写法。段里不许有空、`.`、`..`、空字符，单段不超过 255 字节。
    init(decoding raw: String) throws {
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard raw.utf8.count <= 4096, let first = parts.first, !first.isEmpty, first.utf8.count <= 7,
              first.utf8.allSatisfy({ (48...57).contains($0) }), let index = Int(first) else {
            throw RemoteShareFileError.badPath(raw)
        }
        for part in parts.dropFirst() {
            guard !part.isEmpty, part != ".", part != "..", part.utf8.count <= 255, !part.utf8.contains(0) else {
                throw RemoteShareFileError.badPath(raw)
            }
        }
        self.index = index
        relative = parts.dropFirst().joined(separator: "/")
    }

    var encoded: String { relative.isEmpty ? String(index) : "\(index)/\(relative)" }
}

nonisolated enum RemoteShareName {
    /// 对端报来的文件名变成能放心用的一段：去掉路径、控制字符和会让文字倒着显示的字符，太长的截短（扩展名留着）。
    static func clean(_ name: String, fallback: String = "file") -> String {
        let last = name.split(separator: "/").last.map(String.init) ?? ""
        let hidden: Set<UInt32> = [0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]
        let scalars = last.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !hidden.contains($0.value) }
        let cleaned = String(String.UnicodeScalarView(scalars))
        guard cleaned.contains(where: { $0 != "." && !$0.isWhitespace }) else { return fallback }
        return truncated(cleaned, bytes: 240)
    }

    /// 一批名字：清洗后互相重名的（不分大小写）后面加序号，和访达一样。
    static func unique(_ names: [String]) -> [String] {
        var used = Set<String>()
        return names.map { raw in
            let name = clean(raw)
            var candidate = name
            var counter = 2
            while !used.insert(candidate.precomposedStringWithCanonicalMapping.lowercased()).inserted {
                let ext = (name as NSString).pathExtension
                let base = (name as NSString).deletingPathExtension
                candidate = ext.isEmpty || base.isEmpty ? "\(name) \(counter)" : "\(base) \(counter).\(ext)"
                counter += 1
            }
            return candidate
        }
    }

    private static func truncated(_ name: String, bytes: Int) -> String {
        guard name.utf8.count > bytes else { return name }
        let ext = (name as NSString).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 20 ? "" : "." + ext
        var base = suffix.isEmpty ? name : (name as NSString).deletingPathExtension
        while base.utf8.count + suffix.utf8.count > bytes, !base.isEmpty { base.removeLast() }
        return base + suffix
    }

    /// 目录里的符号链接能不能照原样带过去：只留指向同一样东西里面的（framework、node_modules 靠它们），指到外面的
    /// 换了一台 Mac 就没有意义，也不该让对端凭它指向本机的别处。`..` 只许出现在开头。
    static func linkStaysInside(link relative: String, target: String) -> Bool {
        guard !target.isEmpty, !target.hasPrefix("/"), !target.hasPrefix("~"), !target.utf8.contains(0),
              target.utf8.count < 1024 else { return false }
        var depth = relative.split(separator: "/").count - 1
        var descended = false
        for part in target.split(separator: "/") where part != "." {
            if part == ".." {
                guard !descended else { return false }
                depth -= 1
                if depth < 0 { return false }
            } else {
                descended = true
            }
        }
        return true
    }
}

/// 一次共享里的一个条目。目录里的东西一条一条列出来。
nonisolated struct RemoteShareEntry: Equatable, Sendable {
    enum Kind: UInt8, Sendable { case file, directory, link }

    var path: RemoteShareEntryPath
    var kind: Kind
    var size: Int64 = 0
    var mode: UInt32 = 0o644
    var mtimeNanos: Int64 = 0
    /// 符号链接的指向。
    var target: String = ""

    /// 清单在链路上借用批包格式（`RemoteFileBatchCodec`）：文件的正文换成 8 字节的大小。
    var batchItem: RemoteFileBatchItem {
        switch kind {
        case .directory:
            return RemoteFileBatchItem(kind: .mkdir, relativePath: path.encoded, mode: mode, mtimeNanos: mtimeNanos)
        case .link:
            return RemoteFileBatchItem(kind: .symlink, relativePath: path.encoded, mode: mode, mtimeNanos: mtimeNanos,
                                       payload: Data(target.utf8))
        case .file:
            let bytes = withUnsafeBytes(of: UInt64(bitPattern: size).bigEndian) { Data($0) }
            return RemoteFileBatchItem(kind: .writeFile, relativePath: path.encoded, mode: mode, mtimeNanos: mtimeNanos,
                                       payload: bytes)
        }
    }

    init(path: RemoteShareEntryPath, kind: Kind, size: Int64 = 0, mode: UInt32 = 0o644, mtimeNanos: Int64 = 0,
         target: String = "") {
        self.path = path
        self.kind = kind
        self.size = size
        self.mode = mode
        self.mtimeNanos = mtimeNanos
        self.target = target
    }

    init(_ item: RemoteFileBatchItem) throws {
        path = try RemoteShareEntryPath(decoding: item.relativePath)
        mode = item.mode & 0o777
        mtimeNanos = item.mtimeNanos
        switch item.kind {
        case .mkdir:
            kind = .directory
        case .symlink:
            kind = .link
            target = String(decoding: item.payload, as: UTF8.self)
        case .writeFile:
            guard item.payload.count == 8 else { throw RemoteShareFileError.badPath(item.relativePath) }
            kind = .file
            size = Int64(bitPattern: item.payload.reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
            // 上限 16 TB：几十万条加起来也不会溢出。
            guard size >= 0, size <= 1 << 44 else { throw RemoteShareFileError.badPath(item.relativePath) }
        case .remove, .rmdir:
            throw RemoteShareFileError.badPath(item.relativePath)
        }
    }
}

/// 用户刚拷贝（或拖起）的那几样东西。只读；不在里面的路径一律打不开。任意线程可用。
nonisolated final class RemoteShareSource: @unchecked Sendable {
    /// 一次最多多少个条目（目录里的都算）。
    static let maxEntries = 400_000

    struct Root: Equatable, Sendable {
        /// 解析掉符号链接后的绝对路径。
        var path: String
        /// 给对端看的名字（用户看到的那个，不是解析后的）。
        var name: String
        var isDirectory: Bool
        var size: Int64
        var mode: UInt32
        var mtimeNanos: Int64
    }

    let roots: [Root]
    /// 已经不在了的（拷贝之后被删、被挪走）。
    let missing: [String]
    /// 东西还在、但拷不了的（失效的符号链接、没权限、套接字）：拷贝时就是这样，重新拷贝也没用。
    let unreadable: [String]
    /// 算进来的那几样，和 `roots` 一一对应。
    let readable: [URL]
    /// 沙盒里从剪贴板 / 拖放读到的 URL：系统给的读权限跟着这个进程走，留着它们只是说明权限从哪儿来。
    private let urls: [URL]
    private let lock = NSLock()
    private var cached: [RemoteShareEntry]?

    /// 读不了的不算进来，记在 `missing` 里；一样都没有时返回 nil。
    init?(urls: [URL], names: [String]? = nil) {
        var roots: [Root] = []
        var missing: [String] = [], unreadable: [String] = [], readable: [URL] = []
        for (offset, url) in urls.enumerated() {
            let name = names.flatMap { offset < $0.count ? $0[offset] : nil } ?? url.lastPathComponent
            var info = Darwin.stat()
            guard let resolved = realpath(url.path, nil) else {
                if lstat(url.path, &info) != 0, errno == ENOENT { missing.append(name) } else { unreadable.append(name) }
                continue
            }
            defer { free(resolved) }
            let path = String(cString: resolved)
            guard stat(path, &info) == 0, [S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT), access(path, R_OK) == 0 else {
                unreadable.append(name)
                continue
            }
            readable.append(url)
            let format = info.st_mode & S_IFMT
            roots.append(Root(path: path, name: name, isDirectory: format == S_IFDIR,
                              size: format == S_IFDIR ? 0 : Int64(info.st_size), mode: UInt32(info.st_mode & 0o777),
                              mtimeNanos: Self.nanos(info.st_mtimespec)))
        }
        guard !roots.isEmpty else { return nil }
        self.roots = roots
        self.missing = missing
        self.unreadable = unreadable
        self.readable = readable
        self.urls = urls
    }

    private static func nanos(_ time: timespec) -> Int64 { Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec) }

    /// 要送出去的几样东西。拷贝之后没了的算失败，报出名字；拷贝时就拷不了的跳过，记在 `unreadable` 里由调用方说一声。
    /// - Parameter exact: 已经报过清单了，一样都不能少。
    static func complete(urls: [URL], exact: Bool = false) throws -> RemoteShareSource {
        let source = RemoteShareSource(urls: urls)
        let missing = source.map { $0.missing + (exact ? $0.unreadable : []) } ?? urls.map(\.lastPathComponent)
        guard let source, missing.isEmpty else { throw RemoteShareFileError.missing(missing) }
        return source
    }

    /// 全部条目：先是各样东西自己，目录排在里面的东西前面。第一次要时走一遍目录树，之后用同一份（分页取时前后一致）。
    func entries() throws -> [RemoteShareEntry] {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        var result: [RemoteShareEntry] = []
        for (index, root) in roots.enumerated() {
            result.append(RemoteShareEntry(path: RemoteShareEntryPath(index: index), kind: root.isDirectory ? .directory : .file,
                                           size: root.size, mode: root.mode, mtimeNanos: root.mtimeNanos))
            if root.isDirectory {
                let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard fd >= 0 else { throw RemoteShareFileError.unreadable(root.name, errno) }
                try walk(fd, index: index, prefix: "", into: &result)
            }
            guard result.count <= Self.maxEntries else { throw RemoteShareFileError.tooMany }
        }
        cached = result
        return result
    }

    /// 接管 `fd`。
    private func walk(_ fd: Int32, index: Int, prefix: String, into result: inout [RemoteShareEntry]) throws {
        guard let directory = fdopendir(fd) else {
            let code = errno
            close(fd)
            throw RemoteShareFileError.unreadable(prefix, code)
        }
        defer { closedir(directory) }
        while let item = readdir(directory) {
            let name = withUnsafePointer(to: &item.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(item.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." || name == ".DS_Store" { continue }
            let relative = prefix.isEmpty ? name : prefix + "/" + name
            var info = Darwin.stat()
            guard fstatat(dirfd(directory), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                // 列到一半被删了的不算；别的（没权限）要说出来。
                if errno == ENOENT { continue }
                throw RemoteShareFileError.unreadable(relative, errno)
            }
            var entry = RemoteShareEntry(path: RemoteShareEntryPath(index: index, relative: relative), kind: .file,
                                         size: Int64(info.st_size), mode: UInt32(info.st_mode & 0o777),
                                         mtimeNanos: Self.nanos(info.st_mtimespec))
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                result.append(entry)
            case S_IFLNK:
                entry.kind = .link
                entry.size = 0
                var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                let length = readlinkat(dirfd(directory), name, &buffer, Int(PATH_MAX))
                guard length > 0 else { continue }
                entry.target = String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                result.append(entry)
            case S_IFDIR:
                entry.kind = .directory
                entry.size = 0
                result.append(entry)
                guard result.count <= Self.maxEntries else { throw RemoteShareFileError.tooMany }
                let child = openat(dirfd(directory), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw RemoteShareFileError.unreadable(relative, errno) }
                try walk(child, index: index, prefix: relative, into: &result)
            default:
                // 套接字、管道、设备：拷贝不了，访达也不拷。
                continue
            }
        }
    }

    /// 打开一个文件来读。调用方负责关。
    func open(_ path: RemoteShareEntryPath) throws -> Int32 {
        guard roots.indices.contains(path.index) else { throw RemoteShareFileError.badPath(path.encoded) }
        let root = roots[path.index]
        guard path.relative.isEmpty != root.isDirectory else { throw RemoteShareFileError.badPath(path.encoded) }
        let full = path.relative.isEmpty ? root.path : root.path + "/" + path.relative
        let fd = Darwin.open(full, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw RemoteShareFileError.unreadable(path.relative.isEmpty ? root.name : path.relative, errno) }
        var info = Darwin.stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw RemoteShareFileError.badPath(path.encoded)
        }
        return fd
    }

    /// 一次读回好几个小文件的整份内容（批包）。总量超过 `limit` 时抛错：调用方按清单里的大小分批，超了就是文件在变大。
    func batch(_ paths: [RemoteShareEntryPath], limit: Int) throws -> [RemoteFileBatchItem] {
        var total = 0
        return try paths.map { path in
            let fd = try open(path)
            defer { close(fd) }
            var info = Darwin.stat()
            guard fstat(fd, &info) == 0 else { throw RemoteShareFileError.unreadable(path.relative, errno) }
            total += Int(info.st_size)
            guard total <= limit else { throw RemoteShareFileError.unreadable(path.relative, EFBIG) }
            let data = try Self.read(fd, offset: 0, length: Int(info.st_size), name: path.relative)
            return RemoteFileBatchItem(kind: .writeFile, relativePath: path.encoded, mode: UInt32(info.st_mode & 0o777),
                                       mtimeNanos: Self.nanos(info.st_mtimespec), payload: data)
        }
    }

    func piece(_ path: RemoteShareEntryPath, offset: Int64, length: Int) throws -> Data {
        let fd = try open(path)
        defer { close(fd) }
        return try Self.read(fd, offset: offset, length: length, name: path.relative)
    }

    static func read(_ fd: Int32, offset: Int64, length: Int, name: String) throws -> Data {
        guard length > 0 else { return Data() }
        var failure: Int32 = 0
        var done = 0
        // 不先清零：读多少算多少。
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 16)
        while done < length {
            let got = pread(fd, buffer + done, length - done, off_t(offset) + off_t(done))
            if got < 0 {
                if errno == EINTR { continue }
                failure = errno
                break
            }
            if got == 0 { break }
            done += got
        }
        guard failure == 0 else {
            buffer.deallocate()
            throw RemoteShareFileError.unreadable(name, failure)
        }
        return Data(bytesNoCopy: buffer, count: done, deallocator: .custom { pointer, _ in pointer.deallocate() })
    }
}

/// 收内容的暂存目录：`<folder>/<名字>`，名字由收的一方自己清洗。只往里新建，绝不覆盖、不跟符号链接。任意线程可用。
///
/// 没写完之前叫 `<token>.partial`，`finish()` 才改成正式的名字；`discard()` 或对象没了就整个删掉，不留半截文件。
nonisolated final class RemoteShareSink: @unchecked Sendable {
    /// 暂存放多久：剪贴板里还指着它，用户过一会儿可能再贴一次；访达跨磁盘拷大文件也要时间。
    static let keepSeconds: TimeInterval = 24 * 3600

    let names: [String]
    private let partial: String
    private let final: String
    private let quota: Int64
    private let lock = NSLock()
    private var written: Int64 = 0
    /// 分段写的文件各占到了多少字节。
    private var extents: [String: Int64] = [:]
    private var folders: [(path: String, mode: UInt32, mtime: Int64)] = []
    private var links: [(path: String, target: String)] = []
    private var skipped = 0
    private var closed = false

    /// - Parameter quota: 最多写多少字节（对端说好的总量加一点余量）。
    init(parent: URL, token: UUID, names: [String], quota: Int64) throws {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        guard let resolved = realpath(parent.path, nil) else { throw RemoteShareFileError.unwritable(parent.path, errno) }
        defer { free(resolved) }
        let folder = String(cString: resolved)
        self.names = RemoteShareName.unique(names)
        self.quota = quota
        final = folder + "/" + token.uuidString
        partial = final + ".partial"
        guard mkdir(partial, 0o700) == 0 else { throw RemoteShareFileError.unwritable(partial, errno) }
    }

    deinit { discard() }

    /// 允许写多少：说好的总量加一成和 64 MB（传的途中文件还在变大）。
    static func quota(for total: Int64) -> Int64 { total + total / 10 + 64 * 1024 * 1024 }

    /// 暂存目录所在的磁盘放不放得下。查不到就当放得下。
    static func hasRoom(for bytes: Int64, at parent: URL) -> Bool {
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        guard let free = try? parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free > 0 else { return true }
        // 留 200 MB：别把系统盘写满。
        return bytes < free - 200_000_000
    }

    /// 删掉放了超过一天的，和上次没写完就退出留下的。
    static func purge(_ parent: URL, now: Date = Date()) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        guard let found = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(keys)) else { return }
        for folder in found {
            guard let modified = try? folder.resourceValues(forKeys: keys).contentModificationDate,
                  now.timeIntervalSince(modified) > keepSeconds else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func location(_ path: RemoteShareEntryPath) throws -> String {
        guard names.indices.contains(path.index) else { throw RemoteShareFileError.badPath(path.encoded) }
        let root = partial + "/" + names[path.index]
        return path.relative.isEmpty ? root : root + "/" + path.relative
    }

    private func charge(_ bytes: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw RemoteShareFileError.unwritable("", ECANCELED) }
        let (total, overflow) = written.addingReportingOverflow(Int64(bytes))
        guard !overflow, bytes >= 0, total <= quota else { throw RemoteShareFileError.overQuota }
        written = total
    }

    /// 给一个分段写的文件占地方。额度算的是占多少磁盘，不是写过多少：RDMA 预挂之后没传成、改走 TCP 再写同一段不会算两遍，
    /// 反复预挂也占不到更多。
    func reserve(_ path: RemoteShareEntryPath, offset: Int64, length: Int64) throws {
        let (end, overflow) = offset.addingReportingOverflow(length)
        guard offset >= 0, length >= 0, !overflow else { throw RemoteShareFileError.badPath(path.encoded) }
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw RemoteShareFileError.unwritable("", ECANCELED) }
        let held = extents[path.encoded] ?? 0
        guard end > held else { return }
        let (total, tooMuch) = written.addingReportingOverflow(end - held)
        guard !tooMuch, total <= quota else { throw RemoteShareFileError.overQuota }
        written = total
        extents[path.encoded] = end
    }

    /// 建目录。要按「先外后里」的顺序给。权限和修改时间最后再设：只读的目录里还要往里写。
    func makeFolder(_ entry: RemoteShareEntry) throws {
        try charge(0)
        let path = try location(entry.path)
        guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw Self.failure(entry.path.relative) }
        lock.lock()
        folders.append((path, entry.mode, entry.mtimeNanos))
        lock.unlock()
    }

    /// 符号链接先记着，全部写完才建：写的时候整棵树里没有链接，也就没有东西能把写引到外面去。
    func addLink(_ entry: RemoteShareEntry) throws {
        let path = try location(entry.path)
        lock.lock()
        defer { lock.unlock() }
        if !entry.path.relative.isEmpty, RemoteShareName.linkStaysInside(link: entry.path.relative, target: entry.target) {
            links.append((path, entry.target))
        } else {
            skipped += 1
        }
    }

    /// 写一个小文件（整份内容）。
    func write(_ item: RemoteFileBatchItem) throws {
        let path = try RemoteShareEntryPath(decoding: item.relativePath)
        let fd = try create(path)
        defer { close(fd) }
        try charge(item.payload.count)
        try Self.write(fd, item.payload, offset: 0, name: path.relative)
        Self.apply(fd, mode: item.mode, mtimeNanos: item.mtimeNanos)
    }

    /// 新建一个大文件，读写打开。调用方负责关；写完调 `finishFile`。
    func create(_ path: RemoteShareEntryPath) throws -> Int32 {
        let fd = Darwin.open(try location(path), O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.failure(path.relative) }
        return fd
    }

    /// 再打开已经建好的大文件（对端按片写时）。
    func reopen(_ path: RemoteShareEntryPath) throws -> Int32 {
        let fd = Darwin.open(try location(path), O_RDWR | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw Self.failure(path.relative) }
        return fd
    }

    /// 经 RDMA 直接写进 fd 的那些不经过这里，只 `reserve`。
    func writePiece(_ fd: Int32, _ data: Data, offset: Int64, path: RemoteShareEntryPath) throws {
        try reserve(path, offset: offset, length: Int64(data.count))
        try Self.write(fd, data, offset: offset, name: path.relative)
    }

    static func apply(_ fd: Int32, mode: UInt32, mtimeNanos: Int64) {
        // 只带读写执行位；setuid 之类的不带。自己至少要读得到，不然粘不出来。
        _ = fchmod(fd, mode_t(mode & 0o777 | 0o400))
        guard mtimeNanos > 0 else { return }
        let time = timespec(tv_sec: Int(mtimeNanos / 1_000_000_000), tv_nsec: Int(mtimeNanos % 1_000_000_000))
        _ = [time, time].withUnsafeBufferPointer { futimens(fd, $0.baseAddress) }
    }

    /// 全部写完：建链接、设目录属性、改成正式的名字。回各样东西的位置和没带过来的链接数。
    func finish() throws -> (urls: [URL], skippedLinks: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw RemoteShareFileError.unwritable("", ECANCELED) }
        for link in links where !Self.makeLink(link.path, to: link.target) { skipped += 1 }
        for folder in folders.reversed() {
            let fd = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            Self.apply(fd, mode: folder.mode | 0o700, mtimeNanos: folder.mtime)
            close(fd)
        }
        guard rename(partial, final) == 0 else { throw RemoteShareFileError.unwritable(final, errno) }
        closed = true
        return (names.map { URL(fileURLWithPath: final + "/" + $0) }, skipped)
    }

    /// `linkStaysInside` 按路径文字数层数，只有外面几层都是真目录才数得准。所以在打开的父目录里建，路上有链接就不建。
    private static func makeLink(_ path: String, to target: String) -> Bool {
        let parent = Darwin.open((path as NSString).deletingLastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { return false }
        defer { close(parent) }
        return symlinkat(target, parent, (path as NSString).lastPathComponent) == 0
    }

    /// 不要了：删掉已经写的。重复调没关系；`finish()` 之后调不做事。
    func discard() {
        lock.lock()
        let already = closed
        closed = true
        lock.unlock()
        if !already { try? FileManager.default.removeItem(atPath: partial) }
    }

    private static func write(_ fd: Int32, _ data: Data, offset: Int64, name: String) throws {
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let wrote = pwrite(fd, raw.baseAddress! + done, raw.count - done, off_t(offset) + off_t(done))
                if wrote < 0 {
                    if errno == EINTR { continue }
                    throw failure(name)
                }
                done += wrote
            }
        }
    }

    private static func failure(_ name: String) -> RemoteShareFileError {
        errno == ENOSPC || errno == EDQUOT ? .noSpace : .unwritable(name, errno)
    }
}
