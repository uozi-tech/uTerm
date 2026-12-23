import AppKit
import CryptoKit
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 两台 Mac 互传文件、文件夹、截图（回环）：真的 `RemoteHostServer` / 加密链路 / `RemoteMacClient` + `RemoteShareController`。
/// 两边的系统剪贴板都换成具名的，「粘贴时才取」的那块换成记录器。
@MainActor
final class RemoteShareEndToEndTests: XCTestCase {
    /// 比剪贴板轮询（0.5 s）多等两轮。
    private static let quietWait: Duration = .milliseconds(1_200)
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - 两个方向

    func test_files_copied_on_the_remote_mac_are_fetched_only_when_pasted_here() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let tree = try makeTree("项目")
        let note = try makeFile("note.txt", bytes: 5)
        rig.remote.copy([tree, note])
        let offered = await waitUntil { rig.local.promises.count == 1 }
        XCTAssertTrue(offered)
        let promise = try XCTUnwrap(rig.local.promises.first)
        XCTAssertEqual(promise.offer.items.map(\.name), ["项目", "note.txt"])
        XCTAssertEqual(promise.offer.items.map(\.kind), [.directory, .file])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(rig.received(), [], "没人粘贴之前一个字节都不取")

        let pasted = await promise.provide()
        let urls = try XCTUnwrap(pasted)
        XCTAssertEqual(urls.map(\.lastPathComponent), ["项目", "note.txt"])
        try assertSame(tree, urls[0])
        XCTAssertEqual(try Data(contentsOf: urls[1]), try Data(contentsOf: note))
        let again = await promise.provide()
        XCTAssertEqual(again, urls, "再粘贴一次用取好的那份")
        // 取完令牌就作废，拿着它再来读不到。
        let wire = try RemoteShareWire(client: rig.client)
        do {
            _ = try await wire.send(RemoteFileRequest(op: .treeManifest, path: RemoteSharePath(token: promise.offer.token).encoded), Data(), .seconds(5))
            XCTFail("令牌只能用一次")
        } catch {}

