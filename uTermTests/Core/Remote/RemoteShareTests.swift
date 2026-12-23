import AppKit
import XCTest
@testable import uTerm

/// 互传剪贴板 / 拖放内容的零件：线上格式、路径与文件名、来源与暂存目录、剪贴板过滤、「粘贴时才取」。
/// 只用具名剪贴板和测试自己的临时目录，不碰系统剪贴板。
@MainActor
final class RemoteShareTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func write(_ text: String, _ path: String) throws -> URL {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    // MARK: - 线上格式

    func test_messages_round_trip_and_reject_what_a_peer_should_never_send() throws {
        let token = UUID(), request = UUID()
        let items = [RemoteShareItem(name: "a.txt", kind: .file, size: 3), RemoteShareItem(name: "夹", kind: .directory)]
        let messages: [RemoteShareMessage] = [
            .offer(RemoteShareOffer(token: token, origin: .drag, items: items)), .withdraw(token: token),
            .prepare(RemoteSharePrepare(requestID: request, items: items, totalBytes: 99)),
            .prepared(requestID: request, token: nil, error: "no"), .abandon(token: token),
            .commit(RemoteShareCommit(token: token, action: .drop(x: 0.25, y: 1))),
            .commit(RemoteShareCommit(token: token, action: .fulfil(requestID: request))),
            .need(requestID: request, token: token), .unavailable(requestID: request), .takeDrag(token: token),
        ]
        for message in messages {
            XCTAssertEqual(try RemoteShareMessage(decoding: message.encoded()), message)
        }
        let image = RemoteShareItem(name: "i.png", kind: .image, type: "public.png")
        let bad: [RemoteShareMessage] = [
            .offer(RemoteShareOffer(token: token, origin: .clipboard, items: [])),
            .offer(RemoteShareOffer(token: token, origin: .clipboard, items: [image, items[0]])),
            .offer(RemoteShareOffer(token: token, origin: .clipboard, items: Array(repeating: items[0], count: 10_001))),
            .prepare(RemoteSharePrepare(requestID: request, items: items, totalBytes: -1)),
            .prepare(RemoteSharePrepare(requestID: request, items: [], totalBytes: 1)),
            .prepare(RemoteSharePrepare(requestID: request, items: items, totalBytes: .max)),
            .commit(RemoteShareCommit(token: token, action: .drop(x: 1.5, y: 0))),
        ]
        for message in bad {
            XCTAssertThrowsError(try RemoteShareMessage(decoding: message.encoded()))
        }
        XCTAssertThrowsError(try RemoteShareMessage(decoding: Data("{}".utf8)))
        XCTAssertThrowsError(try RemoteShareMessage(decoding: Data(count: RemoteShareMessage.maxPayloadBytes + 1)))
    }

    func test_share_path_only_carries_a_token_and_an_entry() throws {
        let token = UUID()
        let path = RemoteSharePath(token: token, entry: "0/a/b")
        XCTAssertEqual(RemoteSharePath(path.encoded), path)
        XCTAssertEqual(RemoteSharePath(RemoteSharePath(token: token).encoded), RemoteSharePath(token: token))
        for raw in ["/etc/passwd", "/.uterm-share/", "/.uterm-share/nope/0", "/.uterm-share/\(token)x", "/.uterm-share/\(token)/"] {
            XCTAssertNil(RemoteSharePath(raw), raw)
        }
        for raw in ["", "/", "0/..", "0/../1", "0//a", "0/./a", "-1", "a/b", "0/a/", "1 /a", "0/a\0b", "99999999"] {
            XCTAssertThrowsError(try RemoteShareEntryPath(decoding: raw), raw)
        }
        XCTAssertEqual(try RemoteShareEntryPath(decoding: "12/a b/..c"), RemoteShareEntryPath(index: 12, relative: "a b/..c"))
    }

