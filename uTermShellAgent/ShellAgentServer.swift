import AppKit
import Darwin
import Foundation
import IOSurface
import os
import Security

/// 辅助程序本体：收连接（只认 uTerm 主程序）、拉起 holder、替主程序连 holder 的 socket。
///
/// 这里不留任何会话状态：会话归 holder，socket 目录就是真值。所以这个进程随 uTerm 退出也不影响任何 shell。
nonisolated final class ShellAgentServer: NSObject, NSXPCListenerDelegate, LocalShellAgentProtocol, @unchecked Sendable {
    static let version = "12"
    /// 等 holder 开始监听的上限。正常几毫秒。
    private static let spawnWaitSeconds = 5.0
    /// 控制通道在 holder 和 `uterm-ssh` 里的 fd 号。0/1/2 之后第一个，holder 自己开的 fd 都排在它后面。
    private static let childControlFD: Int32 = 3

    private let queue = DispatchQueue(label: "com.uozi.uTerm.ShellAgent")
    /// 文件请求并发着做（读写互不相干）；跑命令、等变化可能占很久，单独一个池子，不挤普通读写。
    private let fileQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.uozi.uTerm.ShellAgent.files"
        queue.maxConcurrentOperationCount = 16
        return queue
    }()
    private let longFileQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.uozi.uTerm.ShellAgent.files.long"
        queue.maxConcurrentOperationCount = 16
        return queue
    }()
    private let log = Logger(subsystem: "com.uozi.uTerm", category: "shell-agent")
    private let surfaceShareQueue = DispatchQueue(label: "com.uozi.uTerm.ShellAgent.surfaces", qos: .userInteractive)
    private let proxySurfacePorts = WindowProxySurfacePorts()
    private let connectionLock = NSLock()
    private var connectionIDs: [ObjectIdentifier: UUID] = [:]
    private var sharedAnonymousListener: NSXPCListener?
    private static let mainAppRequirement = CodeSigningTeam.requirement(identifiers: [AppIdentity.app])

    override init() {
        super.init()
        // holder 退出时不留僵尸（XPC 服务还活着的时候它是 holder 的父进程）。
        signal(SIGCHLD, SIG_IGN)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(LocalShellAgent.clientRequirement)
        connection.exportedInterface = NSXPCInterface(with: LocalShellAgentProtocol.self)
        connection.exportedObject = self
        let key = ObjectIdentifier(connection)
        let ownerID = UUID()
        connectionLock.withLock { connectionIDs[key] = ownerID }
        connection.invalidationHandler = { [weak self] in
            self?.connectionLock.withLock { _ = self?.connectionIDs.removeValue(forKey: key) }
            RDMASessionManager.shared.closeSessions(ownedBy: ownerID)
            RemoteLockUnlockGrantServer.shared.disarm(tokenID: nil, ownerID: ownerID)
        }
        connection.resume()
        return true
    }

    private func currentConnectionOwnerID() -> UUID? {
        guard let current = NSXPCConnection.current() else { return nil }
        let key = ObjectIdentifier(current)
        return connectionLock.withLock { connectionIDs[key] }
    }

    /// 校验当前 XPC 调用方是主程序 `uTerm`（拒绝 `uTermRemoteHost` 等其它已放行的同团队子进程）。
    private func isCurrentConnectionMainApp() -> Bool {
        guard let current = NSXPCConnection.current() else { return false }
        let pid = current.processIdentifier
        guard pid > 0 else { return false }
        var code: SecCode?
        let guest = [kSecGuestAttributePid: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, guest, [], &code) == errSecSuccess, let code else {
            return false
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(Self.mainAppRequirement as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            return false
        }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    func ping(reply: @escaping @Sendable (String) -> Void) {
        reply(Self.version)
    }

    // MARK: - 粘贴时才取内容的剪贴板条目

    private let sharePromises = SharePasteboardPromises()

    func sharePromise(_ offer: Data, reply: @escaping @Sendable (Int) -> Void) {
        guard let offer = try? JSONDecoder().decode(SharePromiseOffer.self, from: offer) else { return reply(-1) }
        sharePromises.publish(offer, reply: reply)
    }

    func shareNextRequest(token: String, reply: @escaping @Sendable (Data?) -> Void) {
        guard let token = UUID(uuidString: token) else { return reply(nil) }
        sharePromises.nextRequest(token: token) { request in reply(request.flatMap { try? JSONEncoder().encode($0) }) }
    }

    func shareFulfill(token: String, request: String, result: Data?, reply: @escaping @Sendable (Bool) -> Void) {
        guard let token = UUID(uuidString: token), let request = UUID(uuidString: request) else { return reply(false) }
        reply(sharePromises.fulfill(token: token, request: request,
                                    result.flatMap { try? JSONDecoder().decode(SharePromiseResult.self, from: $0) }))
    }

    func shareRead(_ request: Data, reply: @escaping @Sendable (Data?) -> Void) {
        guard let request = try? JSONDecoder().decode(SharePasteboardRead.self, from: request) else { return reply(nil) }
        // 剪贴板对象不能几个线程一起用：放承诺、答系统都在主线程，读也在主线程。
        DispatchQueue.main.async { reply(SharePasteboard.read(request).flatMap(SharePasteboard.pack)) }
    }

    func shareWithdraw(token: String) {
        if let token = UUID(uuidString: token) { sharePromises.withdraw(token: token) }
    }

    func armLockUnlock(ttlSeconds: Double, reply: @escaping @Sendable (String?) -> Void) {
        let ownerID = currentConnectionOwnerID()
        queue.async {
            reply(RemoteLockUnlockGrantServer.shared.arm(ttlSeconds: ttlSeconds, ownerID: ownerID))
        }
    }

    func disarmLockUnlock(tokenID: String?, reply: @escaping @Sendable () -> Void) {
        let ownerID = currentConnectionOwnerID()
        queue.async {
            RemoteLockUnlockGrantServer.shared.disarm(tokenID: tokenID, ownerID: ownerID)
            reply()
        }
    }

    func lockUnlockPluginState(reply: @escaping @Sendable (String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(RemoteLockUnlockInstaller.installState().rawValue)
        }
    }

    func lockUnlockPluginInstalled(reply: @escaping @Sendable (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(RemoteLockUnlockInstaller.isInstalled())
        }
    }

    func installLockUnlockPlugin(reply: @escaping @Sendable (Bool, String?) -> Void) {
        guard isCurrentConnectionMainApp() else {
            log.error("拒绝非主程序对 installLockUnlockPlugin 的调用")
            reply(false, String(localized: "仅允许 uTerm 主程序安装锁屏解锁插件"))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let (ok, err) = RemoteLockUnlockInstaller.install()
            reply(ok, err)
        }
    }

    func uninstallLockUnlockPlugin(reply: @escaping @Sendable (Bool, String?) -> Void) {
        guard isCurrentConnectionMainApp() else {
            log.error("拒绝非主程序对 uninstallLockUnlockPlugin 的调用")
            reply(false, String(localized: "仅允许 uTerm 主程序卸载锁屏解锁插件"))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let (ok, err) = RemoteLockUnlockInstaller.uninstall()
            reply(ok, err)
        }
    }

    func unlockSessionKeybagIfNeeded(password: String, reply: @escaping @Sendable (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(RemoteSessionKeybag.unlockIfNeeded(password: password))
        }
    }

    func fileRequest(_ payload: Data, reply: @escaping @Sendable (Data) -> Void) {
        let isLong = RemoteFileCodec.operation(of: payload)?.isLongRunning ?? false
        (isLong ? longFileQueue : fileQueue).addOperation {
            reply(RemoteFileService.handle(payload))
        }
    }

    func scopedFileRequest(_ payload: Data, scope: Data, reply: @escaping @Sendable (Data) -> Void) {
        // 范围解不开就什么都不放行，不能退回成「不限定」。
        guard let scope = try? JSONDecoder().decode(RemoteFileScope.self, from: scope) else {
            reply(RemoteFileCodec.packReply(.failure(RemoteFileCodec.requestID(of: payload) ?? UUID(),
                                                     RemoteFileError(.invalid, String(localized: "共享范围解不开"))), compress: false))
            return
        }
        let isLong = RemoteFileCodec.operation(of: payload)?.isLongRunning ?? false
        (isLong ? longFileQueue : fileQueue).addOperation {
            reply(RemoteFileService.handle(payload, scope: scope))
        }
    }

    func openLocalPath(_ path: String, reply: @escaping @Sendable (Bool) -> Void) {
        queue.async {
            var info = stat()
            guard path.hasPrefix("/"), stat(path, &info) == 0 else {
                reply(false)
                return
            }
            let type = info.st_mode & S_IFMT
            // FIFO、设备、套接字：不打开也不显示。
            guard type == S_IFREG || type == S_IFDIR else {
                reply(false)
                return
            }
            let action = LocalPathOpenPolicy.action(path: path, isDirectory: type == S_IFDIR,
                                                    isExecutable: info.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH) != 0)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = LocalPathOpenPolicy.openArguments(path: path, action: action)
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                reply(true)
            } catch {
                self.log.error("打开路径失败：\(error.localizedDescription, privacy: .public)")
                reply(false)
            }
        }
    }

    func rdmaDiagnostics(reply: @escaping @Sendable (Data) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            #if DEBUG
            if uterm_rdma_is_simulated() {
                var summaries = [UTermRDMAPortSummary](repeating: UTermRDMAPortSummary(), count: 8)
                let count = summaries.withUnsafeMutableBufferPointer { buf in
                    uterm_rdma_query_ports(buf.baseAddress!, Int32(buf.count))
                }
                var ports: [LocalRDMAPortInfo] = []
                if count > 0 {
                    for i in 0..<Int(count) {
                        let item = summaries[i]
                        let name = withUnsafeBytes(of: item.device_name) { raw -> String in
                            let len = strnlen(raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count)
                            return String(decoding: raw.prefix(len), as: UTF8.self)
                        }
                        let gid = withUnsafeBytes(of: item.gid_hex) { raw -> String in
                            let len = strnlen(raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count)
                            return String(decoding: raw.prefix(len), as: UTF8.self)
                        }
                        let gbps = item.link_gbps > 0 ? Int(item.link_gbps) : nil
                        ports.append(LocalRDMAPortInfo(
                            deviceName: name,
                            isActive: item.is_active,
                            linkGbps: gbps,
                            width: gbps == 80 ? "8X" : (gbps == 40 ? "4X" : "1X"),
                            speedPerLaneGbps: 10.0,
                            maxQP: item.max_qp > 0 ? Int(item.max_qp) : nil,
                            maxMRBytes: item.max_mr_bytes > 0 ? item.max_mr_bytes : nil,
                            domainGID: gid.isEmpty ? nil : gid
                        ))
                    }
                }
                let diagnostics = LocalRDMADiagnostics(supported: true, enabled: true, ports: ports)
                reply((try? JSONEncoder().encode(diagnostics)) ?? Data())
                return
            }
            #endif
            let rdmaCtlPath = "/usr/bin/rdma_ctl"
            let devinfoPath = "/usr/bin/ibv_devinfo"
            guard FileManager.default.isExecutableFile(atPath: rdmaCtlPath) else {
                let unsupported = LocalRDMADiagnostics(supported: false, enabled: false, ports: [])
                reply((try? JSONEncoder().encode(unsupported)) ?? Data())
                return
            }
            let statusOutput = Self.runProbeCommand(rdmaCtlPath, arguments: ["status"], timeout: 2.0)
            let isEnabled = statusOutput?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "enabled"
            let devinfoOutput: String? = if isEnabled, FileManager.default.isExecutableFile(atPath: devinfoPath) {
                Self.runProbeCommand(devinfoPath, arguments: ["-v"], timeout: 2.0)
            } else {
                nil
            }
            let diagnostics = LocalRDMADiagnostics.parse(statusOutput: statusOutput, devinfoOutput: devinfoOutput)
            reply((try? JSONEncoder().encode(diagnostics)) ?? Data())
        }
    }

    func rdmaPrepareSession(id: String, preferredDevice: String?, isSender: Bool, stripBytes: Int,
                            reply: @escaping @Sendable (Data?, String?) -> Void) {
        let ownerID = currentConnectionOwnerID()
        RDMASessionManager.shared.prepare(id: id, preferredDevice: preferredDevice, isSender: isSender,
                                          stripBytes: stripBytes, ownerID: ownerID, reply: reply)
    }

    func rdmaConnectSession(id: String, peerEndpoint: Data, probeTimeoutMillis: Int,
                            reply: @escaping @Sendable (String?) -> Void) {
        RDMASessionManager.shared.connect(id: id, peerEndpointData: peerEndpoint,
                                          probeTimeoutMillis: probeTimeoutMillis, reply: reply)
    }

    func rdmaSendFrame(id: String, surface: IOSurface, header: Data,
                       reply: @escaping @Sendable (Data?, String?) -> Void) {
        RDMASessionManager.shared.sendFrame(id: id, surface: surface, headerData: header, reply: reply)
    }

    func rdmaReceiveNextFrame(id: String, timeoutMillis: Int,
                              reply: @escaping @Sendable (IOSurface?, Data?, String?) -> Void) {
        RDMASessionManager.shared.receiveNextFrame(id: id, timeoutMillis: timeoutMillis, reply: reply)
    }

    func rdmaWakeSession(id: String) {
        RDMASessionManager.shared.wake(id: id)
    }

    func rdmaSendInput(id: String, channel: UInt32, sequence: UInt32, payload: Data) {
        RDMASessionManager.shared.sendInput(id: id, channel: channel, sequence: sequence, payload: payload)
    }

    func rdmaReceiveNextInput(id: String, timeoutMillis: Int,
                              reply: @escaping @Sendable (UInt32, UInt32, Data?, String?) -> Void) {
        RDMASessionManager.shared.receiveNextInput(id: id, timeoutMillis: timeoutMillis, reply: reply)
    }

    func rdmaMeasureRTT(id: String, timeoutMillis: Int,
                        reply: @escaping @Sendable (UInt32, String?) -> Void) {
        RDMASessionManager.shared.measureRTT(id: id, timeoutMillis: timeoutMillis, reply: reply)
    }

    func rdmaUpdateVBlank(id: String, targetNanos: UInt64, periodNanos: UInt32) {
        RDMASessionManager.shared.updateVBlank(id: id, targetNanos: targetNanos, periodNanos: periodNanos)
    }

    func rdmaCloseSession(id: String, reply: @escaping @Sendable () -> Void) {
        RDMASessionManager.shared.close(id: id, reply: reply)
    }

    func sharedListenerEndpoint(reply: @escaping @Sendable (NSXPCListenerEndpoint?) -> Void) {
        let endpoint: NSXPCListenerEndpoint = connectionLock.withLock {
            if let existing = sharedAnonymousListener {
                return existing.endpoint
            }
            // 匿名监听器只有拿到端点的进程连得上，但端点能转交，所以签名照样要核：delegate 是同一个，
            // `shouldAcceptNewConnection` 给每条连接设 `clientRequirement`（同团队的主程序与远控进程）。
            let made = NSXPCListener.anonymous()
            made.delegate = self
            made.resume()
            sharedAnonymousListener = made
            // 空闲时别被 launchd 回收：端点跟着这个进程走，进程没了远控进程就退回自己的会话池，
            // 两个进程抢同一个口的 QP 名额（2026-12-22 真机，errno=12）。主程序退出时照样一起结束。
            ProcessInfo.processInfo.disableSuddenTermination()
            return made.endpoint
        }
        reply(endpoint)
    }

    func rdmaBindPeerDevice(id: String, peerDeviceID: String, reply: @escaping @Sendable (Bool) -> Void) {
        RDMASessionManager.shared.bindPeerDevice(id: id, peerDeviceID: peerDeviceID, reply: reply)
    }

    func rdmaAttachDuplexSession(aliasID: String, peerDeviceID: String, reuseSessionID: String?,
                                 reply: @escaping @Sendable (String?, Data?, String?) -> Void) {
        let ownerID = currentConnectionOwnerID()
        RDMASessionManager.shared.attachDuplexSession(aliasID: aliasID, peerDeviceID: peerDeviceID,
                                                      reuseSessionID: reuseSessionID, ownerID: ownerID, reply: reply)
    }

    func rdmaBulkPrepareReceive(id: String, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                                reply: @escaping @Sendable (UInt64, String?) -> Void) {
        RDMASessionManager.shared.bulkPrepareReceive(id: id, handle: handle, path: path,
                                                     offset: offset, length: length, reply: reply)
    }

    func rdmaBulkFinishReceive(id: String, token: UInt64, timeoutMillis: Int,
                               reply: @escaping @Sendable (Data?, String?) -> Void) {
        RDMASessionManager.shared.bulkFinishReceive(id: id, token: token, timeoutMillis: timeoutMillis, reply: reply)
    }

    func rdmaBulkCancelReceive(id: String, token: UInt64) {
        RDMASessionManager.shared.bulkCancelReceive(id: id, token: token)
    }

    func rdmaBulkSend(id: String, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64, timeoutMillis: Int,
                      reply: @escaping @Sendable (Data?, String?) -> Void) {
        reply(nil, LocalRDMABridgeError.bulkSkipped("transfer token required").wire)
    }

    func rdmaBulkSend(id: String, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64, transferToken: UInt64,
                      timeoutMillis: Int, reply: @escaping @Sendable (Data?, String?) -> Void) {
        RDMASessionManager.shared.bulkSend(id: id, handle: handle, path: path, offset: offset, length: length,
                                           transferToken: transferToken, timeoutMillis: timeoutMillis, reply: reply)
    }

    static let windowProxyExecutable = "uTermWindowProxy.app/Contents/MacOS/uTermWindowProxy"
    /// 壳目录：`~/Library/Caches/com.uozi.uTerm/ProxyShims/<App 名>.app`。
    private static let windowProxyShimFolder = "com.uozi.uTerm/ProxyShims"
    /// 壳里的占用标记：代理进程启动后对它加共享锁直到退出（见 uTermWindowProxy 的 `holdShimInUseLock`），
    /// 清理旧壳时拿不到排他锁 = 有进程在用，不删。文件只建一次、不替换（替换会换 inode，锁就跟着丢了）。
    static let windowProxyShimInUseFile = "Contents/.in-use"
    /// 本进程里清过一次旧壳没有（只在第一次拉起代理时清：之后出现的壳都是这个进程建的、正在用）。
    private var didCleanWindowProxyShims = false

    /// 壳路径上的一层：必须是本用户拥有的真目录（不是符号链接），可以顺手收紧到 0700。
    private static func isOwnedDirectory(_ path: String, tighten: Bool) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return false }
        if tighten, info.st_mode & 0o077 != 0 { _ = chmod(path, 0o700) }
        return true
    }

    /// 文件身份（设备号 + inode）；`lstat`，符号链接不跟。
    private static func fileIdentity(_ path: String) -> (dev: dev_t, ino: ino_t, isRegular: Bool)? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return (info.st_dev, info.st_ino, info.st_mode & S_IFMT == S_IFREG)
    }

    /// 壳里的可执行文件就是包里那份已签名的二进制（同一个 inode、是普通文件）。spawn 前再核一次，
    /// 中间被换掉（目录被换成符号链接、文件被替换）就不用这个壳。
    private static func shimBinaryMatches(_ shimBinary: String, helperExecutable: String) -> Bool {
        guard let shim = fileIdentity(shimBinary), shim.isRegular,
              let helper = fileIdentity(helperExecutable) else { return false }
        return shim.dev == helper.dev && shim.ino == helper.ino
    }

    /// 为远端 App 构造轻量 `.app` 代理壳（硬链接已签名二进制 + 软链 Resources + 写入目标 App 名到 Info.plist），
    /// 让 macOS Dock 悬停提示、⌘Tab 与调度中心原生显示远端 App 名称而非 `uTermWindowProxy`。
    ///
    /// 壳放在用户可写的缓存目录里，所以：每一层目录都要是本用户的真目录（0700），二进制只用硬链接（与包内那份同一个
    /// inode，签名就是包里的签名；不能硬链接时不做壳、直接用包里那份），spawn 前再核一次 inode。
    private static func prepareWindowProxyShim(appName: String, helperExecutable: String) -> String? {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let sanitized = trimmed
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !sanitized.isEmpty else { return nil }

        // 稳定 FNV-1a 64-bit 哈希作为独立 Bundle ID 后缀，让不同远端 App 在 Dock 中互不合并。
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in trimmed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let shortHash = String(format: "%08llx", hash & 0xFFFF_FFFF)

        let fm = FileManager.default
        guard let cachesRoot = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let shimsRoot = cachesRoot.appendingPathComponent(windowProxyShimFolder, isDirectory: true)
        let shimApp = shimsRoot.appendingPathComponent("\(sanitized).app", isDirectory: true)
        let contentsDir = shimApp.appendingPathComponent("Contents", isDirectory: true)
        let macosDir = contentsDir.appendingPathComponent("MacOS", isDirectory: true)
        let shimBin = macosDir.appendingPathComponent("uTermWindowProxy")
        let shimRes = contentsDir.appendingPathComponent("Resources")
        let shimPlist = contentsDir.appendingPathComponent("Info.plist")
        let inUse = shimApp.appendingPathComponent(windowProxyShimInUseFile)

        let sourceApp = URL(fileURLWithPath: helperExecutable)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceRes = sourceApp.appendingPathComponent("Resources").path
        // bundle id 与版本号跟包里那份走（`UTERM_BUNDLE_ID` 派生、`MARKETING_VERSION` / build 号），不写死。
        let sourceInfo = NSDictionary(contentsOf: sourceApp.appendingPathComponent("Info.plist")) as? [String: Any] ?? [:]
        guard let baseBundleID = sourceInfo["CFBundleIdentifier"] as? String, !baseBundleID.isEmpty else { return nil }

        do {
            try fm.createDirectory(at: macosDir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            // 每一层都是本用户的真目录：中途被换成指向别处的符号链接就不用壳。
            let cachesOwned = isOwnedDirectory(shimsRoot.deletingLastPathComponent().path, tighten: false)
            guard cachesOwned,
                  isOwnedDirectory(shimsRoot.path, tighten: true),
                  isOwnedDirectory(shimApp.path, tighten: true),
                  isOwnedDirectory(contentsDir.path, tighten: true),
                  isOwnedDirectory(macosDir.path, tighten: true) else { return nil }

            // 二进制只用 APFS 硬链接（零字节占用，签名就是包里那份的签名），版本更新换了 inode 就重新链接。
            if !shimBinaryMatches(shimBin.path, helperExecutable: helperExecutable) {
                try? fm.removeItem(at: shimBin)
                try fm.linkItem(atPath: helperExecutable, toPath: shimBin.path)
            }

            // Resources 软链指向当前 uTerm.app 内的 default.metallib 等资源，升级后自动对齐最新路径。
            let existingDest = try? fm.destinationOfSymbolicLink(atPath: shimRes.path)
            if existingDest != sourceRes {
                try? fm.removeItem(at: shimRes)
                try fm.createSymbolicLink(atPath: shimRes.path, withDestinationPath: sourceRes)
            }

            var plist: [String: Any] = [
                "CFBundleName": trimmed,
                "CFBundleDisplayName": trimmed,
                "CFBundleExecutable": "uTermWindowProxy",
                "CFBundleIdentifier": "\(baseBundleID).\(shortHash)",
                "CFBundlePackageType": "APPL",
                "NSHighResolutionCapable": true,
                "NSSupportsAutomaticGraphicsSwitching": true,
            ]
            for key in ["CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion", "CFBundleDevelopmentRegion"] {
                if let value = sourceInfo[key] { plist[key] = value }
            }
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            if (try? Data(contentsOf: shimPlist)) != data {
                try data.write(to: shimPlist, options: .atomic)
            }
            // 占用标记只建不换；每次用都碰一下修改时间，清理时跳过刚用过的（代理进程可能还没来得及加锁）。
            let markerFD = open(inUse.path, O_RDONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if markerFD >= 0 {
                _ = futimes(markerFD, nil)
                close(markerFD)
            }
            return shimBin.path
        } catch {
            return nil
        }
    }

    /// 把图标设到壳上（和在访达的「显示简介」里贴图标一样），和上次一样就不动。
    private static func applyShimIcon(_ png: Data?, executable: String) {
        guard let png, !png.isEmpty else { return }
        let contents = URL(fileURLWithPath: executable).deletingLastPathComponent().deletingLastPathComponent()
        let saved = contents.appendingPathComponent(".icon.png")
        guard (try? Data(contentsOf: saved)) != png, let image = NSImage(data: png),
              NSWorkspace.shared.setIcon(image, forFile: contents.deletingLastPathComponent().path) else { return }
        try? png.write(to: saved, options: .atomic)
    }

    /// 删掉没在用的旧壳（远端 App 换过名字、很久没开过的）。有代理进程在用的（拿不到占用标记的排他锁）、
    /// 十分钟内刚用过的不删；没有占用标记的（这个机制之前建的）超过一天没动过才删。
    private static func removeUnusedWindowProxyShims(keeping keep: String?) {
        let fm = FileManager.default
        guard let cachesRoot = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let shimsRoot = cachesRoot.appendingPathComponent(windowProxyShimFolder, isDirectory: true)
        guard isOwnedDirectory(shimsRoot.path, tighten: true),
              let names = try? fm.contentsOfDirectory(atPath: shimsRoot.path) else { return }
        let now = Date()
        for name in names where name.hasSuffix(".app") {
            let shimApp = shimsRoot.appendingPathComponent(name, isDirectory: true)
            if let keep, shimApp.standardizedFileURL.path == URL(fileURLWithPath: keep).standardizedFileURL.path { continue }
            let marker = shimApp.appendingPathComponent(windowProxyShimInUseFile).path
            let fd = open(marker, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0 {
                let modified = (try? fm.attributesOfItem(atPath: shimApp.appendingPathComponent("Contents/Info.plist").path))?[.modificationDate] as? Date
                guard let modified, now.timeIntervalSince(modified) > 24 * 3600 else { continue }
                try? fm.removeItem(at: shimApp)
                continue
            }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0,
                  now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > 600,
                  flock(fd, LOCK_EX | LOCK_NB) == 0 else { continue }
            try? fm.removeItem(at: shimApp)
        }
    }

    /// 壳能启动就用壳，不能就用包里那份。
    ///
    /// 壳的 Info.plist 写着远端 App 的名字，和二进制签名里封的那份对不上。系统只在一个文件第一次执行时核它，结果跟着文件走：
    /// 第一次从壳里执行，核不过、直接 SIGKILL，之后再从壳里起也一样；先从包里执行过一次，之后从壳里起就放行。
    /// 每次装新版二进制都是新文件，所以新版第一次开独立窗口必撞上：代理一起来就死，uTerm 退回没有红绿灯的内嵌窗口
    /// （2026-12-17 真机，macOS 27.3）。
    private func launchableWindowProxy(shim: String, original: String) -> String {
        func launches(_ path: String) -> Bool {
            Self.runProbeCommand(path, arguments: ["--probe"], timeout: 3)?.hasPrefix("ok") == true
        }
        if launches(shim) { return shim }
        if launches(original), launches(shim) { return shim }
        log.error("系统不让独立窗口的壳启动，改用包里那份（程序坞里不显示远端 App 的名字）")
        return original
    }

    func spawnWindowProxy(appName: String, macName: String, iconPNG: Data?,
                          reply: @escaping @Sendable (FileHandle?, Int32, String?) -> Void) {
        queue.async {
            do {
                let rawExecutable = try self.helper(Self.windowProxyExecutable)
                var executable = Self.prepareWindowProxyShim(appName: appName, helperExecutable: rawExecutable) ?? rawExecutable
                if !self.didCleanWindowProxyShims {
                    self.didCleanWindowProxyShims = true
                    let keep = executable == rawExecutable ? nil
                        : URL(fileURLWithPath: executable).deletingLastPathComponent().deletingLastPathComponent()
                            .deletingLastPathComponent().path
                    Self.removeUnusedWindowProxyShims(keeping: keep)
                }
                if executable != rawExecutable { executable = self.launchableWindowProxy(shim: executable, original: rawExecutable) }
                // 最后一刻再核一次壳里的二进制；对不上（被换掉）就用包里那份。
                if executable != rawExecutable, !Self.shimBinaryMatches(executable, helperExecutable: rawExecutable) {
                    executable = rawExecutable
                }
                if executable != rawExecutable { Self.applyShimIcon(iconPNG, executable: executable) }
                var fds: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
                    reply(nil, 0, "socketpair failed: \(String(cString: strerror(errno)))")
                    return
                }
                let parentFD = fds[0]
                let childFD = fds[1]
                var noSigPipe: Int32 = 1
                var bufSize: Int32 = 4 * 1024 * 1024
                _ = setsockopt(parentFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                _ = setsockopt(childFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                _ = setsockopt(parentFD, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
                _ = setsockopt(childFD, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
                _ = fcntl(parentFD, F_SETFD, FD_CLOEXEC)

                var actions: posix_spawn_file_actions_t?
                posix_spawn_file_actions_init(&actions)
                defer { posix_spawn_file_actions_destroy(&actions) }
                posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
                posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
                posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
                posix_spawn_file_actions_adddup2(&actions, childFD, Self.childControlFD)

                var attributes: posix_spawnattr_t?
                posix_spawnattr_init(&attributes)
                defer { posix_spawnattr_destroy(&attributes) }
                posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
                // 代理进程只画画面、转发键鼠给主程序：不装事件钩子、不用辅助功能、不录屏、不连网，用不到 uTerm 的任何
                // 隐私授权。不放弃责任的话它（以及从用户可写的缓存目录里执行的东西）会继承 uTerm 的屏幕录制等授权。
                HolderSpawn.disclaimResponsibility(&attributes)
                // 给代理一个发送权，它启动后把自己收画面表面的端口交回来。
                let rendezvous = WindowProxySurfacePort.makePort()
                let canShareSurfaces = rendezvous.map { WindowProxySurfacePort.setInheritedPort($0, on: &attributes) } ?? false

                let args = [executable, "--app", appName, "--mac", macName]
                let cArgs = args.map { strdup($0) } + [nil]
                let env = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
                let cEnv = env.map { strdup($0) } + [nil]
                defer {
                    cArgs.forEach { free($0) }
                    cEnv.forEach { free($0) }
                }

                var pid: pid_t = 0
                let rc = posix_spawn(&pid, executable, &actions, &attributes, cArgs, cEnv)
                close(childFD)
                guard rc == 0 else {
                    if let rendezvous { WindowProxySurfacePort.destroyPort(rendezvous) }
                    close(parentFD)
                    reply(nil, 0, "posix_spawn failed: \(String(cString: strerror(rc)))")
                    return
                }
                if let rendezvous, canShareSurfaces {
                    self.proxySurfacePorts.expect(pid: pid, on: rendezvous)
                } else if let rendezvous {
                    WindowProxySurfacePort.destroyPort(rendezvous)
                }
                self.log.notice("起独立窗口代理进程 pid=\(pid) app=\(appName, privacy: .public) mac=\(macName, privacy: .public)")
                reply(FileHandle(fileDescriptor: parentFD, closeOnDealloc: true), pid, nil)
            } catch {
                reply(nil, 0, error.localizedDescription)
            }
        }
    }

    func shareSurfaceWithWindowProxy(pid: Int32, surface: IOSurface, reply: @escaping @Sendable (Bool) -> Void) {
        let box = LocalRDMASurfaceBox(surface: surface)
        surfaceShareQueue.async { [proxySurfacePorts] in
            reply(proxySurfacePorts.send(unsafeBitCast(box.surface, to: IOSurfaceRef.self), to: pid))
        }
    }

    /// 跑一个只读探测命令并收标准输出（带总时长上限）。复用 `RemoteFileService.spawn`（`posix_spawn` + kqueue `ExitWatch`）。
    private static func runProbeCommand(_ executable: String, arguments: [String], timeout: TimeInterval) -> String? {
        guard let spawned = try? RemoteFileService.spawn(
            executable: executable,
            arguments: [executable] + arguments,
            directory: nil,
            idleSeconds: timeout,
            maxDuration: timeout,
            maxBytes: 256 * 1024,
            mergeStderr: false,
            outputRetention: .head,
            terminateGraceSeconds: 0
        ), !spawned.result.timedOut else {
            return nil
        }
        return String(decoding: spawned.output, as: UTF8.self)
    }

    func openSession(namespace: String, id: String, directory shellDirectory: String?, columns: Int, rows: Int, ownsResponsibility: Bool, usesKeeper: Bool,
                     reply: @escaping @Sendable (FileHandle?, String?) -> Void) {
        queue.async {
            do {
                let directory = try self.directory(namespace: namespace)
                let name = try Self.socketName(id: id)
                if let existing = self.connect(directory: directory, name: name) {
                    reply(existing, nil)
                    return
                }
                let shell = HolderSpawn.loginShell()
                let started = try self.startHolder(
                    namespace: namespace, directory: directory, name: name, columns: columns, rows: rows,
                    workingDirectory: shellDirectory ?? NSHomeDirectory(), executable: shell,
                    argv0: "-" + (shell as NSString).lastPathComponent,
                    environment: Self.environment(shell: shell, sessionID: id), controlFD: nil,
                    ownsResponsibility: ownsResponsibility, usesKeeper: usesKeeper)
                reply(started, nil)
            } catch {
                self.log.error("起会话失败：\(error.localizedDescription, privacy: .public)")
                reply(nil, error.localizedDescription)
            }
        }
    }

    func openSSHSession(namespace: String, id: String, columns: Int, rows: Int, usesKeeper: Bool,
                        reply: @escaping @Sendable (FileHandle?, FileHandle?, String?) -> Void) {
        queue.async {
            do {
                let directory = try self.directory(namespace: namespace)
                let name = try Self.socketName(id: id)
                if let existing = self.connect(directory: directory, name: name) {
                    reply(existing, nil, nil)
                    return
                }
                var pair: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw AgentError(String(localized: "建控制通道失败")) }
                _ = fcntl(pair[0], F_SETFD, FD_CLOEXEC)
                _ = fcntl(pair[1], F_SETFD, FD_CLOEXEC)
                // 这一头 XPC 编码回复时会 dup 一份。另一头传给 holder 之后这边就不留了。
                let appEnd = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
                defer { close(pair[1]) }
                let started = try self.startHolder(
                    namespace: namespace, directory: directory, name: name, columns: columns, rows: rows,
                    workingDirectory: NSHomeDirectory(), executable: try self.helper("uterm-ssh"),
                    argv0: "uterm-ssh", environment: Self.environment(shell: HolderSpawn.loginShell()) + ["UTERM_SSH_CONTROL_FD=\(Self.childControlFD)"],
                    controlFD: pair[1], ownsResponsibility: true, usesKeeper: usesKeeper)
                reply(started, appEnd, nil)
            } catch {
                self.log.error("起 SSH 会话失败：\(error.localizedDescription, privacy: .public)")
                reply(nil, nil, error.localizedDescription)
            }
        }
    }

    private let agentdLock = NSLock()
    private var agentdLauncher: AgentdLauncher?

    /// 常驻的 `agentd` 由它管（起、接上、停）。主程序的请求才给。
    private func agentd() throws -> AgentdLauncher {
        guard isCurrentConnectionMainApp() else {
            log.error("拒绝非主程序对 agentd 的调用")
            throw AgentError(String(localized: "仅允许 uTerm 主程序启动执行程序"))
        }
        return try agentdLock.withLock {
            if let agentdLauncher { return agentdLauncher }
            // 换了 bundle id 的构建各用各的：同一个目录只能有一个 `agentd`，任务名却跟着 bundle id 走。
            let owner = AppIdentity.base == AppIdentity.officialBase ? "uTerm" : AppIdentity.base
            let directory = NSHomeDirectory() + "/Library/Application Support/\(owner)/agentd"
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let shell = HolderSpawn.loginShell()
            let made = AgentdLauncher(executable: try helper("uterm-agentd"), directory: directory,
                                      job: DetachedJob(label: AppIdentity.base + ".agentd", app: AppIdentity.app),
                                      shell: shell, environment: Self.environment(shell: shell), log: log) { [self] in
                queue.sync { connect(directory: directory, name: AgentdLauncher.socketName) }
            }
            agentdLauncher = made
            return made
        }
    }

    func openAgentd(reply: @escaping @Sendable (FileHandle?, String?) -> Void) {
        do { try agentd().open(reply: reply) } catch { reply(nil, error.localizedDescription) }
    }

    func agentdStatus(reply: @escaping @Sendable (Int32, Bool, Double, Bool) -> Void) {
        guard let agentd = try? agentd() else { return reply(0, false, 0, false) }
        agentd.status { reply($0?.pid ?? 0, $0?.isDetached ?? false, $0?.startedAt.timeIntervalSince1970 ?? 0, $1) }
    }

    func stopAgentd(uninstalls: Bool, reply: @escaping @Sendable (String?) -> Void) {
        do {
            let agentd = try agentd()
            if uninstalls { agentd.uninstall(reply: reply) } else { agentd.stop(reply: reply) }
        } catch { reply(error.localizedDescription) }
    }

    private var toloLauncher: ToloLauncher?

    /// 内嵌的 Tolo 由它管。主程序的请求才给。
    private func tolo() throws -> ToloLauncher {
        guard isCurrentConnectionMainApp() else {
            log.error("拒绝非主程序对内嵌 Tolo 的调用")
            throw AgentError(String(localized: "仅允许 uTerm 主程序启动执行程序"))
        }
        return try agentdLock.withLock {
            if let toloLauncher { return toloLauncher }
            let executable = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources/tolo/uterm-tolo").path
            guard FileManager.default.isExecutableFile(atPath: executable) else { throw AgentError(String(localized: "找不到 \(executable)")) }
            // 目录、端口、任务名都跟着 bundle id 走，换了 bundle id 的构建互不相干。
            let isOfficial = AppIdentity.base == AppIdentity.officialBase, shell = HolderSpawn.loginShell()
            let language = Self.environment(shell: shell).first { $0.hasPrefix("LANG=") }.map { String($0.dropFirst(5)) }
            let made = ToloLauncher(executable: executable,
                                    directory: NSHomeDirectory() + "/Library/Application Support/\(isOfficial ? "uTerm" : AppIdentity.base)/tolo",
                                    ports: isOfficial ? 28300...28309 : 28310...28319,
                                    job: DetachedJob(label: AppIdentity.base + ".tolo", app: AppIdentity.app),
                                    environment: ["LANG": language ?? "en_US.UTF-8"], log: log)
            toloLauncher = made
            return made
        }
    }

    func openTolo(reply: @escaping @Sendable (Data?, String?) -> Void) {
        do { try tolo().open { reply($0.flatMap { try? JSONEncoder().encode($0) }, $1) } } catch { reply(nil, error.localizedDescription) }
    }

    func openToloRuntime(reply: @escaping @Sendable (FileHandle?, String?) -> Void) {
        do {
            let tolo = try tolo()
            tolo.open { [self] _, problem in
                if let problem { return reply(nil, problem) }
                let connected = queue.sync { connect(directory: tolo.directory + "/run", name: "runtime.sock") }
                reply(connected, connected == nil ? String(localized: "未知原因") : nil)
            }
        } catch { reply(nil, error.localizedDescription) }
    }

    func leaveTolo() { try? tolo().leave() }

    func toloStatus(reply: @escaping @Sendable (Data?) -> Void) {
        guard let tolo = try? tolo() else { return reply(nil) }
        tolo.status { reply(try? JSONEncoder().encode($0)) }
    }

    func stopTolo(uninstalls: Bool, byUser: Bool, reply: @escaping @Sendable (String?) -> Void) {
        do { try tolo().stop(uninstalls: uninstalls, byUser: byUser, reply: reply) } catch { reply(error.localizedDescription) }
    }

    func registerApp(reply: @escaping @Sendable () -> Void) {
        // `LSRegisterURL` 只认 App，撤过的扩展不会跟着回来（2026-12-28 实测）；pluginkit 指名加回这一个。
        let contents = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        tool.arguments = ["-a", contents.appending(path: "Extensions/ToloUI.appex").path]
        tool.terminationHandler = { _ in reply() }
        do { try tool.run() } catch { return reply() }
        // 它卡住的话，窗口会一直转圈，说不出原因。
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if tool.isRunning { tool.terminate() } }
    }

    func endToloInterface(_ pid: Int32, reply: @escaping @Sendable () -> Void) {
        defer { reply() }
        // …/App/Contents/XPCServices/uTermShellAgent.xpc
        let contents = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath().path
        var buffer = [CChar](repeating: 0, count: 4096)
        guard pid > 1, proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0,
              String(cString: buffer) == contents + "/Extensions/ToloUI.appex/Contents/MacOS/ToloUI" else { return }
        kill(pid, SIGKILL)
        for _ in 0..<100 where kill(pid, 0) == 0 { usleep(10_000) }
    }

    /// 等 holder 开始监听（它先监听再起子进程，连得上就说明子进程已经起来了）。
    /// 不知道进程号（管家没答复）时只看连不连得上，等得短一些。
    private func waitForHolder(pid: pid_t?, directory: String, name: String) throws -> FileHandle {
        let deadline = Date().addingTimeInterval(pid == nil ? 1 : Self.spawnWaitSeconds)
        while Date() < deadline {
            if let connected = connect(directory: directory, name: name) { return connected }
            guard pid.map({ kill($0, 0) == 0 }) ?? true else { throw AgentError(String(localized: "holder 启动后立刻退出了，详情见 \(directory)/holder.log")) }
            usleep(5_000)
        }
        if let pid { kill(pid, SIGKILL) }
        throw AgentError(String(localized: "等 holder 就绪超时"))
    }

    func connectSession(namespace: String, id: String, reply: @escaping @Sendable (FileHandle?, String?) -> Void) {
        queue.async {
            do {
                let directory = try self.directory(namespace: namespace)
                let name = try Self.socketName(id: id)
                guard let connected = self.connect(directory: directory, name: name) else {
                    throw AgentError(String(localized: "这个终端已经不在了"))
                }
                reply(connected, nil)
            } catch {
                reply(nil, error.localizedDescription)
            }
        }
    }

    func listSessions(namespace: String, reply: @escaping @Sendable ([String]) -> Void) {
        queue.async {
            guard let directory = try? self.directory(namespace: namespace),
                  let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
                reply([])
                return
            }
            var live: [String] = []
            for name in names where name.hasSuffix(".sock") && name != KeeperProtocol.socketName {
                if let connection = self.connect(directory: directory, name: name) {
                    try? connection.close()
                    live.append(String(name.dropLast(".sock".count)))
                } else {
                    unlink("\(directory)/\(name)")
                }
            }
            reply(live)
        }
    }

    func terminalsStatus(namespaces: [String], reply: @escaping @Sendable (Int, Int) -> Void) {
        queue.async {
            // 辅助程序自己和 uTerm 同组。
            let own = ProcessTree.coalition(of: getpid())
            var total = 0, attached = 0
            for namespace in namespaces {
                guard let directory = try? self.directory(namespace: namespace), let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { continue }
                for name in names where name.hasSuffix(".sock") && name != KeeperProtocol.socketName {
                    guard let connection = self.connect(directory: directory, name: name) else { continue }
                    defer { try? connection.close() }
                    total += 1
                    var pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
                    guard getsockopt(connection.fileDescriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 else { continue }
                    if own != nil, ProcessTree.coalition(of: pid) == own { attached += 1 }
                }
            }
            reply(total, attached)
        }
    }

    // MARK: - 路径

    private static func socketName(id: String) throws -> String {
        // id 来自主程序，但要拼路径，只认 UUID。
        guard UUID(uuidString: id) != nil else { throw AgentError(String(localized: "会话 id 无效")) }
        return id.lowercased() + ".sock"
    }

    private func directory(namespace: String) throws -> String {
        guard !namespace.isEmpty, namespace.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            throw AgentError(String(localized: "命名空间无效"))
        }
        let path = NSHomeDirectory() + "/Library/Application Support/uTerm/sessions/" + namespace
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return path
    }

    // MARK: - 连接

    /// 切进目录用相对路径连：完整路径可能超过 `sun_path` 上限（用户名长的时候）。
    /// 工作目录是进程全局的，所以只在 `queue` 上调；别处都用绝对路径。
    private func connect(directory: String, name: String) -> FileHandle? {
        guard chdir(directory) == 0 else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(name.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            return nil
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let length = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        guard result == 0 else {
            close(fd)
            return nil
        }
        // XPC 编码回复时会 dup 一份，回复发出后这个 FileHandle 释放、关掉这边这份。
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // MARK: - 拉起 holder

    /// holder 是 App 包（tccd 按 bundle id 认它，系统设置里有名字和图标，见 `Config/uterm-holder-Info.plist`），
    /// 可执行文件名不变，按进程名找 holder 的地方不受影响。
    static let holderExecutable = "uterm-holder.app/Contents/MacOS/uterm-holder"

    /// .../uTerm.app/Contents/XPCServices/uTermShellAgent.xpc → .../uTerm.app/Contents/Helpers/<name>
    private func helper(_ name: String) throws -> String {
        let path = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Helpers/\(name)").path
        guard FileManager.default.isExecutableFile(atPath: path) else { throw AgentError(String(localized: "找不到 \(path)")) }
        return path
    }

    /// 起一个终端，等它开始监听。`usesKeeper`：先交给终端管家（起出来的不算在 uTerm 名下），它用不了就自己起，终端总能开。
    private func startHolder(namespace: String, directory: String, name: String, columns: Int, rows: Int, workingDirectory: String,
                             executable: String, argv0: String,
                             environment: [String], controlFD: Int32?, ownsResponsibility: Bool, usesKeeper: Bool) throws -> FileHandle {
        let arguments = [directory, name, String(max(1, columns)), String(max(1, rows)), workingDirectory, executable, argv0]
        let logPath = "\(directory)/holder.log", control = controlFD.map { ($0, Self.childControlFD) }
        let spawn = KeeperRequest.Spawn(arguments: arguments, environment: environment, logPath: logPath, ownsResponsibility: ownsResponsibility,
                                        controlFD: controlFD == nil ? nil : Self.childControlFD)
        switch usesKeeper ? (try? keeper(for: namespace))?.spawn(spawn, control: controlFD) ?? .unavailable : .unavailable {
        case .started(let pid): return try waitForHolder(pid: pid, directory: directory, name: name)
        case .unknown:
            // 交过去了，没等到答复：可能已经起了，再起一个会把它的 socket 顶掉，留下没人管的。
            if let started = try? waitForHolder(pid: nil, directory: directory, name: name) { return started }
        case .unavailable: break
        }
        do {
            let pid = try HolderSpawn.start(try helper(Self.holderExecutable), arguments: arguments, environment: environment, logPath: logPath,
                                            control: control, ownsResponsibility: ownsResponsibility)
            log.info("起 holder \(name, privacy: .public) pid=\(pid) \(executable, privacy: .public) \(columns)×\(rows)")
            return try waitForHolder(pid: pid, directory: directory, name: name)
        } catch let problem as KeeperWire.Failure { throw AgentError(String(localized: "起 holder 失败：\(problem.what)")) }
    }

    /// 只在 `queue` 上用。
    private var keepers: [String: TerminalKeeper] = [:]

    /// 正式用的命名空间才登记成后台项目。测试的（`keeper-` 开头）任务文件放在会话目录里，不进「登录项与扩展」；别的测试不用管家。
    private func keeper(for namespace: String) throws -> TerminalKeeper? {
        if let made = keepers[namespace] { return made }
        let isTemporary = namespace.hasPrefix(Self.temporaryKeeperPrefix)
        guard isTemporary || Self.registeredNamespaces.contains(namespace) else { return nil }
        let owner = AppIdentity.base == AppIdentity.officialBase ? "uTerm" : AppIdentity.base
        let directory = isTemporary ? try self.directory(namespace: namespace) : NSHomeDirectory() + "/Library/Application Support/\(owner)/terminals"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let job = isTemporary ? DetachedJob(label: AppIdentity.keeper + "." + namespace, app: AppIdentity.app, directory: directory) : DetachedJob(label: AppIdentity.keeper, app: AppIdentity.app)
        let made = TerminalKeeper(executable: try helper("uterm-keeper"), directory: directory, job: job, idleSeconds: isTemporary ? 10 : 600, log: log) { [self] in
            connect(directory: directory, name: KeeperProtocol.socketName)
        }
        keepers[namespace] = made
        return made
    }
    private static let temporaryKeeperPrefix = "keeper-"
    /// 正式版，和独立试验包。开发构建照原来的方式起，不往「登录项与扩展」里加东西。
    private static let registeredNamespaces: Set = ["release", "release-ssh", "release-console", "trial"]

    /// 在 launchd 给的环境上补终端相关的几项；PATH 等由登录 shell 自己读 `/etc/zprofile`（path_helper）补全。
    ///
    /// `sessionID`：这个终端在 uTerm 里的编号，写进 `UTERM_SESSION_ID`。终端里跑的 `utermctl` 凭它告诉 uTerm
    /// 「我在哪个终端里」，uTerm 再现查此刻是哪台设备在用这个终端——设备会换，编号不会，所以环境变量里只放编号。
    static func environment(shell: String, sessionID: String? = nil) -> [String] {
        var env = ProcessInfo.processInfo.environment.filter { key, _ in
            !key.hasPrefix("XPC_") && !key.hasPrefix("__CF")
        }
        if let sessionID { env["UTERM_SESSION_ID"] = sessionID }
        env["UTERM_COMPUTE_DOCK"] = "1"
        var rdmaDev = [CChar](repeating: 0, count: 64)
        let rdmaGbps = uterm_rdma_cached_active_port(&rdmaDev, rdmaDev.count)
        if rdmaGbps > 0 {
            let devName = rdmaDev.withUnsafeBufferPointer { buf in
                String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            if !devName.isEmpty { env["UTERM_RDMA_DEVICE"] = devName }
            env["UTERM_RDMA_GBPS"] = String(rdmaGbps)
        }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "uTerm"
        env["SHELL"] = shell
        if env["LANG"] == nil { env["LANG"] = posixLocale() }
        return env.map { "\($0.key)=\($0.value)" }
    }

    /// 「终端」app 的做法：按系统语言与地区拼 `zh_CN.UTF-8` 这种形式；拼不出来就用 en_US.UTF-8。
    static func posixLocale() -> String {
        let locale = Locale.current
        guard let language = locale.language.languageCode?.identifier,
              let region = locale.region?.identifier else { return "en_US.UTF-8" }
        return "\(language)_\(region).UTF-8"
    }
}

nonisolated private struct AgentError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// 各代理进程收画面表面的端口。
private nonisolated final class WindowProxySurfacePorts: @unchecked Sendable {
    private let condition = NSCondition()
    private var ports: [pid_t: mach_port_t] = [:]
    /// 刚起、还没把端口交回来的。
    private var starting: Set<pid_t> = []

    /// 等代理把它的端口交回来，收到或超时后放掉 `rendezvous`。
    func expect(pid: pid_t, on rendezvous: mach_port_t) {
        condition.withLock { _ = starting.insert(pid) }
        Thread.detachNewThread { [self] in
            let port = WindowProxySurfacePort.receive(on: rendezvous, timeoutMillis: 20_000)
            WindowProxySurfacePort.destroyPort(rendezvous)
            condition.withLock {
                starting.remove(pid)
                if let old = ports.removeValue(forKey: pid) { mach_port_deallocate(mach_task_self_, old) }
                ports[pid] = port
                condition.broadcast()
            }
        }
    }

    func send(_ surface: IOSurfaceRef, to pid: pid_t) -> Bool {
        condition.withLock {
            let deadline = Date().addingTimeInterval(2)
            while ports[pid] == nil, starting.contains(pid), condition.wait(until: deadline) {}
            guard let port = ports[pid] else { return false }
            if WindowProxySurfacePort.send(surface, to: port, timeoutMillis: 200) { return true }
            // 代理已经退出（或卡死、端口排满了）。
            ports[pid] = nil
            mach_port_deallocate(mach_task_self_, port)
            return false
        }
    }
}