        // 那边换成文字：这一份作废，文字照常回传。
        rig.remote.copy("hello")
        let withdrawn = await waitUntil { rig.local.withdrawn == [promise.offer.token] && rig.texts == [.text("hello")] }
        XCTAssertTrue(withdrawn, "\(rig.local.withdrawn) \(rig.texts)")
    }

    /// 清空和写入之间隔了一会儿（一次拷几千个文件时常见），轮询正好看见空的：写完要照样报过来。
    func test_copy_seen_half_written_is_not_lost() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let file = try makeFile("a", bytes: 1)
        try await rig.remote.copySlowly([file], gap: .milliseconds(900))
        let offered = await waitUntil(3) { rig.local.promises.count == 1 }
        XCTAssertTrue(offered)
        try await rig.remote.dragSlowly([file], gap: .milliseconds(900))
        let dragged = await waitUntil(3) { rig.share.dragOffer != nil }
        XCTAssertTrue(dragged)
    }

    func test_paste_and_drop_push_local_files_then_press_paste_once() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let tree = try makeTree("资料")
        let big = try makeFile("big.bin", bytes: 9 * 1024 * 1024 + 7)
        rig.pasteboard.clearContents()
        rig.pasteboard.writeObjects([tree as NSURL, big as NSURL])
        let handled = try await rig.share.paste(into: rig.session)
        XCTAssertTrue(handled)
        let landed = await waitUntil { rig.remoteBoard.puts.count == 1 && rig.mac.injector.pasteKeyPresses == 1 }
        XCTAssertTrue(landed)
        let files = rig.remoteBoard.puts[0].files
        XCTAssertEqual(files.map(\.lastPathComponent), ["资料", "big.bin"])
        try assertSame(tree, files[0])
        XCTAssertEqual(try Data(contentsOf: files[1]), try Data(contentsOf: big))

        // 拖进来：先点一下落点，再粘贴。
        rig.share.drop([big], at: CGPoint(x: 0.25, y: 0.75), session: rig.session)
        let dropped = await waitUntil { rig.mac.injector.pasteKeyPresses == 2 }
        XCTAssertTrue(dropped)
        XCTAssertTrue(rig.mac.injector.all.contains(.button(.left, down: true, clickCount: 1, x: 0.25, y: 0.75, modifiers: [])))
        XCTAssertEqual(rig.status.rows.map(\.title), [])
    }

    /// 从访达拖到远程桌面画面上松手：走画布真的拖放入口，拖放信息是假的（剪贴板具名）。
    func test_dragging_files_onto_the_canvas_delivers_them() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let canvas = RemoteDesktopCanvasNSView(session: rig.session)
        defer { canvas.teardown() }
        canvas.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        canvas.layoutSubtreeIfNeeded()
        let file = try makeFile("拖进来.txt", bytes: 33)
        let info = FakeDraggingInfo(location: NSPoint(x: 320, y: 200))
        defer { info.draggingPasteboard.releaseGlobally() }
        XCTAssertEqual(canvas.draggingEntered(info), [], "没有文件的拖放不接")
        info.draggingPasteboard.writeObjects([file as NSURL])
        XCTAssertEqual(canvas.draggingEntered(info), .copy)
        XCTAssertTrue(canvas.performDragOperation(info))
        let landed = await waitUntil { rig.mac.injector.pasteKeyPresses == 1 }
        XCTAssertTrue(landed)
        XCTAssertEqual(try Data(contentsOf: rig.remoteBoard.puts[0].files[0]), try Data(contentsOf: file))
    }

    /// 独立远程窗口：代理进程经具名剪贴板交来拖进的文件，拖出时向主程序要内容。
    func test_proxy_window_drops_and_drags_go_through_the_main_app() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let channel = WindowProxyChannel(handle: FileHandle(fileDescriptor: fds[0], closeOnDealloc: true))
        let proxySide = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        defer { channel.shutdown() }
        func next() async throws -> WindowProxyWire.ShareToProxy {
            let fd = proxySide.fileDescriptor
            let frame = await Task.detached { WindowProxyWire.readFrame(fd: fd) }.value
            XCTAssertEqual(frame?.kind, .shareToProxy)
            return try JSONDecoder().decode(WindowProxyWire.ShareToProxy.self, from: try XCTUnwrap(frame?.payload))
        }

        let file = try makeFile("进.txt", bytes: 21)
        let board = NSPasteboard(name: NSPasteboard.Name("share-e2e-\(UUID().uuidString)"))
        board.clearContents()
        board.writeObjects([file as NSURL])
        RemoteWindowProxyShare.handle(.drop(board: board.name.rawValue, x: 0.5, y: 0.5, failed: 1), session: rig.session, windowID: 9, channel: channel)
        let landed = await waitUntil { rig.mac.injector.pasteKeyPresses == 1 }
        XCTAssertTrue(landed)
        XCTAssertEqual(try Data(contentsOf: rig.remoteBoard.puts[0].files[0]), try Data(contentsOf: file))
        XCTAssertEqual(rig.status.rows.count, 1, "有一个没取到，要说一声")

        RemoteWindowProxyShare.focused(rig.session, windowID: 9, channel: channel)
        rig.remote.drag([file])
        guard case .drag(let token, let names, let folders) = try await next() else { return XCTFail("该先来清单") }
        XCTAssertEqual(names, ["进.txt"])
        XCTAssertEqual(folders, [false])
        RemoteWindowProxyShare.handle(.tookDrag(token: token), session: rig.session, windowID: 9, channel: channel)
        let request = UUID()
        RemoteWindowProxyShare.handle(.fetch(requestID: request, token: token, index: 0), session: rig.session, windowID: 9, channel: channel)
        guard case .fetched(request, let path?) = try await next() else { return XCTFail("没取到") }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), try Data(contentsOf: file))
        // 别的令牌、越界的序号都给不出位置。
        for (bad, index) in [(UUID(), 0), (token, 5)] {
            RemoteWindowProxyShare.handle(.fetch(requestID: request, token: bad, index: index), session: rig.session, windowID: 9, channel: channel)
            let answer = try await next()
            XCTAssertEqual(answer, .fetched(requestID: request, path: nil))
        }
    }

    func test_drop_on_a_button_does_not_click_it() async throws {
        let rig = try await Rig(folder, dropTarget: .control(nil))
        defer { rig.stop() }
        rig.share.drop([try makeFile("a", bytes: 1)], at: CGPoint(x: 0.5, y: 0.5), session: rig.session)
        let dropped = await waitUntil { rig.mac.injector.pasteKeyPresses == 1 }
        XCTAssertTrue(dropped)
        XCTAssertFalse(rig.mac.injector.all.contains { if case .button = $0 { true } else { false } })
    }

    func test_remote_app_can_paste_what_was_copied_here_without_command_v() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        rig.share.windowActivated()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(rig.remoteBoard.promises.isEmpty, "开窗之前就在剪贴板里的不报")

        let tree = try makeTree("夹")
        rig.pasteboard.clearContents()
        rig.pasteboard.writeObjects([tree as NSURL])
        rig.share.windowActivated()
        let promised = await waitUntil { rig.remoteBoard.promises.count == 1 }
        XCTAssertTrue(promised)
        let pasted = await rig.remoteBoard.promises[0].provide()
        try assertSame(tree, try XCTUnwrap(pasted?.first))
        XCTAssertEqual(rig.mac.injector.pasteKeyPresses, 0, "是那边的 App 自己在粘贴，不能再按键")

        // 本机换成了机密内容：收回，不报。
        rig.pasteboard.clearContents()
        rig.pasteboard.setString("hunter2", forType: .string)
        rig.pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        rig.share.windowActivated()
        let withdrawn = await waitUntil { rig.remoteBoard.withdrawn.count == 1 }
        XCTAssertTrue(withdrawn)
        XCTAssertEqual(rig.remoteBoard.promises.count, 1)
    }

    func test_screenshots_cross_byte_for_byte_both_ways() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        // 5 MB 的 PNG：放不进一条粘贴消息，旧办法要压成 JPEG。
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + randomBytes(5 * 1024 * 1024)
        rig.remote.copy(image: png)
        let offered = await waitUntil { rig.local.promises.count == 1 }
        XCTAssertTrue(offered)
        let pulled = await rig.local.promises[0].provide()
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(pulled?.first)), png)

        rig.pasteboard.clearContents()
        rig.pasteboard.setData(png, forType: .png)
        let handled = try await rig.share.paste(into: rig.session)
        XCTAssertTrue(handled)
        let landed = await waitUntil { rig.remoteBoard.puts.count == 1 }
        XCTAssertTrue(landed)
        XCTAssertEqual(rig.remoteBoard.puts[0].items, [RemoteShareItem(name: "image.png", kind: .image, size: Int64(png.count), type: "public.png")])
        XCTAssertEqual(try Data(contentsOf: rig.remoteBoard.puts[0].files[0]), png)

        // 小图照旧走一条消息，不多一趟来回。
        rig.pasteboard.clearContents()
        rig.pasteboard.setData(png.prefix(1000), forType: .png)
        let small = try await rig.share.paste(into: rig.session)
        XCTAssertFalse(small)
    }

    /// uTerm 自己的终端在主线程上读剪贴板：粘贴之前先取好、改成现成的文件，否则主线程等内容、内容等主线程。
    func test_paste_into_uterm_itself_lands_the_files_first() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let file = try makeFile("a.txt", bytes: 12)
        rig.remote.copy([file])
        let offered = await waitUntil { rig.local.promises.count == 1 }
        XCTAssertTrue(offered)
        XCTAssertFalse(rig.share.needsLanding, "剪贴板里不是那一份就不管")
        rig.pasteboard.clearContents()
        rig.pasteboard.setString(rig.local.promises[0].offer.token.uuidString, forType: SharePasteboard.marker)
        XCTAssertTrue(rig.share.needsLanding)
        let landed = await rig.share.landForOwnPaste()
        XCTAssertTrue(landed)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(rig.local.puts.first?.files.first)), try Data(contentsOf: file))
        XCTAssertFalse(rig.share.needsLanding, "取好了，再按就直接粘")
    }

    func test_private_clipboard_contents_never_leave_the_remote_mac() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", SharePasteboard.marker.rawValue] {
            rig.remote.copy("secret-\(type)", tagged: type)
            try await Task.sleep(for: Self.quietWait)
        }
        XCTAssertEqual(rig.texts, [])
        XCTAssertTrue(rig.local.promises.isEmpty)
    }

    // MARK: - 拖出

    func test_remote_drag_is_offered_and_taken_over() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let file = try makeFile("拖.txt", bytes: 40)
        rig.remote.drag([file])
        let offered = await waitUntil { rig.share.dragOffer != nil }
        XCTAssertTrue(offered)
        XCTAssertTrue(rig.local.promises.isEmpty, "拖放不进剪贴板")
        let offer = try XCTUnwrap(rig.share.dragOffer)
        let channel = try XCTUnwrap(rig.session.attachment?.channel)
        let providers = rig.share.takeDrag(offer, channel: channel)
        XCTAssertEqual(providers.count, 1)
        // 那边：按 Esc 取消它自己的拖放，松开左键。
        let cancelled = await waitUntil { rig.mac.injector.all.contains(.key(code: RemoteKeyMap.Key.escape, down: true, modifiers: [])) }
        XCTAssertTrue(cancelled)
        // 本机左键抬起之后访达才来要内容。
        rig.share.dragEnded()
        let destination = folder.appendingPathComponent("out.txt")
        let failure: Error? = await withCheckedContinuation { continuation in
            providers[0].filePromiseProvider(providers[0], writePromiseTo: destination) { continuation.resume(returning: $0) }
        }
        XCTAssertNil(failure)
        XCTAssertEqual(try Data(contentsOf: destination), try Data(contentsOf: file))
        XCTAssertEqual(providers[0].filePromiseProvider(providers[0], fileNameForType: "public.text"), "拖.txt")
    }

    // MARK: - 门禁与恶意请求

    func test_tokens_only_reach_what_was_copied_and_die_with_the_clipboard_and_the_stream() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let secret = try makeFile("secret", bytes: 9)
        rig.remote.copy([try makeTree("t")])
        let offered = await waitUntil { rig.local.promises.count == 1 }
        XCTAssertTrue(offered)
        let token = rig.local.promises[0].offer.token
        let wire = try RemoteShareWire(client: rig.client)
        func refused(_ op: RemoteFileOp, _ path: String, mode: String? = nil, include: [String]? = nil, _ label: String) async {
            var request = RemoteFileRequest(op: op, path: path)
            request.length = 100
            request.writeMode = mode
            request.include = include
            do {
                _ = try await wire.send(request, Data(), .seconds(5))
                XCTFail("该拒绝：\(label)")
            } catch {}
        }
        await refused(.read, RemoteSharePath(token: token, entry: "0/../../secret").encoded, "目录穿越")
        await refused(.read, RemoteSharePath(token: token, entry: "0/逃").encoded, "指到外面的链接")
        await refused(.read, RemoteSharePath(token: token).encoded, include: ["0/a.txt", "0/逃"], "批量里夹带")
        await refused(.read, RemoteSharePath(token: UUID(), entry: "0/a.txt").encoded, "没发过的令牌")
        await refused(.write, RemoteSharePath(token: token, entry: "0/a.txt").encoded, mode: "write", "往来源里写")
        await refused(.remove, RemoteSharePath(token: token, entry: "0/a.txt").encoded, "删除")
        await refused(.read, "/.uterm-share/../" + secret.path, "令牌位置上写别的")
        XCTAssertTrue(FileManager.default.fileExists(atPath: secret.path))

        // 停了画面：令牌当场作废。
        rig.session.stop()
        let released = await waitUntil(8) { rig.local.withdrawn == [token] }
        XCTAssertTrue(released)
        await refused(.read, RemoteSharePath(token: token, entry: "0/a.txt").encoded, "停流之后")
    }

    func test_upload_cannot_escape_or_exceed_what_was_announced() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let token = try await rig.openSink([RemoteShareItem(name: "../x", kind: .directory)], total: 10)
        let wire = try RemoteShareWire(client: rig.client)
        let root = RemoteSharePath(token: token).encoded
        func apply(_ items: [RemoteFileBatchItem]) async throws {
            _ = try await wire.send(RemoteFileRequest(op: .batchApply, path: root), RemoteFileBatchCodec.encode(items), .seconds(5))
        }
        try await apply([RemoteFileBatchItem(kind: .mkdir, relativePath: "0", mode: 0o755, mtimeNanos: 0),
                         RemoteFileBatchItem(kind: .symlink, relativePath: "0/etc", mode: 0o755, mtimeNanos: 0, payload: Data("/etc".utf8))])
        for path in ["0/../../y", "1", "/tmp/y", "0//y"] {
            do {
                try await apply([RemoteFileBatchItem(kind: .writeFile, relativePath: path, mode: 0o644, mtimeNanos: 0, payload: Data("y".utf8))])
                XCTFail(path)
            } catch {}
        }
        do {
            try await apply([RemoteFileBatchItem(kind: .remove, relativePath: "0", mode: 0, mtimeNanos: 0)])
            XCTFail("不能删")
        } catch {}
        // 说好 10 字节，余量 64 MB 之外的写不进去。
        var create = RemoteFileRequest(op: .write, path: RemoteSharePath(token: token, entry: "0/big").encoded)
        create.writeMode = "create"
        _ = try await wire.send(create, Data(), .seconds(5))
        var write = create
        write.writeMode = "write"
        let piece = Data(count: 1024 * 1024)
        var accepted = 0
        do {
            for index in 0..<80 {
                write = RemoteFileRequest(op: .write, path: create.path)
                write.writeMode = "write"
                write.offset = UInt64(index * piece.count)
                _ = try await wire.send(write, piece, .seconds(5))
                accepted += 1
            }
        } catch {}
        XCTAssertLessThanOrEqual(accepted, 64)
    }

    func test_file_gate_blocks_files_but_not_screenshots() async throws {
        let rig = try await Rig(folder, filesAllowed: false)
        defer { rig.stop() }
        rig.remote.copy([try makeFile("a", bytes: 1)])
        try await Task.sleep(for: Self.quietWait)
        XCTAssertTrue(rig.local.promises.isEmpty)
        rig.pasteboard.clearContents()
        rig.pasteboard.writeObjects([try makeFile("b", bytes: 1) as NSURL])
        do {
            _ = try await rig.share.paste(into: rig.session)
            XCTFail("文件访问没开，不该收")
        } catch {}
        XCTAssertEqual(rig.mac.injector.pasteKeyPresses, 0)
        rig.remote.copy(image: Data([0x89, 0x50, 0x4E, 0x47]) + randomBytes(100))
        let offered = await waitUntil { rig.local.promises.count == 1 }
        XCTAssertTrue(offered)
        let pulled = await rig.local.promises[0].provide()
        XCTAssertNotNil(pulled)
    }

    func test_watching_only_shares_nothing() async throws {
        let rig = try await Rig(folder, watchOnly: true)
        defer { rig.stop() }
        XCTAssertNil(RemoteShareController.attached(to: rig.session))
        rig.remote.copy([try makeFile("a", bytes: 1)])
        try await Task.sleep(for: Self.quietWait)
        XCTAssertTrue(rig.local.promises.isEmpty)
        do {
            _ = try await rig.openSink([RemoteShareItem(name: "x", kind: .file)], total: 1)
            XCTFail("只看的一方不能往里放东西")
        } catch {}
    }

    // MARK: - 新老版本

    func test_old_mac_is_never_sent_the_new_message() async throws {
        let rig = try await Rig(folder, remoteSupports: false)
        defer { rig.stop() }
        XCTAssertFalse(rig.client.macFeatures.contains(RemoteFeature.desktopShare))
        XCTAssertNil(RemoteShareController.attached(to: rig.session))
        rig.remote.copy("照旧")
        let text = await waitUntil { rig.texts == [.text("照旧")] }
        XCTAssertTrue(text)
        XCTAssertEqual(rig.client.state, .connected)
    }

    func test_old_controller_and_phones_never_receive_the_new_message() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        rig.session.stop()
        rig.client.disconnect()
        let phone = Curve25519.KeyAgreement.PrivateKey(), ephemeral = Curve25519.KeyAgreement.PrivateKey(), id = UUID()
        try rig.server.trust(RemotePeer(id: id, name: "老版本", publicKey: phone.publicKey.rawRepresentation, pairedAt: Date()))
        let inbox = LockedMessages()
        let link = RemoteLink(connection: NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(rig.server.port))!,
                                                       using: RemoteLink.parameters()))
        defer { link.close() }
        link.setHandlers(onMessage: { inbox.add($0) }, onClose: { _ in })
        let features = [RemoteFeature.desktop, RemoteFeature.desktopClipboard, RemoteFeature.heartbeat, RemoteFeature.keyConfirmation]
        _ = try await link.establish(role: .initiator,
                                     hello: RemoteHello(version: RemoteConstants.protocolVersion, deviceID: id, deviceName: "老版本",
                                                        ephemeralKey: ephemeral.publicKey.rawRepresentation,
                                                        staticKey: phone.publicKey.rawRepresentation, features: features),
                                     staticKey: phone, ephemeralKey: ephemeral)
        link.send(RemoteMessage(.keyConfirm))
        let paired = await waitUntil { inbox.first(.pairing) != nil }
        XCTAssertTrue(paired)
        link.send(RemoteMessage(.desktopStart, payload: RemoteJSON.encode(
            RemoteDesktopStartRequest(requestID: UUID(), maxWidth: 1280, maxHeight: 800, codec: .hevc))))
        let started = await waitUntil { inbox.first(.desktopStarted) != nil }
        XCTAssertTrue(started)
        let channel = try XCTUnwrap(inbox.first(.desktopStarted)).channel
        let before = rig.mac.injector.all.count
        link.send(RemoteMessage(.desktopInput, channel: channel, payload: RemoteDesktopInput.move(x: 0, y: 0).encoded()))
        let moved = await waitUntil { rig.mac.injector.all.count == before + 1 }
        XCTAssertTrue(moved)
        rig.remote.copy([try makeFile("a", bytes: 1)])
        rig.remote.drag([try makeFile("b", bytes: 1)])
        try await Task.sleep(for: Self.quietWait)
        XCTAssertNil(inbox.first(.desktopShare))
        // 老版本硬发 96 也没人理。
        link.send(RemoteMessage(.desktopShare, payload: RemoteShareMessage.prepare(RemoteSharePrepare(
            requestID: UUID(), items: [RemoteShareItem(name: "x", kind: .file)], totalBytes: 1)).encoded()))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(inbox.first(.desktopShare))
    }

    // MARK: - 取消、中断

    func test_cancelled_and_interrupted_transfers_leave_no_partial_files() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let big = try makeFile("big", bytes: 300 * 1024 * 1024, random: false)
        rig.remote.copy([big])
        let offered = await waitUntil { rig.local.promises.count == 1 }
        XCTAssertTrue(offered)
        let fetch = rig.share.fetch(rig.local.promises[0].offer)
        let moving = await waitUntil { rig.status.rows.first?.progress?.snapshot.doneBytes ?? 0 > 4 << 20 }
        XCTAssertTrue(moving)
        XCTAssertFalse(rig.received().isEmpty)
        rig.status.rows.first?.cancel?()
        do {
            _ = try await fetch.value
            XCTFail("取消了")
        } catch {}
        let cleaned = await waitUntil { rig.received().isEmpty }
        XCTAssertTrue(cleaned, "\(rig.received())")
        XCTAssertTrue(rig.status.rows.allSatisfy { $0.progress == nil })

        // 传到一半断线：两头都不留。
        rig.pasteboard.clearContents()
        rig.pasteboard.writeObjects([big as NSURL])
        var token: UUID?
        let forward = rig.client.onShare
        rig.client.onShare = { message in
            if case .prepared(_, let value, _) = message { token = value }
            forward?(message)
        }
        let push = Task { try await rig.share.paste(into: rig.session) }
        let pushing = await waitUntil { rig.status.rows.first?.progress?.snapshot.doneBytes ?? 0 > 4 << 20 }
        XCTAssertTrue(pushing)
        let partial = RemoteShareHost.defaultFolder.appendingPathComponent("\(try XCTUnwrap(token).uuidString).partial").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial))
        rig.client.disconnect()
        do {
            _ = try await push.value
            XCTFail("断线了")
        } catch {}
        let gone = await waitUntil(10) { !FileManager.default.fileExists(atPath: partial) }
        XCTAssertTrue(gone, "对端没有清掉写了一半的")
        XCTAssertEqual(rig.mac.injector.pasteKeyPresses, 0)
    }

    // MARK: - 复审发现的问题

    /// 切到远程窗口时记下的清单，到那边真来取时少了一个文件：不能把别的内容安到它名下，也不能悄悄少一个。
    func test_file_deleted_after_copying_here_is_reported_not_mislabelled() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let files = try ["甲.txt", "乙.txt", "丙.txt"].map { try makeFile($0, bytes: 10) }
        rig.pasteboard.clearContents()
        rig.pasteboard.writeObjects(files.map { $0 as NSURL })
        rig.share.windowActivated()
        let promised = await waitUntil { rig.remoteBoard.promises.count == 1 }
        XCTAssertTrue(promised)
        try FileManager.default.removeItem(at: files[1])
        let pasted = await rig.remoteBoard.promises[0].provide()
        XCTAssertNil(pasted)
        XCTAssertTrue(rig.status.rows.contains { $0.title.contains("乙.txt") }, "\(rig.status.rows.map(\.title))")

        // 直接按 ⌘V 也一样。
        do {
            _ = try await rig.share.paste(into: rig.session)
            XCTFail("少了一个文件，该说出来")
        } catch {
            XCTAssertTrue(RemoteShareFailure.message(error).contains("乙.txt"), RemoteShareFailure.message(error))
        }
        XCTAssertTrue(rig.remoteBoard.puts.isEmpty)
    }

    func test_file_deleted_on_the_remote_mac_after_the_offer_is_reported() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let files = try ["甲.txt", "乙.txt", "丙.txt"].map { try makeFile($0, bytes: 10) }
        rig.remote.copy(files)
        let offered = await waitUntil { rig.local.promises.count == 1 }
        XCTAssertTrue(offered)
        let second = try Data(contentsOf: files[1])
        try FileManager.default.removeItem(at: files[1])
        let pulled = await rig.local.promises[0].provide()
        XCTAssertNil(pulled)
        XCTAssertTrue(rig.status.rows.contains { $0.title.contains("乙.txt") }, "\(rig.status.rows.map(\.title))")
        XCTAssertEqual(rig.received(), [])
        // 放回去再粘贴：令牌还在，能重来。
        try second.write(to: files[1])
        let again = await rig.local.promises[0].provide()
        XCTAssertEqual(try again?.map { try Data(contentsOf: $0) }, try files.map { try Data(contentsOf: $0) })
    }

    /// 传到一半流重开了（换尺寸、网络抖动）：通道号变了，照样要粘贴。
    func test_stream_reopened_midway_still_pastes() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let big = try makeFile("big", bytes: 200 * 1024 * 1024, random: false)
        rig.pasteboard.clearContents()
        rig.pasteboard.writeObjects([big as NSURL])
        let before = rig.session.attachment?.channel
        let push = Task { try await rig.share.paste(into: rig.session) }
        let moving = await waitUntil { rig.status.rows.first?.progress?.snapshot.doneBytes ?? 0 > 4 << 20 }
        XCTAssertTrue(moving)
        rig.session.stop()
        await rig.session.start()
        XCTAssertNotEqual(rig.session.attachment?.channel, before)
        let handled = try await push.value
        XCTAssertTrue(handled)
        let landed = await waitUntil { rig.remoteBoard.puts.count == 1 && rig.mac.injector.pasteKeyPresses == 1 }
        XCTAssertTrue(landed, "文件传完了却没有粘贴")
    }

    func test_commit_without_a_picture_says_so_and_keeps_the_files() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let token = try await rig.openSink([RemoteShareItem(name: "x", kind: .file)], total: 1)
        let wire = try RemoteShareWire(client: rig.client)
        _ = try await wire.send(RemoteFileRequest(op: .batchApply, path: RemoteSharePath(token: token).encoded), RemoteFileBatchCodec.encode([
            RemoteFileBatchItem(kind: .writeFile, relativePath: "0", mode: 0o644, mtimeNanos: 0, payload: Data("x".utf8))]), .seconds(5))
        rig.client.link?.send(RemoteMessage(.desktopShare, channel: 999, payload: RemoteShareMessage.commit(
            RemoteShareCommit(token: token, action: .paste)).encoded()))
        let told = await waitUntil { !rig.status.rows.isEmpty }
        XCTAssertTrue(told, "没粘贴成，要让用户知道")
        XCTAssertEqual(rig.remoteBoard.puts.count, 1, "内容留在那台 Mac 的剪贴板里")
        XCTAssertEqual(rig.mac.injector.pasteKeyPresses, 0)
    }

    func test_offers_are_ignored_when_no_picture_is_being_controlled() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        rig.session.stop()
        let offer = RemoteShareOffer(token: UUID(), origin: .clipboard, items: [RemoteShareItem(name: "a", kind: .file)])
        rig.client.onShare?(.offer(offer))
        rig.client.onShare?(.offer(RemoteShareOffer(token: UUID(), origin: .drag, items: offer.items)))
        XCTAssertTrue(rig.local.promises.isEmpty, "没在控制它，不能动本机剪贴板")
        XCTAssertNil(rig.share.dragOffer)
    }

    /// 截图先取回来备着，但有上限：超过的等真粘贴时再取，那时有进度条、能取消。
    func test_prefetch_is_capped_and_a_real_paste_is_not() async throws {
        let rig = try await Rig(folder, prefetchLimit: 1024 * 1024)
        defer { rig.stop() }
        let png = Data([0x89, 0x50, 0x4E, 0x47]) + randomBytes(3 * 1024 * 1024)
        rig.remote.copy(image: png)
        let offered = await waitUntil { rig.local.promises.count == 1 }
        XCTAssertTrue(offered)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(rig.received(), [], "超过上限的不自动取")
        XCTAssertEqual(rig.status.rows.count, 0, "自己先取的没成，不打扰用户")
        let pulled = await rig.local.promises[0].provide()
        XCTAssertEqual(try pulled?.first.map { try Data(contentsOf: $0) }, png)
    }

    /// 先取着的时候用户按了粘贴：换成有进度条、能取消、不限大小。
    func test_paste_during_prefetch_takes_it_over() async throws {
        let rig = try await Rig(folder, prefetchLimit: 1024 * 1024)
        defer { rig.stop() }
        let png = Data([0x89, 0x50, 0x4E, 0x47]) + randomBytes(3 * 1024 * 1024)
        rig.remote.copy(image: png)
        let offered = await waitUntil { rig.local.promises.count == 1 }
        XCTAssertTrue(offered)
        let offer = rig.local.promises[0].offer
        _ = rig.share.fetch(offer, prefetch: true)
        let urls = try await rig.share.fetch(offer).value
        XCTAssertEqual(try Data(contentsOf: urls[0]), png)
        XCTAssertTrue(rig.status.rows.isEmpty, "取完进度条要收掉")
    }

    /// 中途被拒时报出来的是对端给的原因，不是「已取消」（那样提示条上什么都不说）。
    func test_refusal_midway_surfaces_the_real_reason() async throws {
        let source = try XCTUnwrap(RemoteShareSource(urls: [try makeFile("big", bytes: 60 << 20, random: false)]))
        let writes = Counter()
        let wire = RemoteShareWire(send: { request, _, _ in
            if request.writeMode == "write" {
                try await Task.sleep(for: .milliseconds(20))
                if writes.next() > 10 { throw RemoteFileError(.tooLarge, "超额") }
            }
            return (RemoteFileReply(id: request.id), Data())
        })
        do {
            _ = try await RemoteShareTransfer.upload(source, wire: wire, progress: RemoteShareProgress()) { _ in UUID() }
            XCTFail("该失败")
        } catch {
            XCTAssertEqual((error as? RemoteFileError)?.message, "超额", "\(error)")
        }
    }

    /// 新拷贝的东西报不过去：那边剪贴板上的旧一份必须先收回，不然粘出来的是上一次的文件。
    func test_new_copy_that_cannot_be_offered_withdraws_the_old_one() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        func offer() async throws -> UUID {
            let count = rig.remoteBoard.promises.count
            rig.pasteboard.clearContents()
            rig.pasteboard.writeObjects([try makeFile("ok-\(count)", bytes: 1) as NSURL])
            rig.share.windowActivated()
            let promised = await waitUntil { rig.remoteBoard.promises.count == count + 1 }
            XCTAssertTrue(promised)
            return rig.remoteBoard.promises[count].offer.token
        }
        // 刚拷贝就删了。
        var old = try await offer()
        let gone = try makeFile("没了.txt", bytes: 1)
        rig.pasteboard.clearContents()
        rig.pasteboard.writeObjects([gone as NSURL])
        try FileManager.default.removeItem(at: gone)
        rig.share.windowActivated()
        var withdrawn = await waitUntil { rig.remoteBoard.withdrawn.last == old }
        XCTAssertTrue(withdrawn)
        let told = await waitUntil { rig.status.rows.contains { $0.title.contains("没了.txt") } }
        XCTAssertTrue(told, "\(rig.status.rows.map(\.title))")

        // 一次选得太多。
        old = try await offer()
        let one = try makeFile("many", bytes: 1)
        rig.pasteboard.clearContents()
        rig.pasteboard.writeObjects((0...RemoteShareOffer.maxItems).map { _ in one as NSURL })
        rig.share.windowActivated()
        withdrawn = await waitUntil(20) { rig.remoteBoard.withdrawn.last == old }
        XCTAssertTrue(withdrawn)
        let explained = await waitUntil(20) { rig.status.rows.contains { $0.title.contains("10") && $0.title.contains("最多") } }
        XCTAssertTrue(explained, "\(rig.status.rows.map(\.title))")
        XCTAssertEqual(rig.remoteBoard.promises.count, 2)
    }

    /// 选中的东西里有个早就失效的符号链接：跳过它、说一声，其余照送。
    func test_broken_symlink_in_the_selection_is_skipped_with_a_note() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let good = try makeFile("好.txt", bytes: 3)
        let broken = folder.appendingPathComponent("坏链接")
        try FileManager.default.createSymbolicLink(atPath: broken.path, withDestinationPath: "/nonexistent/x")
        rig.pasteboard.clearContents()
        rig.pasteboard.writeObjects([broken as NSURL, good as NSURL])
        let handled = try await rig.share.paste(into: rig.session)
        XCTAssertTrue(handled)
        let landed = await waitUntil { rig.remoteBoard.puts.first?.files.map(\.lastPathComponent) == ["好.txt"] }
        XCTAssertTrue(landed)
        XCTAssertTrue(rig.status.rows.contains { $0.progress == nil }, "要说一声少了几个")

        // 那边自己来取也一样：名字和内容对得上。
        rig.share.windowActivated()
        let promised = await waitUntil { rig.remoteBoard.promises.count == 1 }
        XCTAssertTrue(promised)
        XCTAssertEqual(rig.remoteBoard.promises.first?.offer.items.map(\.name), ["好.txt"])
        let pasted = await rig.remoteBoard.promises.first?.provide()
        XCTAssertEqual(pasted?.map(\.lastPathComponent), ["好.txt"])
    }

    /// 连着来的截图：没人用过的上一张要删掉，不能一张张攒满磁盘。用过的留着。
    func test_unused_prefetched_images_are_deleted_when_the_next_arrives() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        for index in 0..<3 {
            rig.remote.copy(image: Data([0x89, 0x50, 0x4E, 0x47]) + randomBytes(200_000))
            let fetched = await waitUntil {
                rig.local.promises.count == index + 1 && rig.received().contains { !$0.hasSuffix(".partial") }
            }
            XCTAssertTrue(fetched)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(rig.received().count, 1, "第 \(index + 1) 张之后只该留一张")
        }
        let used = await rig.local.promises[2].provide()
        rig.remote.copy("文字")
        let withdrawn = await waitUntil { rig.local.withdrawn.count == 1 }
        XCTAssertTrue(withdrawn)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(used?.first).path), "粘贴过的不能删")
    }

    /// 传完了、在等流重开的那一小会儿点取消：也要算数。
    func test_cancel_while_waiting_for_the_stream_is_honoured() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        rig.mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 900, height: 600))]
        await rig.session.switchWindow(to: 42, fit: CGSize(width: 800, height: 500))
        let streaming = await waitUntil { rig.session.attachment != nil }
        XCTAssertTrue(streaming)
        let file = try makeFile("big", bytes: 60 << 20, random: false)
        rig.pasteboard.clearContents()
        rig.pasteboard.writeObjects([file as NSURL])
        let push = Task { try await rig.share.paste(into: rig.session) }
        let moving = await waitUntil { rig.status.rows.first?.progress?.snapshot.doneBytes ?? 0 > 1 << 20 }
        XCTAssertTrue(moving)
        rig.session.stop()
        rig.mac.fitDelay = .seconds(2)
        let reopening = Task { await rig.session.start() }
        let row = try XCTUnwrap(rig.status.rows.first)
        let sent = await waitUntil(10) { row.progress?.snapshot.fraction == 1 }
        XCTAssertTrue(sent)
        XCTAssertNil(rig.session.attachment, "流还没开好，正在等")
        try await Task.sleep(for: .milliseconds(100))
        row.cancel?()
        do {
            _ = try await push.value
            XCTFail("取消了")
        } catch {}
        await reopening.value
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(rig.remoteBoard.puts.isEmpty)
        XCTAssertEqual(rig.mac.injector.pasteKeyPresses, 0)
    }

    /// 拖放途中切到了虚拟扩展屏：落点是按原来那块屏算的，不能放到新的屏上。
    func test_drop_does_not_land_on_a_virtual_display_switched_to_midway() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        try XCTSkipUnless(rig.session.supportsVirtualDisplay)
        let file = try makeFile("big", bytes: 100 << 20, random: false)
        rig.share.drop([file], at: CGPoint(x: 0.5, y: 0.5), session: rig.session)
        let moving = await waitUntil { rig.status.rows.first?.progress?.snapshot.doneBytes ?? 0 > 1 << 20 }
        XCTAssertTrue(moving)
        await rig.session.switchToVirtualDisplay()
        XCTAssertEqual(rig.session.state, .streaming)
        let landed = await waitUntil(10) { rig.remoteBoard.puts.count == 1 }
        XCTAssertTrue(landed)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(rig.mac.injector.pasteKeyPresses, 0)
    }

    /// 窗口还给那台 Mac 之后留下的「别再动它」标记，不能管到之后重新打开的那一路。
    func test_reopened_window_can_be_resized_again() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        rig.mac.windows = [(id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 900, height: 600))]
        let connection = try XCTUnwrap(rig.server.connections.values.first)
        connection.suppressedRestoreWindowIDs.insert(42)
        await rig.session.switchWindow(to: 42)
        let showing = await waitUntil { rig.session.state == .streaming && !rig.session.awaitingFirstFrame }
        XCTAssertTrue(showing)
        await rig.session.refitWindow(to: CGSize(width: 700, height: 500), allowInitialFit: true)
        let fitted = await waitUntil { rig.mac.fittedWindows.contains { $0.0 == 42 && $0.1 == CGSize(width: 700, height: 500) } }
        XCTAssertTrue(fitted, "改尺寸被悄悄丢掉了")
    }

    /// 清单和当初报的对不上（多出一样、图片变成目录、少了一样）：不收。
    func test_manifest_must_match_what_was_offered() async throws {
        let image = [RemoteShareItem(name: "image.png", kind: .image, type: "public.png")]
        func entry(_ path: String, _ kind: RemoteShareEntry.Kind) throws -> RemoteShareEntry {
            RemoteShareEntry(path: try RemoteShareEntryPath(decoding: path), kind: kind)
        }
        for manifest in [[try entry("0", .directory)], [try entry("0", .file), try entry("1", .file)], [],
                         [try entry("0", .file), try entry("0/x", .file)], [try entry("0", .file), try entry("0", .file)]] {
            let wire = RemoteShareWire(send: { request, _, _ in
                var reply = RemoteFileReply(id: request.id)
                reply.count = manifest.count
                return (reply, RemoteFileBatchCodec.encode(manifest.map(\.batchItem)))
            })
            do {
                _ = try await RemoteShareTransfer.download(token: UUID(), items: image, wire: wire, into: folder.appendingPathComponent("in"),
                                                           progress: RemoteShareProgress())
                XCTFail("\(manifest.map(\.path.encoded))")
            } catch {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("in").path))
    }

    /// 开窗之后还没切走过、也没按过 ⌘V，那台 Mac 上就拷贝了：控制器这时必须已经在收了。
    func test_canvas_starts_listening_as_soon_as_it_can_control() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        rig.client.shareController = nil
        let canvas = RemoteDesktopCanvasNSView(session: rig.session)
        defer { canvas.teardown() }
        canvas.update(canControl: true)
        XCTAssertNotNil(rig.client.shareController)
    }

    /// 关了「允许打开本机终端」（文件门禁）：下一条请求就要被拒，在传的停下，图片不受影响。
    func test_closing_the_file_gate_stops_transfers_at_once() async throws {
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let big = try makeFile("big", bytes: 300 * 1024 * 1024, random: false)
        rig.remote.copy([big])
        let offered = await waitUntil { rig.local.promises.count == 1 }
        XCTAssertTrue(offered)
        let offer = rig.local.promises[0].offer
        let wire = try RemoteShareWire(client: rig.client)
        var request = RemoteFileRequest(op: .read, path: RemoteSharePath(token: offer.token, entry: "0").encoded)
        request.length = 16
        _ = try await wire.send(request, Data(), .seconds(5))
        let fetch = rig.share.fetch(offer)
        let moving = await waitUntil { rig.status.rows.first?.progress?.snapshot.doneBytes ?? 0 > 4 << 20 }
        XCTAssertTrue(moving)
        rig.server.fileAccess = .unavailable
        rig.server.desktopSettingsChanged()
        do {
            _ = try await wire.send(RemoteFileRequest(op: .treeManifest, path: RemoteSharePath(token: offer.token).encoded), Data(), .seconds(5))
            XCTFail("门禁关了之后第一条请求就该被拒")
        } catch {}
        do {
            _ = try await fetch.value
            XCTFail("在传的也要停")
        } catch {}
        let withdrawn = await waitUntil { rig.local.withdrawn == [offer.token] && rig.received().isEmpty }
        XCTAssertTrue(withdrawn, "\(rig.received())")
    }

    // MARK: - 直传

    func test_large_files_use_the_bulk_path_and_fall_back_midway() async throws {
        let bytes = Int(RemoteShareTransfer.bulkSegmentBytes) + 3 * 1024 * 1024 + 5
        let big = try makeFile("big", bytes: bytes, random: false)
        let source = try XCTUnwrap(RemoteShareSource(urls: [big]))
        let sent = Counter(), pieces = Counter()
        // 第一段直传成功，第二段说「断了」：剩下的改走普通通道，内容照样对得上。
        let wire = RemoteShareWire(send: { request, _, _ in
            switch request.op {
            case .treeManifest:
                let items = try source.entries().map(\.batchItem)
                var reply = RemoteFileReply(id: request.id)
                reply.count = items.count
                return (reply, RemoteFileBatchCodec.encode(items))
            default:
                _ = pieces.next()
                return (RemoteFileReply(id: request.id),
                        try source.piece(RemoteShareEntryPath(index: 0), offset: Int64(request.offset ?? 0), length: request.length ?? 0))
            }
        }, bulkDownload: { _, fd, offset, length in
            guard sent.next() == 1 else { return false }
            guard let data = try? source.piece(RemoteShareEntryPath(index: 0), offset: Int64(offset), length: Int(length)) else { return false }
            return data.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, off_t(offset)) } == data.count
        })
        let result = try await RemoteShareTransfer.download(token: UUID(), items: [RemoteShareItem(name: "big", kind: .file)], wire: wire,
                                                            into: folder.appendingPathComponent("in"), progress: RemoteShareProgress())
        XCTAssertEqual(sent.value, 2)
        XCTAssertEqual(pieces.value, 4)
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: big.path, andPath: result.urls[0].path))
    }

    // MARK: - 探针（TEST_RUNNER_UTERM_MEASURE=1）

    func test_measure_loopback_throughput_and_main_thread() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UTERM_MEASURE"] == "1", "测量用例")
        let rig = try await Rig(folder)
        defer { rig.stop() }
        let many = folder.appendingPathComponent("many")
        try FileManager.default.createDirectory(at: many, withIntermediateDirectories: true)
        for index in 0..<5_000 { try randomBytes(4096).write(to: many.appendingPathComponent("\(index)")) }
        let tree = folder.appendingPathComponent("tree")
        for index in 0..<600 {
            let place = tree.appendingPathComponent("d\(index / 20)/s\(index)")
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            for file in 0..<5 { try randomBytes(file == 4 ? 200_000 : 6_000).write(to: place.appendingPathComponent("f\(file)")) }
        }
        // 对照：一个文件一次往返。
        let wire = try RemoteShareWire(client: rig.client)
        rig.remote.copy([many])
        let ready = await waitUntil { rig.local.promises.count == 1 }
        XCTAssertTrue(ready)
        let token = rig.local.promises[0].offer.token
        report("取", "4 KB 文件，逐个往返（对照，500 个）", 500 * 4096, try await measure {
            for index in 0..<500 {
                var request = RemoteFileRequest(op: .read, path: RemoteSharePath(token: token, entry: "0/\(index)").encoded)
                request.length = 4096
                _ = try await wire.send(request, Data(), nil)
            }
        })
        let big = try makeFile("big", bytes: 1 << 30)
        let cases: [(String, [URL])] = [
            ("5000 个 4 KB 文件", try FileManager.default.contentsOfDirectory(at: many, includingPropertiesForKeys: nil)),
            ("目录 630 夹 3000 文件", [tree]), ("1 GB 单个文件", [big]),
        ]
        for (name, urls) in cases {
            let source = try XCTUnwrap(RemoteShareSource(urls: urls))
            let total = try source.entries().reduce(0) { $0 + $1.size }
            let before = rig.local.promises.count
            rig.remote.copy(urls)
            let offered = await waitUntil(10) { rig.local.promises.count == before + 1 }
            XCTAssertTrue(offered)
            report("取", name, total, try await measure { _ = try await rig.share.fetch(rig.local.promises[before].offer).value })
            rig.pasteboard.clearContents()
            rig.pasteboard.writeObjects(urls.map { $0 as NSURL })
            let puts = rig.remoteBoard.puts.count
            report("推", name, total, try await measure {
                _ = try await rig.share.paste(into: rig.session)
                _ = await self.waitUntil(20) { rig.remoteBoard.puts.count == puts + 1 }
            })
        }
    }

    private func measure(_ work: () async throws -> Void) async throws -> (seconds: Double, longest: Double, mainCPU: Double) {
        let beats = MainBeats()
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), started = DispatchTime.now().uptimeNanoseconds
        try await work()
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
        return (seconds, beats.stop(), Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu) / 1e9 / seconds)
    }

    private func report(_ way: String, _ name: String, _ total: Int64, _ result: (seconds: Double, longest: Double, mainCPU: Double)) {
        print(String(format: "SHARE-PROBE %@ %@：%.1f MB %.2f s %.0f MB/s，主线程最长一次没空 %.0f ms，主线程 CPU %.1f%%", way, name,
                     Double(total) / 1e6, result.seconds, Double(total) / 1e6 / result.seconds, result.longest * 1000, result.mainCPU * 100))
    }

    // MARK: - 夹具

    private func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, count) }
        return data
    }

    private func makeFile(_ name: String, bytes: Int, random: Bool = true) throws -> URL {
        let url = folder.appendingPathComponent(name)
        if random {
            try randomBytes(bytes).write(to: url)
        } else {
            FileManager.default.createFile(atPath: url.path, contents: Data("head".utf8))
            XCTAssertEqual(truncate(url.path, off_t(bytes)), 0)
        }
        return url
    }

    /// 有空文件、只读目录、可执行位、里外两种符号链接、一个够大的文件。
    private func makeTree(_ name: String) throws -> URL {
        let root = folder.appendingPathComponent(name)
        let files = FileManager.default
        try files.createDirectory(at: root.appendingPathComponent("子/空"), withIntermediateDirectories: true)
        try randomBytes(100).write(to: root.appendingPathComponent("a.txt"))
        try Data().write(to: root.appendingPathComponent("子/empty"))
        try randomBytes(5000).write(to: root.appendingPathComponent("子/run.sh"))
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("子/run.sh").path)
        try randomBytes(5 * 1024 * 1024 + 1).write(to: root.appendingPathComponent("子/large.bin"))
        try files.createSymbolicLink(atPath: root.appendingPathComponent("里").path, withDestinationPath: "子/run.sh")
        try files.createSymbolicLink(atPath: root.appendingPathComponent("逃").path, withDestinationPath: "/etc/hosts")
        for index in 0..<600 { try randomBytes(index).write(to: root.appendingPathComponent("子/\(index)")) }
        return root
    }

    private func assertSame(_ original: URL, _ copy: URL, line: UInt = #line) throws {
        func listing(_ root: URL) throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted() }
        // 指到外面的链接不带。
        XCTAssertEqual(try listing(copy), try listing(original).filter { $0 != "逃" }, line: line)
        for path in try listing(copy) {
            let a = original.appendingPathComponent(path).path, b = copy.appendingPathComponent(path).path
            var before = stat(), after = stat()
            XCTAssertEqual(lstat(a, &before), 0)
            XCTAssertEqual(lstat(b, &after), 0)
            XCTAssertEqual(before.st_mode, after.st_mode, path, line: line)
            guard before.st_mode & S_IFMT == S_IFREG else { continue }
            XCTAssertEqual(before.st_mtimespec.tv_sec, after.st_mtimespec.tv_sec, path, line: line)
            XCTAssertTrue(FileManager.default.contentsEqual(atPath: a, andPath: b), path, line: line)
        }
    }

    fileprivate func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

