import XCTest
import SwiftData
import NIOCore
import UDesignKit
@testable import uTerm

@MainActor
final class FileBrowserModelTests: XCTestCase {
    private func makeContext() throws -> ModelContext {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: ServerProfile.self, configurations: config)
        return ModelContext(container)
    }

    private func dir(_ names: [(String, Bool)]) -> [RemoteEntry] {
        names.map { RemoteEntry(name: $0.0,
                                posixPermissions: $0.1 ? 0o040755 : 0o100644,
                                size: $0.1 ? nil : 10, modifiedAt: nil) }
    }

    /// 轮询直到 condition 成立或超时（async 调度不确定时用）。
    private func waitUntil(timeout: TimeInterval = 3.0,
                           _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func waitUntilAsync(timeout: TimeInterval = 3.0,
                                _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// 写入 n 个临时文件，返回其 URL（每个内容 = 文件名，便于断言字节数）。
    private func tempFiles(_ names: [String]) throws -> (dir: URL, urls: [URL]) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uterm-xfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let urls = try names.map { name -> URL in
            let u = dir.appendingPathComponent(name)
            try Data(name.utf8).write(to: u)
            return u
        }
        return (dir, urls)
    }

    func testLoadHomeListsEntries() async {
        let mock = MockSFTP(tree: ["/home/user": dir([("etc", true), ("a.txt", false)])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        XCTAssertEqual(model.state, .browsing)
        XCTAssertEqual(model.entries.map(\.name), ["etc", "a.txt"])
    }

    func testRefreshResolvesOwnerAndGroupNamesFromStatOutput() async {
        let entries = [
            RemoteEntry(name: "etc", posixPermissions: 0o040755,
                        size: nil, modifiedAt: nil, uid: 0, gid: 0),
            RemoteEntry(name: "app.log", posixPermissions: 0o100644,
                        size: 10, modifiedAt: nil, uid: 1001, gid: 1001),
        ]
        let mock = MockSFTP(tree: ["/srv": entries])
        await mock.setExecOutput("0\t0\troot\troot\n1001\t1001\tdeploy\tdeploy\n")
        let model = FileBrowserModel(testProvider: mock, startPath: "/srv")

        await model.refresh()

        XCTAssertEqual(model.entries.map(\.ownerDisplayText),
                       ["root · root", "deploy · deploy"])
        let commands = await mock.execCommands
        XCTAssertEqual(commands.count, 1)
        XCTAssertTrue(commands[0].contains("stat"))
        XCTAssertTrue(commands[0].contains("/srv/etc"))
        XCTAssertTrue(commands[0].contains("/srv/app.log"))
    }

    func testNavigateIntoDirectory() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("etc", true)]),
            "/home/user/etc": dir([("hosts", false)]),
        ])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.navigate(into: model.entries[0])
        XCTAssertEqual(model.currentPath, "/home/user/etc")
        XCTAssertEqual(model.entries.map(\.name), ["hosts"])
    }

    func testNavigateUp() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("etc", true)]),
            "/home/user/etc": dir([]),
        ])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.navigate(into: model.entries[0])
        await model.navigateUp()
        XCTAssertEqual(model.currentPath, "/home/user")
    }

    func testNavigateUpAtRootIsNoOp() async {
        let mock = MockSFTP(tree: ["/": dir([])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/")
        await model.refresh()
        await model.navigateUp()
        XCTAssertEqual(model.currentPath, "/")
    }

    func testListErrorReachesFailed() async {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        await mock.setListError(SFTPTestError.boom)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        guard case .failed = model.state else { return XCTFail("应为 .failed") }
    }

    func testRefreshReconnectsAfterClosedSFTPChannelAndKeepsPath() async throws {
        let context = try makeContext()
        let server = ServerProfile()
        server.name = "s1"
        server.host = "127.0.0.1"
        server.username = "root"
        context.insert(server)
        try context.save()

        let first = MockSFTP(tree: [
            "/home/user": dir([("logs", true)]),
            "/home/user/logs": dir([("old.log", false)]),
        ])
        let second = MockSFTP(tree: [
            "/home/user/logs": dir([("fresh.log", false)]),
        ])
        var connectCount = 0
        let model = FileBrowserModel(sftpConnector: { _, _, _ in
            connectCount += 1
            return connectCount == 1 ? first : second
        })

        await model.connect(profile: server, modelContainer: context.container)
        await model.navigate(toPath: "/home/user/logs")
        XCTAssertEqual(model.entries.map(\.name), ["old.log"])

        let closedChannel = NSError(domain: "Citadel", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "I/O Channel Close",
        ])
        await first.setListError(closedChannel)

        await model.refresh()

        XCTAssertEqual(connectCount, 2)
        XCTAssertEqual(model.state, .browsing)
        XCTAssertEqual(model.currentPath, "/home/user/logs")
        XCTAssertEqual(model.entries.map(\.name), ["fresh.log"])
        await waitUntilAsync { await first.didClose }
        let didCloseFirstProvider = await first.didClose
        XCTAssertTrue(didCloseFirstProvider)
    }

    /// 真实断网场景：NIO 抛的是 `ChannelError.ioOnClosedChannel`，文案
    /// "I/O on closed channel"（"closed channel" 词序）。v1.2.3 的词表只认
    /// "channel closed"，导致刷新永远走不到重连分支（即用户报告的
    /// 「文件刷新还是这样」）。此用例用真实错误类型钉死自动重连 + 保留路径。
    func testRefreshReconnectsAfterRealNIOClosedChannelError() async throws {
        let context = try makeContext()
        let server = ServerProfile()
        server.name = "s1"
        server.host = "127.0.0.1"
        server.username = "root"
        context.insert(server)
        try context.save()

        let first = MockSFTP(tree: [
            "/home/user": dir([("projects", true)]),
            "/home/user/projects": dir([("a.md", false)]),
        ])
        let second = MockSFTP(tree: [
            "/home/user/projects": dir([("a.md", false), ("b.md", false)]),
        ])
        var connectCount = 0
        let model = FileBrowserModel(sftpConnector: { _, _, _ in
            connectCount += 1
            return connectCount == 1 ? first : second
        })

        await model.connect(profile: server, modelContainer: context.container)
        await model.navigate(toPath: "/home/user/projects")
        XCTAssertEqual(model.entries.map(\.name), ["a.md"])

        await first.setListError(ChannelError.ioOnClosedChannel)

        await model.refresh()

        XCTAssertEqual(connectCount, 2)
        XCTAssertEqual(model.state, .browsing)
        XCTAssertEqual(model.currentPath, "/home/user/projects")
        XCTAssertEqual(model.entries.map(\.name), ["a.md", "b.md"])
    }

    /// 看门狗探测（系统唤醒 / 网络恢复）：provider 判死 → 自动 refresh →
    /// 重连并保留当前目录，全程无需用户操作。
    func testProbeConnectionHealthReconnectsWhenProviderDead() async throws {
        let context = try makeContext()
        let server = ServerProfile()
        server.name = "s1"
        server.host = "127.0.0.1"
        server.username = "root"
        context.insert(server)
        try context.save()

        let first = MockSFTP(tree: ["/home/user": dir([("x", true)])])
        let second = MockSFTP(tree: ["/home/user": dir([("x", true), ("y", true)])])
        var connectCount = 0
        let model = FileBrowserModel(sftpConnector: { _, _, _ in
            connectCount += 1
            return connectCount == 1 ? first : second
        })
        await model.connect(profile: server, modelContainer: context.container)
        XCTAssertEqual(model.state, .browsing)

        // 模拟真实判死后果：底层通道已被强制关闭，后续 list 立刻拿到传输错误。
        await first.setAliveOnProbe(false)
        await first.setListError(ChannelError.ioOnClosedChannel)

        await model.probeConnectionHealth()

        let probes = await first.probeCount
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(connectCount, 2)
        XCTAssertEqual(model.state, .browsing)
        XCTAssertEqual(model.currentPath, "/home/user")
        XCTAssertEqual(model.entries.map(\.name), ["x", "y"])
    }

    /// 建连失败是「重试也不会好」的那种（服务器拒绝了凭据）：看门狗不再自动重试；网络类的失败照旧自愈。
    func testProbeConnectionHealthDoesNotRetryPermanentConnectFailures() async throws {
        let context = try makeContext()
        let server = ServerProfile()
        server.name = "s1"
        server.host = "127.0.0.1"
        server.username = "root"
        context.insert(server)
        try context.save()

        var connectCount = 0
        var nextError: Error = SSHConnection.SSHConnectionError.authenticationFailed("服务器拒绝了密码")
        let model = FileBrowserModel(sftpConnector: { _, _, _ in
            connectCount += 1
            throw nextError
        })
        await model.connect(profile: server, modelContainer: context.container)
        XCTAssertTrue(model.failureNeedsUser)
        await model.probeConnectionHealth()
        await model.probeConnectionHealth()
        XCTAssertEqual(connectCount, 1, "认证失败不能在每次心跳时再登录一次")

        // 用户点重试（显式 refresh）照样会去连；这次是网络问题，之后的心跳自动重试。
        nextError = SSHConnection.SSHConnectionError.connectFailed("无法连接")
        await model.refresh()
        XCTAssertEqual(connectCount, 2)
        XCTAssertFalse(model.failureNeedsUser)
        await model.probeConnectionHealth()
        XCTAssertEqual(connectCount, 3)
    }

    /// 探测到连接仍活着时不动任何状态、不发起重连。
    func testProbeConnectionHealthNoopWhenAlive() async {
        let mock = MockSFTP(tree: ["/home/user": dir([("a.txt", false)])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        XCTAssertEqual(model.state, .browsing)

        await model.probeConnectionHealth()

        let probes = await mock.probeCount
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(model.state, .browsing)
        XCTAssertEqual(model.entries.map(\.name), ["a.txt"])
    }

    /// 首次连接就失败（如断网启动）→ 重试不应把起始目录钉死到占位 "/"，
    /// 而是按未浏览处理、落到远端家目录。
    func testRetryAfterInitialConnectFailureLandsOnHome() async throws {
        let context = try makeContext()
        let server = ServerProfile()
        server.name = "s1"
        server.host = "127.0.0.1"
        server.username = "root"
        context.insert(server)
        try context.save()

        let healthy = MockSFTP(tree: ["/home/user": dir([("ok", true)])])
        var connectCount = 0
        let model = FileBrowserModel(sftpConnector: { _, _, _ in
            connectCount += 1
            if connectCount == 1 {
                throw ChannelError.ioOnClosedChannel
            }
            return healthy
        })

        await model.connect(profile: server, modelContainer: context.container)
        guard case .failed = model.state else { return XCTFail("应为 .failed") }

        // 失败态重试（「重新连接」按钮 / 顶栏 ⟳ 都走 refresh()）。
        await model.refresh()

        XCTAssertEqual(connectCount, 2)
        XCTAssertEqual(model.state, .browsing)
        XCTAssertEqual(model.currentPath, "/home/user")   // realPath(".") 的家目录
        XCTAssertEqual(model.entries.map(\.name), ["ok"])
    }

    func testUploadForwardsToProvider() async {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.upload(fileName: "x.txt", data: Data("hi".utf8))
        let uploads = await mock.uploads
        XCTAssertEqual(uploads.first?.path, "/home/user/x.txt")
    }

    func testNavigateToPath() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("etc", true)]),
            "/home/user/etc": dir([("hosts", false)]),
        ])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.navigate(toPath: "/home/user/etc")
        XCTAssertEqual(model.currentPath, "/home/user/etc")
        XCTAssertEqual(model.entries.map(\.name), ["hosts"])
    }

    func testRestoreCurrentPathUsesPathOnFirstConnect() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("home.txt", false)]),
            "/var/log": dir([("syslog", false)]),
        ])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")

        model.restoreCurrentPath("/var/log")
        await model.refresh()

        XCTAssertEqual(model.currentPath, "/var/log")
        XCTAssertEqual(model.entries.map(\.name), ["syslog"])
    }

    func testMakeDirectoryForwardsAndRefreshes() async {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.makeDirectory(name: "newdir")
        let created = await mock.createdDirs
        XCTAssertEqual(created, ["/home/user/newdir"])
    }

    func testMakeFileForwardsAndRefreshes() async {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.makeFile(name: "notes.txt")
        let created = await mock.createdFiles
        XCTAssertEqual(created, ["/home/user/notes.txt"])
        XCTAssertNil(model.transientError)
    }

    /// fail-if-exists：对已存在的路径再次 makeFile，provider 抛错（mirror SFTP EXCL），
    /// 模型置 transientError、不静默覆盖。
    func testMakeFileWhenExistingReportsError() async {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.makeFile(name: "dup.txt")
        await model.makeFile(name: "dup.txt")
        let created = await mock.createdFiles
        XCTAssertEqual(created, ["/home/user/dup.txt"])   // 只成功记录一次
        XCTAssertNotNil(model.transientError)
        XCTAssertTrue(model.transientError?.contains("新建文件失败") ?? false)
    }

    func testRenameForwards() async {
        let mock = MockSFTP(tree: ["/home/user": dir([("a.txt", false)])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.rename(entry: model.entries[0], to: "b.txt")
        let renames = await mock.renames
        XCTAssertEqual(renames.first?.from, "/home/user/a.txt")
        XCTAssertEqual(renames.first?.to, "/home/user/b.txt")
    }

    func testMoveRemoteDragItemIntoDirectoryRenamesToTargetDirectory() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("logs", true), ("a.txt", false)]),
            "/home/user/logs": dir([]),
        ])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        guard let file = model.entries.first(where: { $0.name == "a.txt" }),
              let target = model.entries.first(where: { $0.name == "logs" }) else {
            XCTFail("test fixture should contain a file and target directory")
            return
        }
        let moved = await model.moveRemoteDragItem(model.remoteDragItem(for: file), into: target)

        XCTAssertTrue(moved)
        let renames = await mock.renames
        XCTAssertEqual(renames.first?.from, "/home/user/a.txt")
        XCTAssertEqual(renames.first?.to, "/home/user/logs/a.txt")
    }

    func testMoveRemoteDragItemRejectsDifferentScope() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("logs", true), ("a.txt", false)]),
            "/home/user/logs": dir([]),
        ])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        guard let target = model.entries.first(where: { $0.name == "logs" }) else {
            XCTFail("test fixture should contain target directory")
            return
        }
        let foreign = RemoteFileDragItem(
            scopeID: UUID(),
            path: "/home/user/a.txt",
            name: "a.txt",
            isDirectory: false)

        let moved = await model.moveRemoteDragItem(foreign, into: target)

        XCTAssertFalse(moved)
        let renames = await mock.renames
        XCTAssertTrue(renames.isEmpty)
    }

    func testMoveRemoteDragItemRejectsDirectoryDroppedIntoItself() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("logs", true)]),
            "/home/user/logs": dir([("archive", true)]),
        ])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user/logs")
        await model.refresh()
        guard let archive = model.entries.first(where: { $0.name == "archive" }) else {
            XCTFail("test fixture should contain nested target directory")
            return
        }
        let source = RemoteFileDragItem(
            scopeID: model.remoteDragScopeID,
            path: "/home/user/logs",
            name: "logs",
            isDirectory: true)

        let moved = await model.moveRemoteDragItem(source, into: archive)

        XCTAssertFalse(moved)
        let renames = await mock.renames
        XCTAssertTrue(renames.isEmpty)
    }

    func testDeleteFile() async {
        let mock = MockSFTP(tree: ["/home/user": dir([("a.txt", false)])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.delete(entry: model.entries[0])
        let removed = await mock.removedFiles
        XCTAssertEqual(removed, ["/home/user/a.txt"])
    }

    func testDeleteDirectoryRecurses() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("d", true)]),
            "/home/user/d": dir([("inner.txt", false), ("sub", true)]),
            "/home/user/d/sub": dir([("deep.txt", false)]),
        ])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.delete(entry: model.entries[0])
        let files = await mock.removedFiles
        let dirs = await mock.removedDirs
        XCTAssertEqual(Set(files), ["/home/user/d/inner.txt", "/home/user/d/sub/deep.txt"])
        XCTAssertEqual(dirs, ["/home/user/d/sub", "/home/user/d"])
    }

    func testDeleteSeveralEntriesInOrder() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("d", true), ("a.txt", false), ("keep", false)]),
            "/home/user/d": dir([("inner.txt", false)]),
        ])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.delete(entries: model.entries.filter { $0.name != "keep" })
        let files = await mock.removedFiles
        let dirs = await mock.removedDirs
        XCTAssertEqual(files, ["/home/user/d/inner.txt", "/home/user/a.txt"])
        XCTAssertEqual(dirs, ["/home/user/d"])
        XCTAssertNil(model.deletion)
        XCTAssertNil(model.transientError)
    }

    /// 一批文件也要有进度、能取消：取消后没轮到的不删。
    func testCancelBatchDeleteLeavesRemainingFiles() async {
        let mock = MockSFTP(tree: ["/home/user": dir([("a", false), ("b", false), ("c", false)])])
        await mock.setBlockRemovals(true)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        let task = model.beginDelete(model.entries)
        await waitUntil { model.deletion?.phase == .deleting }
        XCTAssertEqual(model.deletion?.total, 3)
        model.cancelDeletion()
        await mock.releaseRemovals()
        await task?.value
        let files = await mock.removedFiles
        XCTAssertLessThanOrEqual(files.count, 1)
        XCTAssertNil(model.deletion)
        XCTAssertNil(model.transientError)
    }

    /// 中间一项删不掉：停在那里并报错，后面的不删。
    func testBatchDeleteStopsAtFirstFailure() async {
        let mock = MockSFTP(tree: ["/home/user": dir([("a", false), ("b", false), ("c", false)])])
        await mock.setFailingRemovePaths(["/home/user/b"])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.delete(entries: model.entries)
        let files = await mock.removedFiles
        XCTAssertFalse(files.contains("/home/user/c"))
        XCTAssertNotNil(model.transientError)
        XCTAssertNil(model.deletion)
    }

    /// 批量下载的落盘名：不覆盖已有文件、同批不撞名、远端给的怪名字跳不出所选文件夹。
    func testBatchDownloadNamesNeverCollideOrEscape() throws {
        let (folder, _) = try tempFiles(["a.txt"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = FileBrowserModel.downloadURLs(for: ["a.txt", "B", "b", "../../evil", ".."], in: folder)
        XCTAssertEqual(urls.map(\.lastPathComponent), ["a 2.txt", "B", "b 2", "evil", "download"])
        XCTAssertTrue(urls.allSatisfy { $0.deletingLastPathComponent().path == folder.path })
    }

    /// 删目录期间必须有可展示的进度：统计阶段总数未知，删除阶段给出 done/total，
    /// 收尾后清空（进度条随之撤掉）。
    func testDeleteDirectoryPublishesProgressThenClearsIt() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("d", true)]),
            "/home/user/d": dir([("inner.txt", false), ("sub", true)]),
            "/home/user/d/sub": dir([("deep.txt", false)]),
        ])
        await mock.setBlockRemovals(true)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        let target = model.entries[0]

        let deleting = Task { await model.delete(entry: target) }
        await waitUntil { model.deletion?.phase == .deleting }
        // 4 项 = d + d/sub + inner.txt + deep.txt。
        XCTAssertEqual(model.deletion?.total, 4)
        XCTAssertEqual(model.deletion?.name, "d")
        XCTAssertEqual(model.deletion?.isCancelling, false)

        await mock.releaseRemovals()
        await deleting.value
        XCTAssertNil(model.deletion)
        XCTAssertNil(model.transientError)
    }

    /// 取消：停在当前这项之后，已删掉的部分不回滚，列表照常刷新。
    func testCancelDeletionStopsEarlyAndRefreshes() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("d", true)]),
            "/home/user/d": dir([("a.txt", false), ("b.txt", false)]),
        ])
        await mock.setBlockRemovals(true)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        let target = model.entries[0]

        let deleting = Task { await model.delete(entry: target) }
        await waitUntil { model.deletion?.phase == .deleting }
        model.cancelDeletion()
        XCTAssertEqual(model.deletion?.isCancelling, true)
        await mock.releaseRemovals()
        await deleting.value

        // 闸门放开时第一项已在途 → 它会删掉；随后的取消检查中止剩余项。
        let removedFiles = await mock.removedFiles
        let removedDirs = await mock.removedDirs
        XCTAssertLessThan(removedFiles.count, 2)
        XCTAssertTrue(removedDirs.isEmpty)
        XCTAssertNil(model.deletion)
        // 取消不是错误，不弹「操作失败」。
        XCTAssertNil(model.transientError)
    }

    /// 中途失败（典型：某个子项无权限）也必须重列目录 —— 否则侧栏会继续显示
    /// 远端已经不存在的项。错误消息在刷新之后仍然保留。
    func testDeleteFailureStillRefreshesList() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("d", true)]),
            "/home/user/d": dir([("a.txt", false)]),
        ])
        await mock.setFailingRemovePaths(["/home/user/d/a.txt"])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        let target = model.entries[0]
        // 父目录在此期间已变（模拟别处的改动），但待删子树仍存在且会在删文件时失败：
        // 失败路径也必须重列，不能继续显示旧的 d。
        await mock.setTree([
            "/home/user": dir([("kept.txt", false)]),
            "/home/user/d": dir([("a.txt", false)]),
        ])

        await model.delete(entry: target)

        XCTAssertEqual(model.entries.map(\.name), ["kept.txt"])
        XCTAssertNotNil(model.transientError)
        XCTAssertNil(model.deletion)
    }

    func testShowHiddenDefaultsToTrueWhenUnsetAndRespectsSavedPreference() async throws {
        let suite = "fileBrowser.showHidden.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let mock = MockSFTP(tree: ["/home/user": dir([(".bashrc", false), (".ssh", true), ("a.txt", false)])])
        // 未写入过偏好时默认显示隐藏文件（SFTP 窗口与工作区侧栏共用同一套持久化偏好）。
        let sidebarModel = FileBrowserModel(defaults: defaults)
        let sftpModel = FileBrowserModel(provider: mock, startPath: "/home/user", defaults: defaults)
        XCTAssertTrue(sidebarModel.showHidden)
        XCTAssertTrue(sftpModel.showHidden)
        XCTAssertNil(defaults.object(forKey: DefaultsKey.fileBrowserShowHidden), "初始化读取不应主动落盘")

        await sftpModel.refresh()
        XCTAssertEqual(sftpModel.sortedEntries.map(\.name), [".ssh", ".bashrc", "a.txt"])

        // 手动关掉后持久化并同步到已打开的另一个浏览器；再新建的实例沿用用户设置。
        sftpModel.showHidden = false
        XCTAssertEqual(defaults.object(forKey: DefaultsKey.fileBrowserShowHidden) as? Bool, false)
        XCTAssertEqual(sftpModel.sortedEntries.map(\.name), ["a.txt"])
        await waitUntil { !sidebarModel.showHidden }
        XCTAssertFalse(sidebarModel.showHidden)

        let reopened = FileBrowserModel(defaults: defaults)
        XCTAssertFalse(reopened.showHidden)
    }

    func testShowHiddenFiltersDotfiles() async {
        let mock = MockSFTP(tree: ["/home/user": dir([(".bashrc", false), ("a.txt", false)])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        model.showHidden = false
        await model.refresh()
        XCTAssertEqual(model.sortedEntries.map(\.name), ["a.txt"])
        model.showHidden = true
        XCTAssertEqual(Set(model.sortedEntries.map(\.name)), [".bashrc", "a.txt"])
    }

    /// 只有点文件的目录（新机器的家目录）被滤空时不算空文件夹。
    func testDirectoryWithOnlyDotfilesIsNotReportedEmpty() async {
        let mock = MockSFTP(tree: ["/root": dir([(".bashrc", false), (".ssh", true)]), "/empty": dir([])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/root",
                                     sortOptions: RemoteEntrySortOptions(showHidden: false))
        XCTAssertNil(model.emptyReason, "还没列出来")
        await model.refresh()
        XCTAssertTrue(model.sortedEntries.isEmpty)
        XCTAssertEqual(model.emptyReason, .onlyHidden)
        model.showHidden = true
        XCTAssertNil(model.emptyReason)
        XCTAssertEqual(model.sortedEntries.map(\.name), [".ssh", ".bashrc"])
        model.showHidden = false
        await model.load("/empty")
        XCTAssertEqual(model.emptyReason, .noEntries)
    }

    func testEnqueueUploadCompletesAndForwardsToProvider() async {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        model.enqueueUpload(fileName: "x.txt", data: Data("hi".utf8))
        await waitUntil { model.transfers.first?.status == .done }
        XCTAssertEqual(model.transfers.first?.status, .done)
        let uploads = await mock.uploads
        XCTAssertEqual(uploads.first?.path, "/home/user/x.txt")
    }

    func testUploadShowsSpeedAfterFirstEarlyProgressSample() async {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        await mock.setBlockTransfers(true)
        await mock.setUploadPartialProgress(bytesDone: 512 * 1024,
                                            delayNanoseconds: 120_000_000)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")

        model.enqueueUpload(fileName: "big.iso", data: Data(count: 8 * 1024 * 1024))

        await waitUntil { model.transfers.first?.bytesDone == 512 * 1024 }
        let transfer = try? XCTUnwrap(model.transfers.first)
        XCTAssertEqual(transfer?.status, .active)
        XCTAssertGreaterThan(transfer?.speedBytesPerSec ?? 0, 0)

        await mock.release()
        await waitUntil { model.transfers.first?.status == .done }
    }

    func testEnqueueUploadsUploadsEachFileToCurrentDirectory() async throws {
        let (tmp, urls) = try tempFiles(["first.txt", "second.log"])  // 9 + 10 bytes
        defer { try? FileManager.default.removeItem(at: tmp) }
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")

        model.enqueueUploads(urls)

        await waitUntil { model.transfers.filter { $0.status == .done }.count == 2 }
        let uploads = await mock.uploads
        XCTAssertEqual(Set(uploads.map(\.path)),
                       ["/home/user/first.txt", "/home/user/second.log"])
        XCTAssertEqual(Set(uploads.map(\.bytes)), [9, 10])  // "first.txt"=9, "second.log"=10
        let streamingUploads = await mock.streamingUploads
        XCTAssertEqual(Set(streamingUploads.map(\.remotePath)),
                       ["/home/user/first.txt", "/home/user/second.log"])
    }

    func testDownloadStreamsDirectlyToSelectedURL() async throws {
        let mock = MockSFTP(tree: ["/home/user": dir([("remote.bin", false)])])
        let payload = Data("streamed payload".utf8)
        try await mock.write("/home/user/remote.bin", data: payload)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        let destinationRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("uterm-download-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: destinationRoot) }
        let destination = destinationRoot.appendingPathComponent("remote.bin")

        let succeeded = await model.downloadWithProgress(
            entry: try XCTUnwrap(model.entries.first),
            to: destination)

        XCTAssertTrue(succeeded)
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        let streamingDownloads = await mock.streamingDownloads
        XCTAssertEqual(streamingDownloads.map(\.remotePath), ["/home/user/remote.bin"])
        XCTAssertEqual(model.transfers.first?.status, .done)
    }

    func testUploadAndDownloadShareConcurrencyLimit() async throws {
        let mock = MockSFTP(tree: ["/home/user": dir([("remote.bin", false)])])
        try await mock.write("/home/user/remote.bin", data: Data("remote".utf8))
        await mock.setBlockTransfers(true)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user", maxConcurrentTransfers: 1)
        await model.refresh()
        model.enqueueUpload(fileName: "upload.bin", data: Data("upload".utf8))
        await waitUntil { model.transfers.first?.status == .active }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("uterm-queued-download-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destination) }

        let download = Task {
            await model.downloadWithProgress(entry: model.entries[0], to: destination)
        }
        await waitUntil { model.transfers.count == 2 }
        XCTAssertEqual(model.transfers.filter { $0.status == .active }.count, 1)
        XCTAssertEqual(model.transfers.filter { $0.status == .queued }.count, 1)

        await mock.release()
        let downloadSucceeded = await download.value
        XCTAssertTrue(downloadSucceeded)
        await waitUntil { model.transfers.allSatisfy { $0.status == .done } }
        XCTAssertEqual(model.transfers.filter { $0.status == .done }.count, 2)
    }

    func testEnqueueUploadsRespectsConcurrencyLimit() async throws {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        await mock.setBlockTransfers(true)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user", maxConcurrentTransfers: 2)
        let (tmp, urls) = try tempFiles(["a.txt", "b.txt", "c.txt", "d.txt"])
        defer { try? FileManager.default.removeItem(at: tmp) }

        model.enqueueUploads(urls)

        await waitUntil { model.transfers.filter { $0.status == .active }.count == 2 }
        XCTAssertEqual(model.transfers.count, 4)
        XCTAssertEqual(model.transfers.filter { $0.status == .active }.count, 2)
        XCTAssertEqual(model.transfers.filter { $0.status == .queued }.count, 2)

        await mock.release()
        await waitUntil { model.transfers.allSatisfy { $0.status == .done } }
        XCTAssertEqual(model.transfers.filter { $0.status == .done }.count, 4)
        let uploads = await mock.uploads
        XCTAssertEqual(Set(uploads.map(\.path)),
                       ["/home/user/a.txt", "/home/user/b.txt", "/home/user/c.txt", "/home/user/d.txt"])
    }

    func testCancelQueuedRemovesImmediately() async throws {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        await mock.setBlockTransfers(true)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user", maxConcurrentTransfers: 1)
        let (tmp, urls) = try tempFiles(["a.txt", "b.txt"])
        defer { try? FileManager.default.removeItem(at: tmp) }
        model.enqueueUploads(urls)
        await waitUntil { model.transfers.contains { $0.status == .active } }
        let queued = model.transfers.first { $0.status == .queued }!
        model.cancelTransfer(queued.id)
        XCTAssertFalse(model.transfers.contains { $0.id == queued.id })
        XCTAssertEqual(model.transfers.count, 1)
    }

    func testCancelActiveRemovesAfterUnwind() async throws {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        await mock.setBlockTransfers(true)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        let (tmp, urls) = try tempFiles(["a.txt"])
        defer { try? FileManager.default.removeItem(at: tmp) }
        model.enqueueUploads(urls)
        await waitUntil { model.transfers.contains { $0.status == .active } }
        let active = model.transfers.first { $0.status == .active }!
        model.cancelTransfer(active.id)
        await waitUntil { model.transfers.isEmpty }
        XCTAssertTrue(model.transfers.isEmpty)
    }

    func testDisposeCancelsActiveTransfersAndClosesProvider() async throws {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        await mock.setBlockTransfers(true)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        let (tmp, urls) = try tempFiles(["a.txt"])
        defer { try? FileManager.default.removeItem(at: tmp) }
        model.enqueueUploads(urls)
        await waitUntil { model.transfers.contains { $0.status == .active } }

        model.dispose()

        await waitUntil { model.transfers.isEmpty }
        await waitUntilAsync { await mock.didClose }
        XCTAssertTrue(model.transfers.isEmpty)
        let didClose = await mock.didClose
        XCTAssertTrue(didClose)
    }

    func testFailedUploadMarksFailedThenRetryRequeues() async throws {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        await mock.setFailingUploadPaths(["/home/user/a.txt"])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        let (tmp, urls) = try tempFiles(["a.txt"])
        defer { try? FileManager.default.removeItem(at: tmp) }
        model.enqueueUploads(urls)
        await waitUntil { model.transfers.contains { $0.status == .failed } }
        XCTAssertEqual(model.transfers.first?.status, .failed)

        await mock.setFailingUploadPaths([])      // next attempt succeeds
        model.retryTransfer(model.transfers.first!.id)
        await waitUntil { model.transfers.contains { $0.status == .done } }
        XCTAssertEqual(model.transfers.first?.status, .done)
    }

    func testClearFinishedRemovesDoneAndFailed() async throws {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        await mock.setFailingUploadPaths(["/home/user/b.txt"])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        let (tmp, urls) = try tempFiles(["a.txt", "b.txt"])
        defer { try? FileManager.default.removeItem(at: tmp) }
        model.enqueueUploads(urls)
        await waitUntil {
            model.transfers.filter { $0.status == .done || $0.status == .failed }.count == 2
        }
        model.clearFinishedTransfers()
        XCTAssertTrue(model.transfers.isEmpty)
    }
    // MARK: - 权限设置（chmod）

    func testSetPermissionsFileGoesThroughSetstat() async {
        let mock = MockSFTP(tree: ["/home/user": dir([("a.txt", false)])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        let file = model.entries[0]
        await model.setPermissions(entry: file, mode: 0o755, recursive: false)
        let changes = await mock.permissionChanges
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.path, "/home/user/a.txt")
        XCTAssertEqual(changes.first?.mode, 0o755)
        let execs = await mock.execCommands
        XCTAssertTrue(execs.isEmpty, "非递归不应走 exec chmod -R")
    }

    /// `mode` 高位（文件类型位等）应被 `& 0o777` 截掉，只下发权限位。
    func testSetPermissionsMasksToLow9Bits() async {
        let mock = MockSFTP(tree: ["/home/user": dir([("a.txt", false)])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.setPermissions(entry: model.entries[0], mode: 0o100644, recursive: false)
        let changes = await mock.permissionChanges
        XCTAssertEqual(changes.first?.mode, 0o644)
    }

    func testSetPermissionsRecursiveDirectoryRunsChmodR() async {
        let mock = MockSFTP(tree: ["/home/user": dir([("etc", true)])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        let folder = model.entries[0]
        await model.setPermissions(entry: folder, mode: 0o750, recursive: true)
        let execs = await mock.execCommands
        XCTAssertEqual(execs, [RemoteFileOperations.chmodRecursiveCommand(path: "/home/user/etc", mode: 0o750,
                                                                          escapedNames: false)])
        let changes = await mock.permissionChanges
        XCTAssertTrue(changes.isEmpty, "递归走 exec，不走 setstat")
    }

    /// recursive=true 但目标是文件 → 仍走单个 setstat（chmod -R 对文件无意义）。
    func testSetPermissionsRecursiveOnFileStillUsesSetstat() async {
        let mock = MockSFTP(tree: ["/home/user": dir([("a.txt", false)])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        await model.setPermissions(entry: model.entries[0], mode: 0o600, recursive: true)
        let changes = await mock.permissionChanges
        XCTAssertEqual(changes.first?.mode, 0o600)
        let execs = await mock.execCommands
        XCTAssertTrue(execs.isEmpty)
    }

    func testShellQuoteWrapsAndEscapes() {
        XCTAssertEqual(FileBrowserModel.shellQuote("/home/root"), "'/home/root'")
        XCTAssertEqual(FileBrowserModel.shellQuote("/a b/c"), "'/a b/c'")
        XCTAssertEqual(FileBrowserModel.shellQuote("/it's"), "'/it'\\''s'")
    }

    // MARK: - Fix #21：上传目标目录在入队时锚定（槽位激活时不读 live currentPath）

    /// 入队上传后切换目录，传输完成时应落到入队时的目录、而非切换后的当前目录。
    func testEnqueuedUploadLandsInDirectoryCapturedAtEnqueueTime() async throws {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("sub", true)]),
            "/home/user/sub": dir([]),
        ])
        await mock.setBlockTransfers(true)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user", maxConcurrentTransfers: 1)
        await model.refresh()

        let (tmp, urls) = try tempFiles(["a.txt"])
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 入队时 currentPath = /home/user → 目标目录被锚定为此。
        model.enqueueUploads(urls)
        await waitUntil { model.transfers.contains { $0.status == .active } }

        // 槽位激活后切走到子目录。传输还在阻塞中。
        await model.navigate(toPath: "/home/user/sub")
        XCTAssertEqual(model.currentPath, "/home/user/sub")

        await mock.release()
        await waitUntil { model.transfers.first?.status == .done }

        let uploads = await mock.uploads
        XCTAssertEqual(uploads.first?.path, "/home/user/a.txt",
                       "上传应落到入队时的目录，而非切换后的当前目录")
    }

    /// 重试一个失败的上传时，也应使用入队时锚定的目录（即便 currentPath 已变）。
    func testRetryUsesDirectoryCapturedAtEnqueueTime() async throws {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("sub", true)]),
            "/home/user/sub": dir([]),
        ])
        await mock.setFailingUploadPaths(["/home/user/a.txt"])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        let (tmp, urls) = try tempFiles(["a.txt"])
        defer { try? FileManager.default.removeItem(at: tmp) }

        model.enqueueUploads(urls)
        await waitUntil { model.transfers.contains { $0.status == .failed } }

        // 切走目录后再重试 —— 重试仍应走入队时锚定的 /home/user。
        await model.navigate(toPath: "/home/user/sub")
        await mock.setFailingUploadPaths([])
        model.retryTransfer(model.transfers.first!.id)
        await waitUntil { model.transfers.contains { $0.status == .done } }

        let uploads = await mock.uploads
        XCTAssertEqual(uploads.first?.path, "/home/user/a.txt",
                       "重试应使用入队时锚定的目录")
    }

    // MARK: - Fix #24：迟到的进度回调不能回退 / 复活已进入终态的传输

    func testLateProgressDoesNotClobberDoneTransfer() async {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        model.enqueueUpload(fileName: "x.txt", data: Data(count: 1000))
        await waitUntil { model.transfers.first?.status == .done }
        guard let done = model.transfers.first else { return XCTFail("应有一条传输") }
        XCTAssertEqual(done.status, .done)
        let total = done.bytesTotal
        XCTAssertEqual(done.bytesDone, total)

        // 模拟一条迟到的进度回调：字节数低于 total、带非零瞬时速率。
        model.applyProgress(id: done.id, TransferProgress(bytesDone: 10, bytesTotal: total))

        let after = model.transfers.first
        XCTAssertEqual(after?.status, .done)
        XCTAssertEqual(after?.bytesDone, total, "迟到进度不应把 bytesDone 退回 total 以下")
        XCTAssertEqual(after?.speedBytesPerSec, 0, "已完成的行速率应保持 0")
    }

    func testLateProgressDoesNotReviveFailedTransfer() async {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        await mock.setFailingUploadPaths(["/home/user/x.txt"])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        model.enqueueUpload(fileName: "x.txt", data: Data(count: 1000))
        await waitUntil { model.transfers.first?.status == .failed }
        guard let failed = model.transfers.first else { return XCTFail("应有一条传输") }

        model.applyProgress(id: failed.id, TransferProgress(bytesDone: 500, bytesTotal: 1000))

        let after = model.transfers.first
        XCTAssertEqual(after?.status, .failed, "迟到进度不应改动失败态")
        XCTAssertEqual(after?.bytesDone, 0, "失败行的 bytesDone 不应被迟到进度改写")
    }

    // MARK: - Fix #2：上传前的远端同名文件（覆盖）检查

    func testExistingRemoteNamesReportsConflicts() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("a.txt", false), ("b.txt", false)]),
        ])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        let conflicts = await model.existingRemoteNames(
            uploadFileNames: ["a.txt", "c.txt"])
        XCTAssertEqual(conflicts, ["a.txt"], "只应报告确实已存在的同名文件")
    }

    func testExistingRemoteNamesEmptyWhenNoConflict() async {
        let mock = MockSFTP(tree: ["/home/user": dir([("a.txt", false)])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        let conflicts = await model.existingRemoteNames(uploadFileNames: ["new.txt"])
        XCTAssertTrue(conflicts.isEmpty)
    }

    /// 列目录失败时返回空（不误报覆盖、不拦住上传）。
    func testExistingRemoteNamesEmptyWhenListFails() async {
        let mock = MockSFTP(tree: ["/home/user": dir([("a.txt", false)])])
        await mock.setListError(SFTPTestError.boom)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        let conflicts = await model.existingRemoteNames(uploadFileNames: ["a.txt"])
        XCTAssertTrue(conflicts.isEmpty, "列目录失败应返回空，宁可走正常上传也不误报覆盖")
    }

    /// 一批文件里有多个同名冲突时，**全部**冲突都要报出来 —— 拖入多文件修复的核心：
    /// 单个覆盖确认要覆盖整批所有冲突文件，而不是只剩最后一个。
    func testExistingRemoteNamesReportsAllConflictsInBatch() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("a.txt", false), ("b.txt", false), ("c.txt", false)]),
        ])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        let conflicts = await model.existingRemoteNames(
            uploadFileNames: ["a.txt", "b.txt", "c.txt", "new.txt"])
        XCTAssertEqual(Set(conflicts), ["a.txt", "b.txt", "c.txt"],
                       "整批里全部同名冲突都应报出，单个覆盖确认才能覆盖所有被拖入文件")
    }

    /// 通过 forUploading: 的 URL 入口同样要报全部冲突（拖放 / 文件选择器走这条）。
    func testExistingRemoteNamesForUploadingURLsReportsAllConflicts() async {
        let mock = MockSFTP(tree: [
            "/home/user": dir([("a.txt", false), ("b.txt", false)]),
        ])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user")
        await model.refresh()
        let urls = [
            URL(fileURLWithPath: "/local/a.txt"),
            URL(fileURLWithPath: "/local/b.txt"),
            URL(fileURLWithPath: "/local/fresh.txt"),
        ]
        let conflicts = await model.existingRemoteNames(forUploading: urls)
        XCTAssertEqual(Set(conflicts), ["a.txt", "b.txt"],
                       "URL 入口也应报出整批全部冲突")
    }

    func testFileBrowserRowsDoNotDeclareKeyboardFocusRing() throws {
        let source = try String(contentsOf: repoRoot.appendingPathComponent(
            "uTerm/Features/Files/Views/FileBrowserView.swift"
        ), encoding: .utf8)
        let code = sourceCodeWithoutLineComments(source)

        XCTAssertEqual(code.components(separatedBy: ".focusable()").count - 1, 1)
        XCTAssertTrue(code.contains(".focusEffectDisabled()"))
        XCTAssertFalse(code.contains("strokeBorder(UD.accent.opacity(0.6)"))
    }

    private var repoRoot: URL {
        testRepoRoot()
    }

    private func sourceCodeWithoutLineComments(_ source: String) -> String {
        source.split(separator: "\n")
            .filter { !String($0).trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
    // MARK: - 传输行下标表（applyProgress 的 O(1) 查行）在增删后仍然对得上

    /// `applyProgress` 现在走 `id → 下标` 缓存而不是每次线性扫。
    /// 结构变更（取消 / 清除已完成 / 重试）之后，缓存必须仍然指向正确的行 ——
    /// 指错了就会把进度写到别人身上，是最难查的一类串行错。
    func testProgressStillLandsOnTheRightRowAfterRemovals() async {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        await mock.setBlockTransfers(true)
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user", maxConcurrentTransfers: 6)
        for i in 0..<6 {
            model.enqueueUpload(fileName: "f\(i).bin", data: Data(count: 4096))
        }
        await waitUntil { model.transfers.filter { $0.status == .active }.count == 6 }
        let ids = model.transfers.map(\.id)
        XCTAssertEqual(ids.count, 6)

        // 取消最前面两条 —— 后面四条的下标全体前移 2。
        model.cancelTransfer(ids[0])
        model.cancelTransfer(ids[1])
        await waitUntil { model.transfers.count == 4 }

        // 给现在排在最后的那条写进度：下标表要是没跟上，就会写到别的行上。
        let target = ids[5]
        model.applyProgress(id: target, TransferProgress(bytesDone: 1234, bytesTotal: 4096))
        let hit = model.transfers.first { $0.id == target }
        XCTAssertEqual(hit?.bytesDone, 1234, "进度必须落在目标行上")
        for other in model.transfers where other.id != target {
            XCTAssertEqual(other.bytesDone, 0, "别的行不该被写脏：\(other.fileName)")
        }

        // 已经被移除的行再来迟到进度：查不到就该安静返回，不能崩、不能写到别人身上。
        model.applyProgress(id: ids[0], TransferProgress(bytesDone: 999, bytesTotal: 4096))
        XCTAssertNil(model.transfers.first { $0.bytesDone == 999 },
                     "已移除行的迟到进度不能落到任何行上")
        model.dispose()
    }

    /// 「清除已完成」之后，仍在跑的那条的进度还得写对地方。
    func testProgressStillLandsOnTheRightRowAfterClearingFinished() async {
        let mock = MockSFTP(tree: ["/home/user": dir([])])
        let model = FileBrowserModel(testProvider: mock, startPath: "/home/user", maxConcurrentTransfers: 1)
        // 先让三条真的跑完（.done 留在数组里）。
        for i in 0..<3 {
            model.enqueueUpload(fileName: "done\(i).bin", data: Data(count: 128))
        }
        await waitUntil { model.transfers.filter { $0.status == .done }.count == 3 }
        // 再挂一条在飞的。
        await mock.setBlockTransfers(true)
        model.enqueueUpload(fileName: "live.bin", data: Data(count: 4096))
        await waitUntil { model.transfers.contains { $0.status == .active } }
        let live = model.transfers.first { $0.status == .active }?.id
        let liveID = try! XCTUnwrap(live)

        model.clearFinishedTransfers()
        XCTAssertEqual(model.transfers.count, 1, "清完只剩在飞的那条")

        model.applyProgress(id: liveID, TransferProgress(bytesDone: 2048, bytesTotal: 4096))
        XCTAssertEqual(model.transfers.first?.id, liveID)
        XCTAssertEqual(model.transfers.first?.bytesDone, 2048)
        model.dispose()
    }
}

enum SFTPTestError: Error { case boom }
