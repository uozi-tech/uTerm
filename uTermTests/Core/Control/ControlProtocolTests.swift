import XCTest
@testable import uTerm

/// 协议层的契约测试。四条：Codable 往返、socket 路径长度、rawValue 是 kebab-case、
/// 每个动作都有明确归组。后面几个 Wave 都会往协议里加动作，这几条是防漂移的闸。
final class ControlProtocolTests: XCTestCase {

    // MARK: Codable 往返

    func testRequestRoundTripsThroughJSON() throws {
        let request = ControlRequest(
            id: "req-1",
            action: .run,
            host: "prod-web",
            hosts: ["a", "b"],
            command: "uptime",
            args: ["uptime", "-p"],
            timeoutSeconds: 30,
            maxLines: 50,
            maxBytes: 8_000,
            path: "/etc/hosts",
            newPath: "/etc/hosts.bak",
            mode: "644",
            force: true,
            ranges: [ControlByteRange(offset: 8_388_608, length: 65_536)],
            parallel: 12,
            rule: "tunnel-1",
            terminal: "AB12",
            lines: 40,
            text: "ls -la",
            enter: true,
            fingerprint: "SHA256:abc",
            name: "重启 nginx"
        )
        let data = try JSONEncoder().encode(request)
        let decoded = try ControlProtocol.decodeRequest(data)
        XCTAssertEqual(decoded, request)
    }