/// 一对连好的 Mac：`remote` 是被控的那台的剪贴板，`pasteboard` 是本机的。
@MainActor
private final class Rig {
    let mac = FakeDesktopMac()
    let remote = BoardClipboard()
    let remoteBoard = RecordingShareBoard()
    let local = RecordingShareBoard()
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("share-e2e-\(UUID().uuidString)"))
    let status = RemoteShareStatus()
    let server: RemoteHostServer
    let client: RemoteMacClient
    let session: RemoteDesktopSession
    let share: RemoteShareController
    private let landing: URL
    private(set) var texts: [RemoteDesktopClipboard] = []

    init(_ folder: URL, remoteSupports: Bool = true, filesAllowed: Bool = true, watchOnly: Bool = false,
         dropTarget: RemoteShareDropTarget = .content,
         prefetchLimit: Int64 = RemoteShareController.prefetchLimit) async throws {
        landing = folder.appendingPathComponent("landing")
        var environment = mac.environment()
        environment.clipboard = remote
        environment.shareBoard = remoteSupports ? remoteBoard : nil
        environment.dropTarget = { _, _ in dropTarget }
        environment.acquireVirtualDisplay = { [mac] _, _, _, _ in
            mac.hasSecondDisplay = true
            return mac.secondDisplay.id
        }
        server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                  identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                  localName: "测试 Mac", localID: UUID(), advertises: false, desktopEnvironment: environment)
        server.fileAccess = RemoteFileAccess(refusal: { _ in filesAllowed ? nil : RemoteFileError(.disabled, "off") }, perform: { payload in
            RemoteFileCodec.packReply(.failure(RemoteFileCodec.requestID(of: payload) ?? UUID(), RemoteFileError(.notFound, "none")),
                                      compress: false)
        })
        server.start()
        for _ in 0..<500 where server.port == nil { try await Task.sleep(for: .milliseconds(10)) }
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        client = RemoteMacClient(macName: "测试 Mac",
                                 endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                 identity: identity)
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        session = RemoteDesktopSession(client: client, maxWidth: 1280, maxHeight: 800)
        share = RemoteShareController(client: client, board: local, pasteboard: pasteboard, folder: landing, status: status,
                                      prefetchLimit: prefetchLimit)
        session.onClipboard = { [weak self] in self?.texts.append($0) }
        if watchOnly { session.setWatchOnly(true) }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        guard !watchOnly else { return }
        _ = RemoteShareController.attached(to: session)
        // 有过第一次操作之后那边才开始看剪贴板。
        session.send(.move(x: 0.5, y: 0.5))
        for _ in 0..<500 where mac.injector.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
    }

    func stop() {
        session.stop()
        client.disconnect()
        server.stop()
        pasteboard.releaseGlobally()
        remote.release()
    }

    /// 暂存目录里现在有什么。
    func received() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: landing.path)) ?? [] }

    /// 绕过控制器，直接向那边要一个暂存目录。
    func openSink(_ items: [RemoteShareItem], total: Int64) async throws -> UUID {
        let id = UUID()
        var answer: (UUID?, String?)?
        let forward = client.onShare
        client.onShare = { message in
            if case .prepared(id, let token, let error) = message { answer = (token, error) } else { forward?(message) }
        }
        client.link?.send(RemoteMessage(.desktopShare, payload: RemoteShareMessage.prepare(
            RemoteSharePrepare(requestID: id, items: items, totalBytes: total)).encoded()))
        for _ in 0..<300 where answer == nil { try await Task.sleep(for: .milliseconds(10)) }
        client.onShare = forward
        guard let token = answer?.0 else { throw RemoteFileError(.disabled, answer?.1 ?? "没有回应") }
        return token
    }
}