    func test_names_from_the_peer_are_cleaned_and_made_unique() {
        XCTAssertEqual(RemoteShareName.clean("../../etc/passwd"), "passwd")
        XCTAssertEqual(RemoteShareName.clean(".."), "file")
        XCTAssertEqual(RemoteShareName.clean(""), "file")
        XCTAssertEqual(RemoteShareName.clean("a\u{0}b\nc\u{202E}gpj.exe"), "abcgpj.exe")
        let long = RemoteShareName.clean(String(repeating: "长", count: 200) + ".pdf")
        XCTAssertLessThanOrEqual(long.utf8.count, 240)
        XCTAssertTrue(long.hasSuffix(".pdf"))
        XCTAssertEqual(RemoteShareName.unique(["a.txt", "A.TXT", "x/a.txt", "b", "b"]), ["a.txt", "A 2.TXT", "a 3.txt", "b", "b 2"])
    }

    func test_symlinks_only_survive_when_they_stay_inside() {
        XCTAssertTrue(RemoteShareName.linkStaysInside(link: "Versions/Current", target: "A"))
        XCTAssertTrue(RemoteShareName.linkStaysInside(link: "a/b/c", target: "../../d"))
        for target in ["/etc", "../../../x", "..", "~/x", "", "x/../../../y"] {
            XCTAssertFalse(RemoteShareName.linkStaysInside(link: "a", target: target), target)
        }
    }

    // MARK: - 来源与暂存目录

    func test_source_opens_nothing_outside_what_was_copied() throws {
        let copied = try write("in", "box/in.txt").deletingLastPathComponent()
        let secret = try write("secret", "secret.txt")
        try FileManager.default.createSymbolicLink(at: copied.appendingPathComponent("out"), withDestinationURL: secret)
        try FileManager.default.createSymbolicLink(at: copied.appendingPathComponent("up"), withDestinationURL: folder)
        let source = try XCTUnwrap(RemoteShareSource(urls: [copied]))
        XCTAssertEqual(try source.piece(RemoteShareEntryPath(index: 0, relative: "in.txt"), offset: 0, length: 99), Data("in".utf8))
        for path in [RemoteShareEntryPath(index: 0, relative: "out"), RemoteShareEntryPath(index: 0, relative: "up/secret.txt"),
                     RemoteShareEntryPath(index: 1), RemoteShareEntryPath(index: 0)] {
            XCTAssertThrowsError(try source.open(path), path.encoded)
        }
        // 清单里链接只是链接，不跟过去。
        XCTAssertEqual(Set(try source.entries().filter { $0.kind == .link }.map(\.path.relative)), ["out", "up"])
    }