    /// 续传的区间表与并行数：线上形状就是 utermctl 发的那样（缺省都是 nil）。
    func testRequestDecodesTransferFields() throws {
        let data = Data(#"{"action":"sftp-get","path":"/tmp/x","parallel":4,"ranges":[{"offset":33554432,"length":1024}]}"#.utf8)
        let decoded = try ControlProtocol.decodeRequest(data)
        XCTAssertEqual(decoded.action, .sftpGet)
        XCTAssertEqual(decoded.parallel, 4)
        XCTAssertEqual(decoded.ranges, [ControlByteRange(offset: 33_554_432, length: 1024)])
        XCTAssertNil(decoded.force)
    }

    /// 进度行的线上形状：客户端认 `event == "progress"`，续传账靠 `done`。
    func testProgressEventWireShape() throws {
        let event = ControlProgressEvent(bytes: 10, totalBytes: 100,
                                         done: [ControlByteRange(offset: 0, length: 10)])
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        XCTAssertEqual(object["event"] as? String, "progress")
        XCTAssertEqual(object["bytes"] as? Int, 10)
        XCTAssertEqual(object["totalBytes"] as? Int, 100)
        let done = try XCTUnwrap(object["done"] as? [[String: Any]])
        XCTAssertEqual(done.first?["offset"] as? Int, 0)
        XCTAssertEqual(done.first?["length"] as? Int, 10)
    }

    /// `sftp-put` 的三档写入模式与 `SFTPWriteMode` 的 rawValue 逐字一致 ——
    /// 客户端按这些字符串发，改名会静默变成 `invalid_request`。
    func testWriteModeRawValuesAreTheWireContract() {
        XCTAssertEqual(SFTPWriteMode.allCases.map(\.rawValue),
                       ["create", "overwrite", "write"])
    }

    func testRequestDecodesWithOnlyRequiredFields() throws {
        let data = Data(#"{"action":"ping"}"#.utf8)
        let decoded = try ControlProtocol.decodeRequest(data)
        XCTAssertEqual(decoded.action, .ping)
        XCTAssertNil(decoded.id)
        XCTAssertNil(decoded.host)
    }

    func testResponseRoundTripsThroughJSON() throws {
        let response = ControlResponse.success(
            id: "req-2",
            message: "已列出主机",
            app: ControlAppInfo(
                name: "uTerm",
                version: "1.0.0",
                build: "330",
                socket: ControlProtocol.socketURL.path,
                controlEnabled: true,
                mutationsEnabled: false,
                openHosts: ["prod-web"]
            ),
            hosts: [
                ControlHostSnapshot(
                    id: UUID().uuidString,
                    name: "prod-web",
                    host: "10.0.0.1",
                    port: 22,
                    username: "root",
                    authMethod: "privateKey",
                    group: "production",
                    jumpHost: "bastion",
                    sftpOnly: false,
                    pinned: true,
                    lastConnectedAt: ControlProtocol.iso8601(Date(timeIntervalSince1970: 0)),
                    cliConnected: true,
                    activeForwards: 2
                )
            ],
            result: ControlRunResult(
                host: "prod-web",
                hostID: UUID().uuidString,
                output: "up 3 days",
                exitCode: 0,
                truncated: false,
                durationMs: 120,
                timedOut: false
            ),
            entries: [
                ControlRemoteEntry(name: "etc", isDirectory: true, isSymlink: false)
            ],
            stat: ControlRemoteStat(
                path: "/etc/hosts", size: 220, modifiedAt: "1970-01-01T00:00:00Z",
                permissions: 0o100_644, kind: "file"),
            file: ControlFilePayload(path: "/etc/hosts", bytes: 5, isUTF8: true, text: "hello"),
            rules: [
                ControlForwardSnapshot(
                    id: UUID().uuidString,
                    serverID: UUID().uuidString,
                    serverName: "prod-web",
                    name: "pg",
                    kind: "local",
                    listenHost: "127.0.0.1",
                    listenPort: 5432,
                    destHost: "db",
                    destPort: 5432,
                    autostart: true,
                    status: "active",
                    bytesIn: 10,
                    bytesOut: 20
                )
            ],
            terminals: [
                ControlTerminalSnapshot(
                    id: UUID().uuidString,
                    serverID: UUID().uuidString,
                    serverName: "prod-web",
                    windowKind: "workspace",
                    title: "bash",
                    isKeyWindowFocused: true,
                    connectedAt: "1970-01-01T00:00:00Z"
                )
            ],
            screen: ControlScreenSnapshot(terminal: "AB12", lines: ["$ ls", "etc"], truncated: false)
        )
        let data = try ControlProtocol.encode(response)
        let decoded = try JSONDecoder().decode(ControlResponse.self, from: data)
        XCTAssertEqual(decoded, response)
        XCTAssertTrue(decoded.ok)
        XCTAssertEqual(decoded.code, ControlErrorCode.ok.rawValue)
    }

    func testFailureCarriesCodeAndCandidateHosts() throws {
        let candidates = [
            ControlHostSnapshot(
                id: UUID().uuidString, name: "web", host: "h1", port: 22, username: "u",
                authMethod: "password", sftpOnly: false, pinned: false,
                cliConnected: false, activeForwards: 0
            )
        ]
        let response = ControlResponse.failure(
            id: "req-3",
            code: .host_ambiguous,
            message: "多台主机同名",
            hosts: candidates
        )
        let decoded = try JSONDecoder().decode(
            ControlResponse.self, from: ControlProtocol.encode(response))
        XCTAssertFalse(decoded.ok)
        XCTAssertEqual(decoded.code, "host_ambiguous")
        XCTAssertEqual(decoded.hosts, candidates)
    }

    // MARK: socket 路径

    /// 构造一个用户名为 `user` 的沙盒容器，返回它的 Application Support 与 tmp。
    /// 不用跑测试这台机器的真实路径：开发机用户名短，长用户名的情况永远测不到。
    private func container(user: String) -> (applicationSupport: URL, temporary: URL) {
        let data = URL(fileURLWithPath: "/Users/\(user)/Library/Containers/com.uozi.uTerm/Data", isDirectory: true)
        return (
            data.appending(path: "Library/Application Support/uTerm", directoryHint: .isDirectory),
            data.appending(path: "tmp", directoryHint: .isDirectory)
        )
    }

    private func socketURL(user: String) -> URL {
        let dirs = container(user: user)
        return ControlProtocol.socketURL(applicationSupport: dirs.applicationSupport, temporaryDirectory: dirs.temporary)
    }

    /// 用户名 10 个字符以内：照旧放在 Application Support 下（Release 版 10 字符正好 103 字节）。
    func testShortUserNameKeepsApplicationSupportPath() {
        for user in ["bobby", "abcdefghij"] {
            let url = socketURL(user: user)
            XCTAssertEqual(url.deletingLastPathComponent(), container(user: user).applicationSupport.standardizedFileURL)
            XCTAssertTrue(ControlProtocol.fitsInSunPath(url), url.path)
        }
    }

    /// 默认路径放不下就改到容器的 `Data/tmp/`。Release 的 `control.sock` 从 11 个字符起
    /// （2026-11-16 的反馈是 `exampleuser`，104 字节），Debug 的 `dev.sock` 短 4 字节、从 15 个字符起。
    func testLongUserNameFallsBackToContainerTemporaryDirectory() {
        #if DEBUG
        let firstTooLong = 15
        #else
        let firstTooLong = 11
        #endif
        let fitting = container(user: String(repeating: "u", count: firstTooLong - 1)).applicationSupport
        XCTAssertTrue(ControlProtocol.fitsInSunPath(fitting.appending(path: ControlProtocol.socketFilename)))
        for count in [firstTooLong, 32, 40] {
            let user = String(repeating: "u", count: count)
            let url = socketURL(user: user)
            XCTAssertEqual(url.deletingLastPathComponent(), container(user: user).temporary.standardizedFileURL)
            XCTAssertEqual(url.lastPathComponent, ControlProtocol.socketFilename)
            XCTAssertTrue(ControlProtocol.fitsInSunPath(url), "\(url.path.utf8.count) 字节：\(url.path)")
        }
    }

    /// 退路用的是 `NSTemporaryDirectory()`，客户端写死的却是 `~/Library/Containers/com.uozi.uTerm/Data/tmp/`。
    /// 两者在沙盒里必须是同一个目录（测试宿主就是带沙盒的 app 本身）。
    func testSandboxTemporaryDirectoryIsContainerTmp() {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).standardizedFileURL.path
        XCTAssertTrue(tmp.hasSuffix("/Library/Containers/com.uozi.uTerm/Data/tmp"), tmp)
        XCTAssertTrue(tmp.hasPrefix("/Users/"), "客户端按 ~/Library/Containers 找，这里不能是 /private/var/…：\(tmp)")
    }

    /// 长到连 `Data/tmp/` 都放不下时返回的路径仍然超长，交给 `ControlServer.start()` 报错。
    func testUserNameTooLongForBothLocations() {
        let url = socketURL(user: String(repeating: "u", count: 60))
        XCTAssertFalse(ControlProtocol.fitsInSunPath(url))
    }

    func testFitsInSunPathLeavesRoomForTerminatingNul() {
        let base = "/" + String(repeating: "a", count: ControlProtocol.maxSunPathLength - 2)
        XCTAssertTrue(ControlProtocol.fitsInSunPath(URL(fileURLWithPath: base)))
        XCTAssertFalse(ControlProtocol.fitsInSunPath(URL(fileURLWithPath: base + "a")))
    }

    /// 客户端 `scripts/utermctl` 的 `SOCKET_CANDIDATES` 写死了这两个位置。
    func testSocketCandidatesMatchClient() throws {
        let client = try String(
            contentsOf: DefaultsKeyLintTests.repoRoot.appending(path: "scripts/utermctl"), encoding: .utf8)
        // 容器路径随 bundle id 走（用自己团队签名的构建换了前缀），客户端从所在 .app 读 bundle id，读不到用正式版的。
        XCTAssertTrue(client.contains("OFFICIAL_BUNDLE_ID = \"com.uozi.uTerm\""))
        XCTAssertTrue(client.contains("f\"~/Library/Containers/{BUNDLE_ID}/Data/Library/Application Support/uTerm/control.sock\""))
        XCTAssertTrue(client.contains("f\"~/Library/Containers/{BUNDLE_ID}/Data/tmp/control.sock\""))
    }

    func testSocketFilenameSeparatesDebugFromRelease() {
        #if DEBUG
        XCTAssertEqual(ControlProtocol.socketURL.lastPathComponent, "dev.sock")
        #else
        XCTAssertEqual(ControlProtocol.socketURL.lastPathComponent, "control.sock")
        #endif
    }

    // MARK: 动作表

    /// rawValue 就是客户端的子命令名，必须是 kebab-case（小写字母 / 数字 / 连字符）。
    func testAllActionRawValuesAreKebabCase() {
        for action in ControlAction.allCases {
            let raw = action.rawValue
            XCTAssertFalse(raw.isEmpty, "\(action) 的 rawValue 为空")
            XCTAssertEqual(raw, raw.lowercased(), "\(raw) 含大写字母")
            XCTAssertFalse(raw.contains("_"), "\(raw) 用了下划线，应为连字符")
            XCTAssertNil(
                raw.rangeOfCharacter(from: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-").inverted),
                "\(raw) 含非法字符"
            )
            XCTAssertFalse(raw.hasPrefix("-") || raw.hasSuffix("-"), "\(raw) 首尾有连字符")
        }
    }

    func testActionRawValuesAreUnique() {
        let raws = ControlAction.allCases.map(\.rawValue)
        XCTAssertEqual(Set(raws).count, raws.count)
    }

    /// 每个动作都要被显式归组 —— `ControlHandler.handle` 按组分发，漏一个就没人接。
    func testEveryActionHasAGroup() {
        var byGroup: [ControlActionGroup: [ControlAction]] = [:]
        for action in ControlAction.allCases {
            byGroup[action.group, default: []].append(action)
        }
        // misc 只装 ping 与 disconnect；其余四组都得有人。
        for group in ControlActionGroup.allCases {
            XCTAssertFalse(byGroup[group, default: []].isEmpty, "\(group) 组是空的")
        }
        XCTAssertEqual(Set(byGroup[.misc] ?? []), [.ping, .disconnect])
    }

    /// `ping` 是唯一不需要主开关的动作 —— 否则客户端连「开关关着」都问不出来。
    func testOnlyPingSkipsTheMasterSwitch() {
        for action in ControlAction.allCases {
            XCTAssertEqual(action.requiresEnabled, action != .ping, "\(action.rawValue) 的主开关门禁不对")
        }
    }

    /// 门禁矩阵的真值源。改动作分类必须同时改这里，否则测试红。
    func testGatingMatrixMatchesTheSpec() {
        let mutating: Set<ControlAction> = [
            // 新建主机档案会写库（并经 CloudKit 同步出去）；列密钥只读。
            .trust, .hostsAdd, .run, .runMany, .quickRun,
            .sftpPut, .sftpMkdir, .sftpRm, .sftpRmdir, .sftpMv, .sftpChmod,
            .forwardStart, .forwardStop, .forwardAdd, .forwardRemove,
            .terminalSend, .terminalOpen,
            .relayImport,
            // 添加每次都要用户在 uTerm 里点头，不看这个开关；移除会撤销授权。
            .providerRemove,
            // 远程 Mac：跑命令与一切写操作。`mac-xattr` 读写共用一个动作，写在 handler 里补判。
            .macRun, .macPut, .macMkdir, .macRm, .macRmdir, .macMv, .macChmod,
            .macWrite, .macEdit, .macPatch, .macCp, .macTrash, .macLn, .macTouch,
            .macBatchApply,
        ]
        let execCapable: Set<ControlAction> = [.run, .runMany, .quickRun, .terminalSend, .terminalOpen]

        for action in ControlAction.allCases {
            XCTAssertEqual(
                action.requiresMutation, mutating.contains(action),
                "\(action.rawValue) 的改动开关门禁不对")
            XCTAssertEqual(
                action.requiresExecCapableHost, execCapable.contains(action),
                "\(action.rawValue) 的 sftpOnly 硬规则不对")
        }
        // 需要 exec 能力的动作必然是 mutation —— 反之不成立（trust / sftp 写不需要 exec）。
        for action in execCapable {
            XCTAssertTrue(action.requiresMutation, "\(action.rawValue) 需要 exec 却不受改动开关管")
        }
    }

    // MARK: 上限常量

    /// 文件内容不再走请求体，但续传的区间表可能很长（碎片化的失败）：请求上限要装得下
    /// 上万个区间，否则 `--resume` 会在发送途中被拒。
    func testRequestLimitFitsALongResumeRangeList() throws {
        let ranges = (0..<10_000).map { ControlByteRange(offset: Int64($0) * 16_000_000, length: 8_388_608) }
        let request = ControlRequest(action: .sftpGet, host: "h", path: "/x", ranges: ranges)
        XCTAssertLessThan(try JSONEncoder().encode(request).count, ControlProtocol.maxRequestBytes)
    }

    /// 并行通道数：默认在封顶以内，封顶不超过每主机池子。
    func testTransferChannelLimitsAreConsistent() {
        XCTAssertLessThanOrEqual(ControlProtocol.defaultTransferChannels, ControlProtocol.maxTransferChannels)
        XCTAssertLessThanOrEqual(ControlProtocol.maxTransferChannels, ControlConnectionPool.maxSFTPChannelsPerHost)
        XCTAssertTrue(ControlProtocol.isTransfer(.sftpGet))
        XCTAssertTrue(ControlProtocol.isTransfer(.sftpPut))
        XCTAssertFalse(ControlProtocol.isTransfer(.sftpCat))
    }

    /// `terminal-wait` 一等就是几分钟，占长连接槽位，不挤 `run` / `ping`。
    func testTerminalWaitOccupiesALongLivedSlot() throws {
        XCTAssertTrue(ControlProtocol.occupiesLongLivedSlot(.terminalWait))
        XCTAssertTrue(ControlProtocol.occupiesLongLivedSlot(.providerWait), "等人批准可能要几分钟")
        XCTAssertTrue(ControlProtocol.occupiesLongLivedSlot(.sftpGet))
        XCTAssertFalse(ControlProtocol.occupiesLongLivedSlot(.terminalRead))
        XCTAssertFalse(ControlAction.terminalWait.requiresMutation)

        let run = ControlTerminalRun(
            terminal: "t", command: "uptime", state: "finished", exitCode: 0, output: "up",
            requestedAt: "2026-10-22T00:00:00Z")
        let response = ControlResponse.success(id: "1", message: "m", run: run)
        XCTAssertEqual(try JSONDecoder().decode(ControlResponse.self, from: ControlProtocol.encode(response)), response)
        let request = ControlRequest(action: .terminalWait, terminal: "t", waitSeconds: 1.5)
        XCTAssertEqual(try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(request)), request)
    }

    /// 错误码总表：新增码必须列进来（客户端按 rawValue 做退出码映射）。
    func testFileExistsIsPartOfTheErrorContract() {
        XCTAssertTrue(ControlErrorCode.allCases.contains(.file_exists))
        XCTAssertEqual(ControlErrorCode.file_exists.rawValue, "file_exists")
    }

    /// `hosts-add` / `keys` 的错误码（客户端按后缀把 `key_*` 映射成「找不到 / 歧义」那一档）。
    func testHostsAddCodesArePartOfTheErrorContract() {
        XCTAssertEqual(ControlErrorCode.host_exists.rawValue, "host_exists")
        XCTAssertEqual(ControlErrorCode.key_not_found.rawValue, "key_not_found")
        XCTAssertEqual(ControlErrorCode.key_ambiguous.rawValue, "key_ambiguous")
        XCTAssertEqual(ControlAction.hostsAdd.group, .hosts)
        XCTAssertEqual(ControlAction.keys.group, .hosts)
        XCTAssertFalse(ControlAction.keys.requiresMutation)
    }

    func testLimitsAreOrdered() {
        XCTAssertLessThan(ControlProtocol.defaultRunTimeoutSeconds, ControlProtocol.maxRunTimeoutSeconds)
        XCTAssertLessThan(ControlProtocol.defaultMaxBytes, ControlProtocol.maxOutputBytes)
        XCTAssertLessThanOrEqual(ControlProtocol.maxCatBytes, ControlProtocol.maxRequestBytes)
        XCTAssertGreaterThan(ControlProtocol.maxParallelHosts, 0)
        XCTAssertGreaterThan(ControlProtocol.defaultScreenLines, 0)
    }
}