/// 被控那台的剪贴板与拖放剪贴板：具名的，读法和真的一样。
private nonisolated final class BoardClipboard: RemoteDesktopClipboardSource, @unchecked Sendable {
    private let name = NSPasteboard.Name("share-remote-\(UUID().uuidString)")
    private let dragName = NSPasteboard.Name("share-drag-\(UUID().uuidString)")
    private var board: NSPasteboard { NSPasteboard(name: name) }
    private var dragBoard: NSPasteboard { NSPasteboard(name: dragName) }

    var changeCount: Int { board.changeCount }
    func text() -> String? { board.string(forType: .string) }
    func share() -> RemoteShareContent? { RemoteShareClipboard.content(of: board) }
    var isShareable: Bool { RemoteShareClipboard.isShareable(types: board.types?.map(\.rawValue) ?? []) }
    var isEmpty: Bool { board.types?.isEmpty ?? true }
    var dragChangeCount: Int { dragBoard.changeCount }
    var dragIsEmpty: Bool { dragBoard.types?.isEmpty ?? true }
    func dragged() -> RemoteShareContent? { RemoteShareClipboard.content(of: dragBoard) }

    func copy(_ urls: [URL]) {
        board.clearContents()
        board.writeObjects(urls.map { $0 as NSURL })
    }

    func copySlowly(_ urls: [URL], gap: Duration) async throws {
        board.clearContents()
        try await Task.sleep(for: gap)
        board.writeObjects(urls.map { $0 as NSURL })
    }

    func dragSlowly(_ urls: [URL], gap: Duration) async throws {
        dragBoard.clearContents()
        try await Task.sleep(for: gap)
        dragBoard.writeObjects(urls.map { $0 as NSURL })
    }

    func copy(_ text: String, tagged type: String? = nil) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if let type { item.setString("1", forType: NSPasteboard.PasteboardType(type)) }
        board.clearContents()
        board.writeObjects([item])
    }

    func copy(image: Data) {
        board.clearContents()
        board.setData(image, forType: .png)
    }

    func drag(_ urls: [URL]) {
        dragBoard.clearContents()
        dragBoard.writeObjects(urls.map { $0 as NSURL })
    }

    func release() {
        board.releaseGlobally()
        dragBoard.releaseGlobally()
    }
}