    func test_sink_refuses_overwrites_overruns_and_leaves_nothing_behind_when_dropped() throws {
        let place = folder.appendingPathComponent("sink")
        var sink: RemoteShareSink? = try RemoteShareSink(parent: place, token: UUID(), names: ["../a", "d"], quota: 9)
        let file = RemoteFileBatchItem(kind: .writeFile, relativePath: "0", mode: 0o4755, mtimeNanos: 0, payload: Data("12345".utf8))
        try sink?.write(file)
        XCTAssertThrowsError(try sink?.write(file), "已经有了，不覆盖")
        var other = file
        other.relativePath = "1/../../x"
        XCTAssertThrowsError(try sink?.write(other))
        other.relativePath = "2"
        XCTAssertThrowsError(try sink?.write(other), "没说好的第三样")
        try sink?.makeFolder(RemoteShareEntry(path: RemoteShareEntryPath(index: 1), kind: .directory))
        other.relativePath = "1/big"
        XCTAssertThrowsError(try sink?.write(other)) { XCTAssertEqual($0 as? RemoteShareFileError, .overQuota) }
        // RDMA 直传的长度由对端报：报得再大也只是拒绝，不能让累加溢出把进程带走。
        XCTAssertThrowsError(try sink?.reserve(RemoteShareEntryPath(index: 0), offset: 0, length: .max)) { XCTAssertEqual($0 as? RemoteShareFileError, .overQuota) }
        XCTAssertThrowsError(try sink?.reserve(RemoteShareEntryPath(index: 0), offset: 0, length: -1))
        sink = nil
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: place.path), [])
    }

    func test_sink_finishes_under_clean_names_without_special_bits_and_purges_old_ones() throws {
        let place = folder.appendingPathComponent("sink")
        let sink = try RemoteShareSink(parent: place, token: UUID(), names: ["../run.sh"], quota: 100)
        try sink.write(RemoteFileBatchItem(kind: .writeFile, relativePath: "0", mode: 0o4755, mtimeNanos: 1_600_000_000_000_000_000,
                                           payload: Data("x".utf8)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: place.path).filter { !$0.hasSuffix(".partial") }, [])
        let url = try sink.finish().urls[0]
        XCTAssertEqual(url.lastPathComponent, "run.sh")
        var info = stat()
        XCTAssertEqual(stat(url.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o7777, 0o755)
        XCTAssertEqual(info.st_mtimespec.tv_sec, 1_600_000_000)
        RemoteShareSink.purge(place)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        RemoteShareSink.purge(place, now: Date().addingTimeInterval(RemoteShareSink.keepSeconds + 60))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// 预挂之后没传成、换条路再写同一段不多算；换着位置、换着文件预挂绕不过额度。
    func test_quota_counts_disk_space_not_attempts() throws {
        let sink = try RemoteShareSink(parent: folder.appendingPathComponent("sink"), token: UUID(), names: ["a", "b"], quota: 100)
        let a = RemoteShareEntryPath(index: 0), b = RemoteShareEntryPath(index: 1)
        for _ in 0..<50 { try sink.reserve(a, offset: 0, length: 60) }
        let fd = try sink.create(a)
        defer { close(fd) }
        for offset in stride(from: 0, to: 60, by: 20) { try sink.writePiece(fd, Data(count: 20), offset: Int64(offset), path: a) }
        try sink.reserve(b, offset: 0, length: 40)
        for (path, offset, length) in [(a, 60, 1), (b, 40, 1), (b, 1 << 40, 1), (a, Int64.max, 1)] as [(RemoteShareEntryPath, Int64, Int64)] {
            XCTAssertThrowsError(try sink.reserve(path, offset: offset, length: length), "\(path.encoded) \(offset)")
        }
    }

    func test_promised_files_that_fail_are_counted() {
        var result: ([URL], Int)?
        let received = RemoteShareDragIn.Received(expected: 3) { result = ($0, $1) }
        let url = URL(fileURLWithPath: "/x")
        received.add(url)
        received.add(nil)
        XCTAssertNil(result, "收齐了才给")
        received.add(nil)
        XCTAssertEqual(result?.0, [url])
        XCTAssertEqual(result?.1, 2)
    }

    /// 来源 App 回调比估计的少：到点送已经拿到的，剩下的算没取到；来晚的不要。
    func test_promised_files_that_never_arrive_time_out() async throws {
        var results: [([URL], Int)] = []
        let received = RemoteShareDragIn.Received(expected: 3, patience: .milliseconds(200)) { results.append(($0, $1)) }
        let url = URL(fileURLWithPath: "/x")
        received.add(url)
        let timedOut = await waitUntil { results.count == 1 }
        XCTAssertTrue(timedOut)
        XCTAssertEqual(results.first?.0, [url])
        XCTAssertEqual(results.first?.1, 2)
        received.add(url)
        received.add(url)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(results.count, 1)
    }

    /// 链接的深度按文字算不准：放在另一个链接「里面」的，实际位置比看上去浅。
    func test_links_below_another_link_are_refused() throws {
        for reversed in [false, true] {
            let place = folder.appendingPathComponent("sink-\(reversed)")
            let sink = try RemoteShareSink(parent: place, token: UUID(), names: ["d"], quota: 10)
            for path in ["", "a", "a/b", "a/b/c"] {
                try sink.makeFolder(RemoteShareEntry(path: RemoteShareEntryPath(index: 0, relative: path), kind: .directory, mode: 0o755))
            }
            let links = [("a/b/c/x", "../../.."), ("a/b/c/x/out", "../../../..")]
            for (path, target) in reversed ? links.reversed() : links {
                try sink.addLink(RemoteShareEntry(path: RemoteShareEntryPath(index: 0, relative: path), kind: .link, target: target))
            }
            let result = try sink.finish()
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: result.urls[0].path), ["a"], "多出来的链接指到了外面")
            XCTAssertEqual(result.skippedLinks, 1)
        }
    }

    // MARK: - 剪贴板过滤

    func test_private_own_and_handoff_contents_are_not_shared() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("share-tests-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let file = try write("x", "x.txt")
        func fill(_ extra: String?) {
            board.clearContents()
            let item = NSPasteboardItem()
            item.setString(file.absoluteString, forType: .fileURL)
            if let extra { item.setString("1", forType: NSPasteboard.PasteboardType(extra)) }
            board.writeObjects([item])
        }
        fill(nil)
        guard case .files(let urls) = RemoteShareClipboard.content(of: board) else { return XCTFail("文件应当能送") }
        XCTAssertEqual(urls.map(\.lastPathComponent), ["x.txt"])
        for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType",
                     SharePasteboard.marker.rawValue, RemoteSystemClipboard.remoteClipboardType] {
            fill(type)
            XCTAssertNil(RemoteShareClipboard.content(of: board), type)
        }
        // 表格、网页里拷的既有文字又有图：走文字那条路。
        board.clearContents()
        board.declareTypes([.string, .png], owner: nil)
        board.setString("t", forType: .string)
        XCTAssertNil(RemoteShareClipboard.content(of: board))
    }

    func test_image_is_only_read_when_wanted_and_not_after_the_clipboard_moved_on() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("share-tests-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(Data([1, 2, 3]), forType: .png)
        guard case .image(let type, let read) = RemoteShareClipboard.content(of: board) else { return XCTFail("图片应当能送") }
        XCTAssertEqual(type, "public.png")
        XCTAssertEqual(read(), Data([1, 2, 3]))
        board.clearContents()
        board.setData(Data([9]), forType: .png)
        XCTAssertNil(read(), "已经换了一张")
    }

    // MARK: - 粘贴时才取（真的辅助程序 + 具名剪贴板）

    /// 像别的 App 那样读一次，不占主线程。
    private nonisolated static func readURLs(_ name: String) async -> [String] {
        await Task.detached {
            (NSPasteboard(name: NSPasteboard.Name(name)).pasteboardItems ?? []).compactMap { $0.string(forType: .fileURL) }
        }.value
    }

    func test_promised_files_are_fetched_once_on_paste_and_land_in_order() async throws {
        let name = "share-tests-\(UUID().uuidString)"
        defer { NSPasteboard(name: NSPasteboard.Name(name)).releaseGlobally() }
        let board = RemoteSystemShareBoard(boardName: name)
        let files = try ["a", "b", "c"].map { try write($0, $0) }
        let offer = RemoteShareOffer(token: UUID(), origin: .clipboard, items: files.map { RemoteShareItem(name: $0.lastPathComponent, kind: .file) })
        var fetched = 0
        var finished: [Bool] = []
        board.promise(offer, provide: {
            fetched += 1
            try? await Task.sleep(for: .milliseconds(300))
            return files
        }, finished: { finished.append($0) })
        let ready = await waitUntil(10) { NSPasteboard(name: NSPasteboard.Name(name)).types?.contains(.fileURL) == true }
        XCTAssertTrue(ready, "辅助程序没放上条目")
        XCTAssertEqual(fetched, 0, "还没人粘贴，不该取")
        XCTAssertNil(RemoteShareClipboard.content(of: NSPasteboard(name: NSPasteboard.Name(name))), "对面送来的不再往外送")
        XCTAssertEqual(fetched, 0, "看类型不算粘贴")

        // 取的那 300 毫秒里主线程一直有空。
        let beats = MainBeats()
        let read = await Self.readURLs(name)
        let longest = beats.stop()
        XCTAssertEqual(read, files.map(\.absoluteString), "几个文件的顺序要对得上")
        XCTAssertEqual(fetched, 1)
        XCTAssertLessThan(longest, 0.15, "等内容时主线程被占了 \(longest) 秒")
        let again = await Self.readURLs(name)
        XCTAssertEqual(again, files.map(\.absoluteString))
        XCTAssertEqual(fetched, 1, "再粘贴一次不重取")
        let told = await waitUntil { finished == [true] }
        XCTAssertTrue(told, "\(finished)")
    }

    func test_slow_promise_lets_the_app_go_and_becomes_ready_files() async throws {
        let name = "share-tests-\(UUID().uuidString)"
        defer { NSPasteboard(name: NSPasteboard.Name(name)).releaseGlobally() }
        let board = RemoteSystemShareBoard(boardName: name, waitSeconds: 0.5)
        let file = try write("slow", "slow.bin")
        let offer = RemoteShareOffer(token: UUID(), origin: .clipboard, items: [RemoteShareItem(name: "slow.bin", kind: .file)])
        var finished: [Bool] = []
        board.promise(offer, provide: {
            try? await Task.sleep(for: .seconds(2))
            return [file]
        }, finished: { finished.append($0) })
        let ready = await waitUntil(10) { NSPasteboard(name: NSPasteboard.Name(name)).types?.contains(.fileURL) == true }
        XCTAssertTrue(ready)
        let started = Date()
        let first = await Self.readURLs(name)
        XCTAssertEqual(first, [], "等不及就先空手回去")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "不能把那个 App 一直卡着")
        let told = await waitUntil(5) { finished == [false] }
        XCTAssertTrue(told)
        let second = await Self.readURLs(name)
        XCTAssertEqual(second, [file.absoluteString], "取好之后再粘贴就是现成的文件")
    }

    /// 第一次没取到（取消、断网）：同一次拷贝再粘贴要能重来。
    func test_failed_promise_can_be_pasted_again() async throws {
        let name = "share-tests-\(UUID().uuidString)"
        defer { NSPasteboard(name: NSPasteboard.Name(name)).releaseGlobally() }
        let board = RemoteSystemShareBoard(boardName: name)
        let files = try ["a", "b"].map { try write($0, $0) }
        let offer = RemoteShareOffer(token: UUID(), origin: .clipboard, items: files.map { RemoteShareItem(name: $0.lastPathComponent, kind: .file) })
        var asked = 0
        board.promise(offer, provide: {
            asked += 1
            return asked == 1 ? nil : files
        }, finished: { _ in })
        let ready = await waitUntil(10) { NSPasteboard(name: NSPasteboard.Name(name)).types?.contains(.fileURL) == true }
        XCTAssertTrue(ready)
        let first = await Self.readURLs(name)
        XCTAssertEqual(first, [])
        XCTAssertEqual(asked, 1, "同一次粘贴里几个文件只问一遍")
        try await Task.sleep(for: .seconds(1.5))
        let second = await Self.readURLs(name)
        XCTAssertEqual(second, files.map(\.absoluteString))
    }

    func test_promise_withdrawn_before_it_is_published_does_not_linger() async throws {
        let name = "share-tests-\(UUID().uuidString)"
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(name))
        defer { pasteboard.releaseGlobally() }
        let board = RemoteSystemShareBoard(boardName: name)
        let offer = RemoteShareOffer(token: UUID(), origin: .clipboard, items: [RemoteShareItem(name: "a", kind: .file)])
        board.promise(offer, provide: { nil }, finished: { _ in })
        board.withdraw(offer.token)
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(pasteboard.types ?? [], [])
    }

    /// 一直取不到、又有工具一见剪贴板变就来读：重放越来越慢，几次之后停下并清掉空条目。
    func test_promise_that_keeps_failing_stops_being_republished() async throws {
        let name = "share-tests-\(UUID().uuidString)"
        let board = NSPasteboard(name: NSPasteboard.Name(name))
        defer { board.releaseGlobally() }
        let delays = SharePasteboardPromiser.retryDelays
        XCTAssertEqual(delays, delays.sorted())
        let promiser = SharePasteboardPromiser(SharePromiseOffer(token: UUID(), board: name, fileCount: 1, imageType: nil, waitSeconds: 1),
                                               retryDelays: [0.05, 0.05])
        XCTAssertGreaterThanOrEqual(promiser.publish(), 0)
        let asked = AskCounter()
        asked.serve(promiser)
        // 一直盯着、一变就读的工具。和放的一方在同一个进程里，只能也在主线程上读。
        let watcher = Task { @MainActor in
            var seen = -1
            while !Task.isCancelled {
                if board.changeCount != seen {
                    seen = board.changeCount
                    _ = board.string(forType: .fileURL)
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { watcher.cancel() }
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(asked.count, 3, "放了一次、重放两次，之后不再问")
        XCTAssertEqual(board.types ?? [], [])
    }

    func test_finished_promise_does_not_leak() async throws {
        let name = "share-tests-\(UUID().uuidString)"
        let board = NSPasteboard(name: NSPasteboard.Name(name))
        defer { board.releaseGlobally() }
        weak var leaked: SharePasteboardPromiser?
        autoreleasepool {
            let promiser = SharePasteboardPromiser(SharePromiseOffer(token: UUID(), board: name, fileCount: 1, imageType: nil, waitSeconds: 1))
            leaked = promiser
            XCTAssertGreaterThanOrEqual(promiser.publish(), 0)
            XCTAssertEqual(board.types?.contains(.fileURL), true)
            promiser.end()
            board.clearContents()
        }
        let freed = await waitUntil { leaked == nil }
        XCTAssertTrue(freed)
    }

    /// 别的拷贝把承诺顶掉：辅助程序不能跟着崩（它还管着本机终端和 RDMA 会话），之后的承诺照常能用。
    func test_agent_survives_a_promise_being_replaced() async throws {
        let name = "share-tests-\(UUID().uuidString)"
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(name))
        defer { pasteboard.releaseGlobally() }
        let lost = LostFlag()
        let watching = LocalShellAgentXPCConnection()
        watching.setServiceLostHandler { lost.set() }
        _ = try await watching.call { (proxy, once: LocalShellAgentXPCOnce<String>) in proxy.ping { once.resume(returning: $0) } }
        let board = RemoteSystemShareBoard(boardName: name)
        let file = try write("x", "x")
        for round in 0..<3 {
            let offer = RemoteShareOffer(token: UUID(), origin: .clipboard, items: [RemoteShareItem(name: "x", kind: .file)])
            board.promise(offer, provide: { [file] }, finished: { _ in })
            let ready = await waitUntil(10) { pasteboard.string(forType: SharePasteboard.marker) == offer.token.uuidString }
            XCTAssertTrue(ready, "第 \(round + 1) 次没放上")
            pasteboard.clearContents()
            pasteboard.setString("别的拷贝", forType: .string)
            try await Task.sleep(for: .milliseconds(400))
        }
        XCTAssertFalse(lost.value, "辅助程序崩了")
    }

    func test_withdrawn_promise_clears_its_empty_entry() async throws {
        let name = "share-tests-\(UUID().uuidString)"
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(name))
        defer { pasteboard.releaseGlobally() }
        let board = RemoteSystemShareBoard(boardName: name)
        let offer = RemoteShareOffer(token: UUID(), origin: .clipboard, items: [RemoteShareItem(name: "a", kind: .file)])
        board.promise(offer, provide: { nil }, finished: { _ in })
        let ready = await waitUntil(10) { pasteboard.types?.contains(.fileURL) == true }
        XCTAssertTrue(ready)
        // 令牌登记和放上去之间隔一次 XPC 往返。
        try await Task.sleep(for: .milliseconds(100))
        board.withdraw(offer.token)
        let cleared = await waitUntil { pasteboard.types?.isEmpty != false }
        XCTAssertTrue(cleared, "\(pasteboard.types ?? [])")
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}

private nonisolated final class LostFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    var value: Bool { lock.withLock { isSet } }
    func set() { lock.withLock { isSet = true } }
}

/// 每次来问都说取不到。
private nonisolated final class AskCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var asked = 0
    var count: Int { lock.withLock { asked } }
    func serve(_ promiser: SharePasteboardPromiser) {
        promiser.nextRequest { request in
            guard let request else { return }
            self.lock.withLock { self.asked += 1 }
            DispatchQueue.global().async {
                _ = promiser.fulfill(request.id, nil)
                self.serve(promiser)
            }
        }
    }
}

/// 主线程多久没空过：每 5 毫秒在主线程上记一次，量最长的间隔。
@MainActor
final class MainBeats {
    private var last = DispatchTime.now().uptimeNanoseconds
    private var longest: UInt64 = 0
    private var timer: Timer?

    init() {
        let timer = Timer(timeInterval: 0.005, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.beat() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func beat() {
        let now = DispatchTime.now().uptimeNanoseconds
        longest = max(longest, now - last)
        last = now
    }

    /// 最长的一次间隔（秒）。
    func stop() -> Double {
        beat()
        timer?.invalidate()
        return Double(longest) / 1e9
    }
}