@MainActor
private final class RecordingShareBoard: RemoteShareBoard {
    var promises: [(offer: RemoteShareOffer, provide: @MainActor () async -> [URL]?)] = []
    var withdrawn: [UUID] = []
    var puts: [(items: [RemoteShareItem], files: [URL])] = []

    func promise(_ offer: RemoteShareOffer, provide: @escaping @MainActor () async -> [URL]?,
                 finished: @escaping @MainActor (Bool) -> Void) {
        promises.append((offer, provide))
    }

    func put(_ contents: RemoteClipboardContents, token: UUID) {}
    var changeCount: Int { 0 }
    var types: [String] { [] }

    func withdraw(_ token: UUID) { withdrawn.append(token) }
    func put(_ items: [RemoteShareItem], files: [URL], token: UUID) { puts.append((items, files)) }
}

/// 一次假的拖放：只给位置和（具名的）剪贴板。
@MainActor
private final class FakeDraggingInfo: NSObject, @MainActor NSDraggingInfo {
    let draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("share-drop-\(UUID().uuidString)"))
    let draggingLocation: NSPoint
    init(location: NSPoint) {
        draggingLocation = location
        draggingPasteboard.clearContents()
    }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

private nonisolated final class LockedMessages: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [RemoteMessage] = []
    func add(_ message: RemoteMessage) { lock.withLock { messages.append(message) } }
    func first(_ kind: RemoteMessage.Kind) -> RemoteMessage? { lock.withLock { messages.first { $0.kind == kind } } }
}

private nonisolated final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func next() -> Int { lock.withLock { count += 1; return count } }
}
