import Darwin
import Foundation
import os
import Security

/// 锁屏免密码直操授权插件（`uTermLockUnlock.bundle`）的安装与版本完整性状态。
nonisolated enum RemoteLockUnlockInstallState: String, Sendable {
    case notInstalled
    case outdated
    case installed
}

/// 锁屏免密码直操授权插件（`uTermLockUnlock.bundle`）的 `authorizationdb` 规则拼装、安装状态检查与一次性令牌服务。
///
/// 本文件同时编入 `uTerm`、`uTermRemoteHost`、`uTermShellAgent`（与 `LocalShellAgentProtocol.swift` 相同），
/// 方便单测直接校验 plist 合并与本地 Unix socket 令牌握手；真正写磁盘与调用 `security` / `osascript`
/// 只在无沙盒的 `uTermShellAgent.xpc` 里执行。
nonisolated enum RemoteLockUnlockAuthDB {
    static let pluginBundleName = "uTermLockUnlock.bundle"
    static let installedPluginPath = "/Library/Security/SecurityAgentPlugins/uTermLockUnlock.bundle"
    static let customRightName = "com.uozi.uTerm.LockUnlock"
    static let fallbackBackupRightName = "com.uozi.uTerm.LockUnlock.Fallback"
    static let screensaverRightName = "system.login.screensaver"
    static let fallbackRuleName = "use-login-window-ui"
    static let mechanismSpec = "uTermLockUnlock:invoke,privileged"
    static let pluginVersionInfoKey = "UTermLockUnlockPluginVersion"
    /// 当前 C 授权插件协议版本号：仅在 `uTermLockUnlock.c` 发生协议或安全逻辑升级时递增，
    /// 避免普通 App 发版重签导致二进制 SHA-256 变化后迫使用户反复重新管理员授权。
    static let requiredPluginVersion = 1

    /// 读取插件 `Info.plist` 中的显式协议版本号；首批 v1 插件未写入该键时默认按 `1` 兼容。
    static func pluginVersion(from infoPlist: [String: Any]) -> Int {
        if let value = infoPlist[pluginVersionInfoKey] as? Int, value > 0 {
            return value
        }
        if let number = infoPlist[pluginVersionInfoKey] as? NSNumber, number.intValue > 0 {
            return number.intValue
        }
        if let text = infoPlist[pluginVersionInfoKey] as? String, let parsed = Int(text), parsed > 0 {
            return parsed
        }
        return 1
    }

    static func isPluginVersionCompatible(installed: Int, required: Int = requiredPluginVersion) -> Bool {
        installed >= required
    }

    /// `com.uozi.uTerm.LockUnlock` 权限定义：调用我们的特权授权插件（单次评估，不缓存，失败立即交由 `k-of-n` 下一条处理）。
    static func customRightDictionary() -> [String: Any] {
        [
            "class": "evaluate-mechanisms",
            "comment": "uTerm passwordless screen unlock for paired remote sessions",
            "mechanisms": [mechanismSpec],
            "shared": false,
            "tries": 1,
            "version": 1,
        ]
    }

    static func isCustomRightValid(_ customPlist: [String: Any]) -> Bool {
        guard (customPlist["class"] as? String) == "evaluate-mechanisms",
              let mechanisms = customPlist["mechanisms"] as? [String] else {
            return false
        }
        return mechanisms == [mechanismSpec]
    }

    static func plistData(from dictionary: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
    }

    static func parsePlist(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    /// 构造安装所需的 `system.login.screensaver` 与可选无损备份项 `com.uozi.uTerm.LockUnlock.Fallback`。
    ///
    /// - 若原规则是标准单规则或已是 `k-of-n = 1` 的 `class == "rule"`（如 Apple 默认规则、OpenAI 插件），直接合并且不需要备份项。
    /// - 若原规则不是 `class == "rule"`，或有多条规则且 `k-of-n != 1`（企业 MFA / AND 策略 / Jamf / Duo），
    ///   把完整原字典无损备份到 `com.uozi.uTerm.LockUnlock.Fallback`，令 `system.login.screensaver` 为
    ///   `k-of-n = 1` + `["com.uozi.uTerm.LockUnlock", "com.uozi.uTerm.LockUnlock.Fallback"]`。
    /// - 若当前已处于包装备份状态（重装/更新插件），保持现有备份项不动（`backupFallback == nil`），避免递归覆盖。
    static func prepareInstall(currentScreensaver: [String: Any]) -> (screensaver: [String: Any], backupFallback: [String: Any]?) {
        let rightClass = currentScreensaver["class"] as? String
        let rawRules = rawRuleList(from: currentScreensaver)

        // 已处于无损备份包装态：保留原 Fallback 不覆盖，幂等重排。
        if rightClass == "rule",
           let rawRules,
           rawRules.contains(fallbackBackupRightName),
           (rawRules.count == 1 || (currentScreensaver["k-of-n"] as? Int) == 1) {
            return (screensaver: mergeIntoScreensaverRule(currentScreensaver), backupFallback: nil)
        }

        // 标准单规则或已是 k-of-n = 1 的 rule：直接合并。
        if rightClass == "rule",
           let rawRules, !rawRules.isEmpty,
           (rawRules.count == 1 || (currentScreensaver["k-of-n"] as? Int) == 1) {
            return (screensaver: mergeIntoScreensaverRule(currentScreensaver), backupFallback: nil)
        }

        // 企业策略（非 rule、空 rule、AND 策略或 k-of-n != 1）：完整备份原字典。
        var wrapped: [String: Any] = [
            "class": "rule",
            "k-of-n": 1,
            "rule": [customRightName, fallbackBackupRightName],
            "version": (currentScreensaver["version"] as? Int) ?? 1,
        ]
        if let comment = currentScreensaver["comment"] as? String {
            wrapped["comment"] = comment
        }
        return (screensaver: wrapped, backupFallback: currentScreensaver)
    }

    /// 卸载时无损还原 `system.login.screensaver`：
    /// 若当前引用了 `com.uozi.uTerm.LockUnlock.Fallback` 且存在备份字典，则完整还原原字典；否则精准移除本应用规则。
    static func prepareUninstall(currentScreensaver: [String: Any], backupFallback: [String: Any]?) -> [String: Any] {
        let rules = rawRuleList(from: currentScreensaver) ?? []
        if rules.contains(fallbackBackupRightName) {
            if let backupFallback {
                return backupFallback
            }
            var cleaned = currentScreensaver
            var remaining = rules.filter { $0 != customRightName && $0 != fallbackBackupRightName }
            if remaining.isEmpty {
                remaining = [fallbackRuleName]
            }
            cleaned["class"] = "rule"
            cleaned["rule"] = remaining
            if remaining.count <= 1 {
                cleaned.removeValue(forKey: "k-of-n")
            } else {
                cleaned["k-of-n"] = 1
            }
            return cleaned
        }
        return removeFromScreensaverRule(currentScreensaver)
    }

    /// 以 `k-of-n = 1` 合并进 `system.login.screensaver`：
    /// 完整保留原有规则（`use-login-window-ui` 以及其它第三方规则如 OpenAI 插件），绝不覆盖。
    static func mergeIntoScreensaverRule(_ current: [String: Any]) -> [String: Any] {
        var merged = current
        var rules = extractRules(from: current)
        rules.removeAll { $0 == customRightName }
        rules.insert(customRightName, at: 0)
        if !rules.contains(fallbackRuleName) && rules.count == 1 {
            rules.append(fallbackRuleName)
        }
        merged["class"] = "rule"
        merged["k-of-n"] = 1
        merged["rule"] = rules
        return merged
    }

    /// 卸载时只移除 `com.uozi.uTerm.LockUnlock`，保留其它所有规则；若清空则恢复 `use-login-window-ui`。
    static func removeFromScreensaverRule(_ current: [String: Any]) -> [String: Any] {
        var updated = current
        var rules = extractRules(from: current).filter { $0 != customRightName }
        if rules.isEmpty {
            rules = [fallbackRuleName]
        }
        updated["class"] = "rule"
        updated["rule"] = rules
        if rules.count <= 1 {
            updated.removeValue(forKey: "k-of-n")
        } else {
            updated["k-of-n"] = 1
        }
        return updated
    }

    static func isRuleInstalled(in screensaverPlist: [String: Any]) -> Bool {
        guard (screensaverPlist["class"] as? String) == "rule" else { return false }
        let rules = extractRules(from: screensaverPlist)
        guard rules.contains(customRightName) else { return false }
        if rules.count == 1 { return true }
        return (screensaverPlist["k-of-n"] as? Int) == 1
    }

    private static func rawRuleList(from plist: [String: Any]) -> [String]? {
        if let list = plist["rule"] as? [String] {
            return list
        }
        if let single = plist["rule"] as? String, !single.isEmpty {
            return [single]
        }
        return nil
    }

    private static func extractRules(from plist: [String: Any]) -> [String] {
        if let list = rawRuleList(from: plist), !list.isEmpty {
            return list
        }
        return [fallbackRuleName]
    }
}

/// 跑在无沙盒 `uTermShellAgent.xpc` 里的一次性锁屏放行服务。
///
/// 收到 `uTermRemoteHost`（已验签的 XPC 对端）的 `arm(ttlSeconds:ownerID:)` 后，在
/// `~/Library/Application Support/uTerm/lu/s`（独立 0700 目录 `lu`，socket 权限 0600）挂起一个极短 TTL 的单次令牌，
/// 并持有 `ProcessInfo.beginActivity` 防止 `launchd` 空闲回收 XPC 进程；
/// `authorizationhost` / `authorizationhosthelper` 加载 `uTermLockUnlock.bundle` 连上来发 `UTERM_UNLOCK_V1\n` 时：
/// 1. 清除 `accept()` 继承的 `O_NONBLOCK` 使超时真正生效；
/// 2. 用 `LOCAL_PEERCRED` + `LOCAL_PEERTOKEN` / `LOCAL_PEERPID` 严格验签对端是 Apple 官方系统授权宿主进程
///    （兼容 `uTermLockUnlock.c` 在 `connect()` 期间调用 `pthread_setugid_np(console_uid)` 降权导致的 `cr_uid == getuid()`，
///    同时阻止同 UID 下的任意第三方进程冒领消费令牌）；
/// 3. 原子消费单次令牌（过期或未签发一律回 `DENY\n`），同时释放保活活动；
/// 4. 签发有效才回 `ALLOW\n` 并立即作废。
nonisolated final class RemoteLockUnlockGrantServer: @unchecked Sendable {
    static let shared = RemoteLockUnlockGrantServer()
    static let requestLine = "UTERM_UNLOCK_V1\n"
    static let allowLine = "ALLOW\n"
    static let denyLine = "DENY\n"
    static let maxTTLSeconds: Double = 10.0

    private static let log = Logger(subsystem: "com.uozi.uTerm", category: "lock-unlock")
    private static let systemAuthHostRequirementString =
        "anchor apple and ("
        + "identifier \"com.apple.authorizationhost\" or "
        + "identifier \"com.apple.authorizationhosthelper.arm64\" or "
        + "identifier \"com.apple.authorizationhosthelper.x86_64\" or "
        + "identifier \"com.apple.SecurityAgent\""
        + ")"

    private struct ActiveGrant {
        let tokenID: String
        let ownerID: UUID?
        let deadline: ContinuousClock.Instant
    }

    private let socketPath: String
    private let acceptPeer: @Sendable (_ fd: Int32, _ peerUID: uid_t) -> Bool
    private let stateLock = NSLock()
    private let queue = DispatchQueue(label: "com.uozi.uTerm.lock-unlock-server", qos: .userInteractive)
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var activeGrant: ActiveGrant?
    private var activityToken: NSObjectProtocol?
    private var expiryTimer: DispatchSourceTimer?

    static func defaultSocketPath() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/Application Support/uTerm/lu/s"
    }

    init(socketPath: String = RemoteLockUnlockGrantServer.defaultSocketPath()) {
        self.socketPath = socketPath
        self.acceptPeer = { fd, peerUID in
            RemoteLockUnlockGrantServer.verifySystemAuthHostPeer(fd: fd, peerUID: peerUID)
        }
    }

    init(socketPath: String = RemoteLockUnlockGrantServer.defaultSocketPath(),
         acceptPeerUID: @escaping @Sendable (uid_t) -> Bool) {
        self.socketPath = socketPath
        self.acceptPeer = { _, peerUID in acceptPeerUID(peerUID) }
    }

    /// 严格校验 Unix socket 对端是 Apple 官方签名的系统授权宿主进程（`authorizationhost` / `authorizationhosthelper` / `SecurityAgent`）。
    static func verifySystemAuthHostPeer(fd: Int32, peerUID: uid_t) -> Bool {
        let myUID = getuid()
        guard peerUID == 0 || peerUID == myUID else {
            log.error("拒绝非控制台/root UID 的锁屏解锁连接：peerUID=\(peerUID, privacy: .public)")
            return false
        }
        var req: SecRequirement?
        guard SecRequirementCreateWithString(systemAuthHostRequirementString as CFString, [], &req) == errSecSuccess,
              let requirement = req else {
            log.error("系统授权宿主签名规则初始化失败")
            return false
        }

        // 优先用内核不可伪造的 LOCAL_PEERTOKEN（audit_token_t）；若对端线程在 connect() 时用了 pthread_setugid_np
        // 并在 connect() 后立即恢复了 root 凭证导致 audit_token 与进程级 euid 不一致，再回退到连接存活期的 LOCAL_PEERPID。
        var token = audit_token_t()
        var tokenLen = socklen_t(MemoryLayout<audit_token_t>.size)
        let gotToken = withUnsafeMutablePointer(to: &token) { ptr in
            getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, ptr, &tokenLen) == 0
        } && tokenLen == socklen_t(MemoryLayout<audit_token_t>.size)

        if gotToken {
            let tokenData = withUnsafeBytes(of: &token) { Data($0) }
            var code: SecCode?
            let copyAttrs = [kSecGuestAttributeAudit: tokenData] as CFDictionary
            if SecCodeCopyGuestWithAttributes(nil, copyAttrs, [], &code) == errSecSuccess,
               let code,
               SecCodeCheckValidity(code, [], requirement) == errSecSuccess {
                return true
            }
        }

        var peerPID: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &pidLen) == 0,
              pidLen == socklen_t(MemoryLayout<pid_t>.size),
              peerPID > 0 else {
            log.error("无法读取锁屏解锁连接对端 PID（peerUID=\(peerUID, privacy: .public)）")
            return false
        }
        var pidCode: SecCode?
        let pidAttrs = [kSecGuestAttributePid: peerPID] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, pidAttrs, [], &pidCode) == errSecSuccess,
              let pidCode,
              SecCodeCheckValidity(pidCode, [], requirement) == errSecSuccess else {
            log.error("拒绝非系统授权宿主进程的锁屏解锁连接：pid=\(peerPID, privacy: .public) uid=\(peerUID, privacy: .public)")
            return false
        }
        return true
    }

    deinit {
        stop()
    }

    /// 签发一次短时效解锁令牌（返回 tokenID UUID 字符串），并在尚未监听时拉起 Unix socket。
    func arm(ttlSeconds: Double, ownerID: UUID? = nil) -> String? {
        let clamped = min(max(ttlSeconds, 0.5), Self.maxTTLSeconds)
        let tokenID = UUID().uuidString
        let deadline = ContinuousClock().now + .milliseconds(Int((clamped * 1000).rounded()))

        var oldTimer: DispatchSourceTimer?
        var oldActivity: NSObjectProtocol?
        let armed: Bool = stateLock.withLock {
            guard ensureListeningLocked() else { return false }
            oldTimer = expiryTimer
            expiryTimer = nil
            oldActivity = activityToken
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "uTerm lock-unlock grant"
            )
            activeGrant = ActiveGrant(tokenID: tokenID, ownerID: ownerID, deadline: deadline)

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + clamped)
            timer.setEventHandler { [weak self] in
                self?.expireGrant(tokenID: tokenID)
            }
            expiryTimer = timer
            timer.resume()
            return true
        }

        oldTimer?.cancel()
        if let oldActivity { ProcessInfo.processInfo.endActivity(oldActivity) }
        return armed ? tokenID : nil
    }

    /// 精准作废待用令牌并立即释放保活活动。
    /// - 传入 `tokenID` 时仅作废匹配该 `tokenID` 的令牌；
    /// - 传入 `ownerID` 时仅作废属于该连接的令牌（避免一处断线误伤另一连接的令牌）。
    func disarm(tokenID: String? = nil, ownerID: UUID? = nil) {
        var timerToCancel: DispatchSourceTimer?
        var activityToEnd: NSObjectProtocol?
        stateLock.withLock {
            guard let grant = activeGrant else { return }
            if let tokenID, grant.tokenID != tokenID { return }
            if let ownerID, grant.ownerID != ownerID { return }
            activeGrant = nil
            timerToCancel = expiryTimer
            expiryTimer = nil
            activityToEnd = activityToken
            activityToken = nil
        }
        timerToCancel?.cancel()
        if let activityToEnd { ProcessInfo.processInfo.endActivity(activityToEnd) }
    }

    func stop() {
        var timerToCancel: DispatchSourceTimer?
        var activityToEnd: NSObjectProtocol?
        let (source, fd): (DispatchSourceRead?, Int32) = stateLock.withLock {
            activeGrant = nil
            timerToCancel = expiryTimer
            expiryTimer = nil
            activityToEnd = activityToken
            activityToken = nil
            let src = acceptSource
            acceptSource = nil
            let oldFD = listenFD
            listenFD = -1
            return (src, oldFD)
        }
        timerToCancel?.cancel()
        if let activityToEnd { ProcessInfo.processInfo.endActivity(activityToEnd) }
        source?.cancel()
        if source == nil && fd >= 0 {
            Darwin.close(fd)
        }
        unlink(socketPath)
    }

    private func expireGrant(tokenID: String) {
        var timerToCancel: DispatchSourceTimer?
        var activityToEnd: NSObjectProtocol?
        stateLock.withLock {
            guard activeGrant?.tokenID == tokenID else { return }
            activeGrant = nil
            timerToCancel = expiryTimer
            expiryTimer = nil
            activityToEnd = activityToken
            activityToken = nil
        }
        timerToCancel?.cancel()
        if let activityToEnd { ProcessInfo.processInfo.endActivity(activityToEnd) }
    }

    private func consumeGrantIfValid() -> Bool {
        let now = ContinuousClock().now
        var timerToCancel: DispatchSourceTimer?
        var activityToEnd: NSObjectProtocol?
        let allowed: Bool = stateLock.withLock {
            guard let grant = activeGrant else { return false }
            activeGrant = nil
            timerToCancel = expiryTimer
            expiryTimer = nil
            activityToEnd = activityToken
            activityToken = nil
            return now <= grant.deadline
        }
        timerToCancel?.cancel()
        if let activityToEnd { ProcessInfo.processInfo.endActivity(activityToEnd) }
        return allowed
    }

    /// 必须在持有 `stateLock` 时调用，防止并发 `arm()` 重复创建 socket 互相覆盖。
    private func ensureListeningLocked() -> Bool {
        if listenFD >= 0, acceptSource != nil {
            return true
        }

        let parent = (socketPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: parent,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return false
        }

        // 校验父目录是本用户拥有的真实目录（非符号链接）并显式收紧到 0700，再执行 bind。
        var parentStat = stat()
        guard lstat(parent, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR,
              parentStat.st_uid == getuid(),
              chmod(parent, 0o700) == 0 else {
            return false
        }

        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < capacity else {
            Darwin.close(fd)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in pathBytes.enumerated() {
                raw[index] = byte
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            return false
        }
        guard chmod(socketPath, 0o600) == 0 else {
            Darwin.close(fd)
            unlink(socketPath)
            return false
        }

        guard Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            unlink(socketPath)
            return false
        }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections(on: fd)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        self.listenFD = fd
        self.acceptSource = source
        source.resume()
        return true
    }

    private func acceptPendingConnections(on fd: Int32) {
        while true {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(fd, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                break
            }
            handleClient(fd: clientFD)
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }

        // XNU 上 accept() 会继承监听 socket 的 O_NONBLOCK，必须先清除，SO_RCVTIMEO / SO_SNDTIMEO 才会真正生效。
        let fl = fcntl(fd, F_GETFL, 0)
        if fl >= 0 {
            _ = fcntl(fd, F_SETFL, fl & ~O_NONBLOCK)
        }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 150_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen) == 0,
              cred.cr_version == XUCRED_VERSION,
              acceptPeer(fd, cred.cr_uid) else {
            writeResponse(Self.denyLine, to: fd)
            return
        }

        var buffer = [UInt8](repeating: 0, count: 64)
        var total = 0
        while total < buffer.count {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: total), raw.count - total, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            total += n
            if buffer[..<total].contains(0x0A) { break }
        }

        let text = String(decoding: buffer[..<total], as: UTF8.self)
        guard text == Self.requestLine else {
            Self.log.error("锁屏解锁握手协议不匹配（字节数 \(total, privacy: .public)）")
            writeResponse(Self.denyLine, to: fd)
            return
        }

        let allowed = consumeGrantIfValid()
        Self.log.info("锁屏解锁令牌核验结果：allowed=\(allowed, privacy: .public) peerUID=\(cred.cr_uid, privacy: .public)")
        writeResponse(allowed ? Self.allowLine : Self.denyLine, to: fd)
    }

    private func writeResponse(_ text: String, to fd: Int32) {
        let bytes = Array(text.utf8)
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                sent += n
            }
        }
    }
}

/// 在无沙盒 `uTermShellAgent` 中查询 / 安装 / 卸载 `uTermLockUnlock.bundle` 与 `system.login.screensaver` 规则。
nonisolated enum RemoteLockUnlockInstaller {
    private static let heredocDelimiter = "UTERM_PLIST_EOF"

    static var pluginCodeSigningRequirement: String {
        CodeSigningTeam.requirement(identifiers: ["\(AppIdentity.app).LockUnlock"])
    }

    /// 完整检查已安装插件的存在性、属主（root:wheel）、权限（不可组/他人写）、本团队严格代码签名、
    /// 显式协议版本兼容性，以及 `system.login.screensaver` 与 `com.uozi.uTerm.LockUnlock` 规则完整性。
    static func installState() -> RemoteLockUnlockInstallState {
        let installedBundlePath = RemoteLockUnlockAuthDB.installedPluginPath
        let installedBinaryPath = "\(installedBundlePath)/Contents/MacOS/uTermLockUnlock"

        var binStat = stat()
        let hasBinary = lstat(installedBinaryPath, &binStat) == 0

        let screensaverPlist = readAuthDB(right: RemoteLockUnlockAuthDB.screensaverRightName)
            .flatMap(RemoteLockUnlockAuthDB.parsePlist)
        let ruleInstalled = screensaverPlist.map(RemoteLockUnlockAuthDB.isRuleInstalled(in:)) ?? false

        if !hasBinary && !ruleInstalled {
            return .notInstalled
        }
        guard hasBinary, ruleInstalled else {
            return .outdated
        }

        // 校验已安装二进制：非符号链接、属主 root:wheel、无组/他人写权限、可执行。
        guard (binStat.st_mode & S_IFMT) == S_IFREG,
              binStat.st_uid == 0,
              binStat.st_gid == 0,
              (binStat.st_mode & (S_IWGRP | S_IWOTH)) == 0,
              FileManager.default.isExecutableFile(atPath: installedBinaryPath) else {
            return .outdated
        }

        // 校验已安装 bundle 目录本身也是 root:wheel 且不可组/他人写、非符号链接。
        var bundleStat = stat()
        guard lstat(installedBundlePath, &bundleStat) == 0,
              (bundleStat.st_mode & S_IFMT) == S_IFDIR,
              bundleStat.st_uid == 0,
              bundleStat.st_gid == 0,
              (bundleStat.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            return .outdated
        }

        // 校验 com.uozi.uTerm.LockUnlock 权限项包含精确机制 uTermLockUnlock:invoke,privileged。
        guard let customData = readAuthDB(right: RemoteLockUnlockAuthDB.customRightName),
              let customPlist = RemoteLockUnlockAuthDB.parsePlist(customData),
              RemoteLockUnlockAuthDB.isCustomRightValid(customPlist) else {
            return .outdated
        }

        // 严格验签已安装插件（本团队证书 + 精确 bundle identifier + 完整性），防止篡改且不因 App 升级重签误判过期。
        let installedBundleURL = URL(fileURLWithPath: installedBundlePath, isDirectory: true)
        guard verifyBundledPluginSignature(at: installedBundleURL) else {
            return .outdated
        }

        // 校验显式插件协议版本（仅在 C 插件本身发生协议/安全更新时才要求用户点「更新插件」）。
        let requiredVersion = locateBundledPluginURL()
            .flatMap(readPluginVersion(at:))
            ?? RemoteLockUnlockAuthDB.requiredPluginVersion
        guard let installedVersion = readPluginVersion(at: installedBundleURL),
              RemoteLockUnlockAuthDB.isPluginVersionCompatible(installed: installedVersion, required: requiredVersion) else {
            return .outdated
        }

        return .installed
    }

    /// 已装且版本与规则校验全部通过。
    static func isInstalled() -> Bool {
        installState() == .installed
    }

    /// 从 `uTermShellAgent.xpc` 的 `Bundle.main.bundleURL` 精确定位宿主 `uTerm.app`（严格校验 `bundleIdentifier == AppIdentity.app`，
    /// 绝不盲退目录、绝不信任外部传入路径）。
    static func locateBundledPluginURL() -> URL? {
        guard let appURL = locateMainAppBundleURL() else { return nil }
        let pluginURL = appURL.appendingPathComponent(
            "Contents/Library/Security/\(RemoteLockUnlockAuthDB.pluginBundleName)",
            isDirectory: true
        )
        let binaryPath = pluginURL.appendingPathComponent("Contents/MacOS/uTermLockUnlock").path
        var st = stat()
        guard lstat(binaryPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              FileManager.default.isExecutableFile(atPath: binaryPath) else {
            return nil
        }
        return pluginURL
    }

    private static func locateMainAppBundleURL() -> URL? {
        let mainURL = Bundle.main.bundleURL.standardizedFileURL
        if Bundle(url: mainURL)?.bundleIdentifier == AppIdentity.app {
            return mainURL
        }
        guard mainURL.deletingLastPathComponent().lastPathComponent == "XPCServices" else {
            return nil
        }
        let contentsURL = mainURL.deletingLastPathComponent().deletingLastPathComponent()
        guard contentsURL.lastPathComponent == "Contents" else {
            return nil
        }
        let enclosingURL = contentsURL.deletingLastPathComponent()
        let enclosingID = Bundle(url: enclosingURL)?.bundleIdentifier
        if enclosingID == AppIdentity.app {
            return enclosingURL
        }
        // `uTerm.app/Contents/Helpers/uTermRemoteHost.app/Contents/XPCServices/uTermShellAgent.xpc`
        if enclosingID == AppIdentity.remoteHost,
           enclosingURL.deletingLastPathComponent().lastPathComponent == "Helpers" {
            let outerContentsURL = enclosingURL.deletingLastPathComponent().deletingLastPathComponent()
            guard outerContentsURL.lastPathComponent == "Contents" else {
                return nil
            }
            let outerAppURL = outerContentsURL.deletingLastPathComponent()
            if Bundle(url: outerAppURL)?.bundleIdentifier == AppIdentity.app {
                return outerAppURL
            }
        }
        return nil
    }

    private static func verifyBundledPluginSignature(at pluginURL: URL) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(pluginURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return false
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(pluginCodeSigningRequirement as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            return false
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(staticCode, flags, requirement) == errSecSuccess
    }

    /// 走一次系统管理员弹窗把包内已验签的 `uTermLockUnlock.bundle` 原子装进 `/Library/Security/SecurityAgentPlugins/`，
    /// 并通过内联单引号 heredoc 写入 `authorizationdb`（零 `$TMPDIR` 临时文件，支持企业策略无损备份）。
    static func install() -> (Bool, String?) {
        guard let bundledPluginURL = locateBundledPluginURL() else {
            return (false, String(localized: "找不到应用内嵌的锁屏解锁插件（uTermLockUnlock.bundle）"))
        }
        guard verifyBundledPluginSignature(at: bundledPluginURL) else {
            return (false, String(localized: "内嵌锁屏解锁插件签名校验未通过"))
        }
        guard let currentData = readAuthDB(right: RemoteLockUnlockAuthDB.screensaverRightName),
              let currentPlist = RemoteLockUnlockAuthDB.parsePlist(currentData) else {
            return (false, String(localized: "无法读取系统锁屏授权规则"))
        }

        let plan = RemoteLockUnlockAuthDB.prepareInstall(currentScreensaver: currentPlist)
        let customRight = RemoteLockUnlockAuthDB.customRightDictionary()
        let requirement = pluginCodeSigningRequirement

        do {
            let customXML = try xmlPlistString(from: customRight)
            let screensaverXML = try xmlPlistString(from: plan.screensaver)
            let backupSection: String
            if let backup = plan.backupFallback {
                let backupXML = try xmlPlistString(from: backup)
                backupSection = """
                /usr/bin/security authorizationdb write \(shellQuote(RemoteLockUnlockAuthDB.fallbackBackupRightName)) <<'\(heredocDelimiter)'
                \(backupXML)\(heredocDelimiter)
                """
            } else {
                backupSection = ""
            }

            let destPath = RemoteLockUnlockAuthDB.installedPluginPath
            let script = """
            set -euo pipefail
            dest=\(shellQuote(destPath))
            stage="/Library/Security/SecurityAgentPlugins/.uTermLockUnlock.tmp.$$"
            backup="/Library/Security/SecurityAgentPlugins/.uTermLockUnlock.old.$$"
            cleanup() {
              /bin/rm -rf "$stage" "$backup"
            }
            trap cleanup EXIT
            /bin/mkdir -p /Library/Security/SecurityAgentPlugins
            /bin/rm -rf "$stage" "$backup"
            /usr/bin/ditto \(shellQuote(bundledPluginURL.path)) "$stage"
            /usr/sbin/chown -R root:wheel "$stage"
            /bin/chmod -R a+rX,go-w "$stage"
            /usr/bin/codesign --verify --deep --strict -R=\(shellQuote(requirement)) "$stage"
            if [ -e "$dest" ] || [ -L "$dest" ]; then
              /bin/mv "$dest" "$backup"
            fi
            if ! /bin/mv "$stage" "$dest"; then
              if [ -e "$backup" ] || [ -L "$backup" ]; then
                /bin/mv "$backup" "$dest" || true
              fi
              exit 1
            fi
            /bin/rm -rf "$backup"
            \(backupSection)
            /usr/bin/security authorizationdb write \(shellQuote(RemoteLockUnlockAuthDB.customRightName)) <<'\(heredocDelimiter)'
            \(customXML)\(heredocDelimiter)
            /usr/bin/security authorizationdb write \(shellQuote(RemoteLockUnlockAuthDB.screensaverRightName)) <<'\(heredocDelimiter)'
            \(screensaverXML)\(heredocDelimiter)
            """
            let (ok, err) = runElevatedShell(script)
            guard ok else { return (false, err) }
            return installState() == .installed ? (true, nil) : (false, String(localized: "安装完成后校验未通过"))
        } catch {
            return (false, error.localizedDescription)
        }
    }

    static func uninstall() -> (Bool, String?) {
        // 读不到现行 system.login.screensaver 时必须中止，绝不删除 customRight 或 .bundle，防止系统锁屏失效。
        guard let currentData = readAuthDB(right: RemoteLockUnlockAuthDB.screensaverRightName),
              let currentPlist = RemoteLockUnlockAuthDB.parsePlist(currentData) else {
            return (false, String(localized: "无法读取系统锁屏授权规则，已中止卸载以防锁屏异常"))
        }

        let backupFallback = readAuthDB(right: RemoteLockUnlockAuthDB.fallbackBackupRightName)
            .flatMap(RemoteLockUnlockAuthDB.parsePlist)
        let restoredScreensaver = RemoteLockUnlockAuthDB.prepareUninstall(
            currentScreensaver: currentPlist,
            backupFallback: backupFallback
        )

        do {
            let screensaverXML = try xmlPlistString(from: restoredScreensaver)
            let script = """
            set -euo pipefail
            /usr/bin/security authorizationdb write \(shellQuote(RemoteLockUnlockAuthDB.screensaverRightName)) <<'\(heredocDelimiter)'
            \(screensaverXML)\(heredocDelimiter)
            /usr/bin/security authorizationdb remove \(shellQuote(RemoteLockUnlockAuthDB.customRightName)) || true
            /usr/bin/security authorizationdb remove \(shellQuote(RemoteLockUnlockAuthDB.fallbackBackupRightName)) || true
            /bin/rm -rf \(shellQuote(RemoteLockUnlockAuthDB.installedPluginPath))
            """
            let (ok, err) = runElevatedShell(script)
            return ok ? (true, nil) : (false, err)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private static func readPluginVersion(at bundleURL: URL) -> Int? {
        let infoURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let plist = RemoteLockUnlockAuthDB.parsePlist(data) else {
            return nil
        }
        return RemoteLockUnlockAuthDB.pluginVersion(from: plist)
    }

    private static func xmlPlistString(from dictionary: [String: Any]) throws -> String {
        let data = try RemoteLockUnlockAuthDB.plistData(from: dictionary)
        guard let rawXML = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        // PropertyListSerialization 的 XML 缩进使用 '\t'，这里规范化为空格，
        // 元素内部若偶有 '\t' / '\r' 则转为 XML 实体以保证无损还原且不含 < 0x20 控制字符（'\n' 除外）。
        let normalizedLines = rawXML.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            var leadingTabs = 0
            for ch in line {
                if ch == "\t" {
                    leadingTabs += 1
                } else {
                    break
                }
            }
            let body = line.dropFirst(leadingTabs)
                .replacingOccurrences(of: "\t", with: "&#9;")
                .replacingOccurrences(of: "\r", with: "&#13;")
            return String(repeating: "  ", count: leadingTabs) + body
        }
        var xml = normalizedLines.joined(separator: "\n")
        if !xml.hasSuffix("\n") {
            xml.append("\n")
        }
        guard !xml.contains(heredocDelimiter) else {
            throw CocoaError(.formatting)
        }
        guard !containsIllegalControlCharacters(xml) else {
            throw CocoaError(.formatting)
        }
        return xml
    }

    private static func containsIllegalControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            scalar.value < 0x20 && scalar.value != 0x0A
        }
    }

    private static func readAuthDB(right: String) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["authorizationdb", "read", right]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, !data.isEmpty else { return nil }
            return data
        } catch {
            return nil
        }
    }

    private static func runElevatedShell(_ shellScript: String) -> (Bool, String?) {
        guard !containsIllegalControlCharacters(shellScript) else {
            return (false, String(localized: "管理员执行脚本包含非法控制字符"))
        }
        let escaped = shellScript
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        let appleScript = "do shell script \"\(escaped)\" with administrator privileges"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", appleScript]
        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe
        do {
            try process.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus == 0 { return (true, nil) }
            let message = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (false, message.isEmpty ? String(localized: "管理员授权已取消或执行失败") : message)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// 当前控制台用户安全隔区 `MobileKeyBag` 的状态探测与无界面密码解封。
///
/// 背景：Apple Silicon 锁屏时 `loginwindow` 会锁定 UID 对应的 `MobileKeyBag`（`MKBGetDeviceLockState` 返回 `1`）。
/// 免密码授权插件放行 `system.login.screensaver` 只解开 GUI 桌面锁，SEP 硬件在数学上必须拿到真实登录密码才能解封 Class A（`akpu`）密钥；
/// 而 1Password 等应用弹出的 `coreautha` 只调 `MKBVerifyPassword` 验密、从不调 `MKBUnlockDevice`，导致 `ctkd` 解密失败（`-25308` / `e00002e2`）陷入无限重弹死循环。
///
/// 解法：当用户在 uTerm 验证条填入密码时，若检测到 `MobileKeyBag` 仍锁着，通过 `AuthorizationCopyRights` 以纯非交互标志 `[.extendRights]`
///（严禁传 `.interactionAllowed`，保证即使密码输错也绝对不弹任何系统 UI）携带预填 `username` + `password` 评估 `system.login.screensaver`。
/// `authd` 对 `system.login.*` 自动注入 `require-keybag-unlock`，跳过 `SecurityAgent` UI 直达 `authorizationhost` 的 `builtin:authenticate,privileged`，
/// 由系统原生 `_authenticateUsingOTI` / `_performAksUnlock` 完成 SEP Keybag 解封。
nonisolated enum RemoteSessionKeybag {
    private static let log = Logger(subsystem: "com.uozi.uTerm", category: "lock-unlock")
    private static let unlockLock = NSLock()

    /// 读取 `MobileKeyBag.framework` 的 `MKBGetDeviceLockState(NULL)` 原始值：
    /// `0` = Unlocked，`1` = Locked，`2` = Locking，`3` = Disabled；框架不可用时返回 `nil`。
    static func rawLockState() -> Int32? {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/MobileKeyBag.framework/MobileKeyBag", RTLD_LAZY),
              let sym = dlsym(handle, "MKBGetDeviceLockState") else {
            return nil
        }
        typealias Fn = @convention(c) (CFDictionary?) -> Int32
        let getState = unsafeBitCast(sym, to: Fn.self)
        return getState(nil)
    }

    static func isLocked(rawState: Int32?) -> Bool {
        guard let state = rawState else { return false }
        return state == 1 || state == 2
    }

    static func isLocked() -> Bool {
        isLocked(rawState: rawLockState())
    }

    static func currentAccountName() -> String {
        if let pw = getpwuid(getuid()), let cName = pw.pointee.pw_name {
            let name = String(cString: cName)
            if !name.isEmpty { return name }
        }
        return NSUserName()
    }

    /// 若当前 `MobileKeyBag` 处于锁定态，使用给定登录密码无界面解封；本来已解锁时立即返回 `true`。
    @discardableResult
    static func unlockIfNeeded(password: String) -> Bool {
        guard !password.isEmpty else { return false }
        guard isLocked() else { return true }

        return unlockLock.withLock {
            guard isLocked() else { return true }
            let username = currentAccountName()
            guard !username.isEmpty else { return false }

            var authRef: AuthorizationRef?
            let createStatus = AuthorizationCreate(nil, nil, [], &authRef)
            guard createStatus == errAuthorizationSuccess, let auth = authRef else {
                log.error("初始化 Keybag 解封 AuthorizationRef 失败：status=\(createStatus, privacy: .public)")
                return false
            }
            defer { AuthorizationFree(auth, [.destroyRights]) }

            let userBytes = Array(username.utf8CString)
            var passBytes = Array(password.utf8CString)
            defer {
                passBytes.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress, raw.count > 0 {
                        _ = memset_s(base, raw.count, 0, raw.count)
                    }
                }
            }

            let status: OSStatus = userBytes.withUnsafeBufferPointer { userBuf in
                passBytes.withUnsafeMutableBufferPointer { passBuf in
                    guard let userPtr = userBuf.baseAddress,
                          let passPtr = passBuf.baseAddress else {
                        return errAuthorizationInternal
                    }
                    let userLen = max(0, userBuf.count - 1)
                    let passLen = max(0, passBuf.count - 1)
                    return kAuthorizationEnvironmentUsername.withCString { kUser in
                        kAuthorizationEnvironmentPassword.withCString { kPass in
                            var envItems = [
                                AuthorizationItem(
                                    name: kUser,
                                    valueLength: userLen,
                                    value: UnsafeMutableRawPointer(mutating: userPtr),
                                    flags: 0
                                ),
                                AuthorizationItem(
                                    name: kPass,
                                    valueLength: passLen,
                                    value: UnsafeMutableRawPointer(passPtr),
                                    flags: 0
                                ),
                            ]
                            return envItems.withUnsafeMutableBufferPointer { envBuf in
                                var env = AuthorizationEnvironment(
                                    count: UInt32(envBuf.count),
                                    items: envBuf.baseAddress
                                )
                                return RemoteLockUnlockAuthDB.screensaverRightName.withCString { rightName in
                                    var rightItem = AuthorizationItem(
                                        name: rightName,
                                        valueLength: 0,
                                        value: nil,
                                        flags: 0
                                    )
                                    return withUnsafeMutablePointer(to: &rightItem) { rightPtr in
                                        var rights = AuthorizationRights(count: 1, items: rightPtr)
                                        // 关键：只传 `.extendRights`，绝不传 `.interactionAllowed`，跳过 SecurityAgent UI 直达 builtin:authenticate,privileged。
                                        return AuthorizationCopyRights(auth, &rights, &env, [.extendRights], nil)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            let unlockedNow = !isLocked()
            if unlockedNow || status == errAuthorizationSuccess {
                log.notice("已无界面解封会话 MobileKeyBag（unlocked=\(unlockedNow, privacy: .public) status=\(status, privacy: .public)）")
                return true
            } else {
                log.notice("无界面解封会话 MobileKeyBag 未通过（status=\(status, privacy: .public)）")
                return false
            }
        }
    }
}

/// 主程序（`uTerm`）与远控进程（`uTermRemoteHost`）共用的 XPC 桥接：把锁屏免密码解锁的令牌签发、
/// 安装状态检查与管理员安装委托给内嵌的无沙盒 `uTermShellAgent.xpc`。
nonisolated final class RemoteLockUnlockClient: @unchecked Sendable {
    static let shared = RemoteLockUnlockClient()

    private let lock = NSLock()
    private var connection: NSXPCConnection?

    private func proxy(onError: @escaping @Sendable (Error) -> Void) -> (any LocalShellAgentProtocol)? {
        lock.withLock {
            if connection == nil {
                let conn = NSXPCConnection(serviceName: LocalShellAgent.serviceName)
                conn.remoteObjectInterface = NSXPCInterface(with: LocalShellAgentProtocol.self)
                conn.invalidationHandler = { @Sendable [weak self] in
                    self?.lock.withLock { self?.connection = nil }
                }
                conn.resume()
                self.connection = conn
            }
            return connection?.remoteObjectProxyWithErrorHandler(onError) as? any LocalShellAgentProtocol
        }
    }

    func installState() async -> RemoteLockUnlockInstallState {
        await queryInstallState() ?? .notInstalled
    }

    /// 同 `installState`，但辅助服务没答上来时是 nil，不当成「没装」。
    func queryInstallState() async -> RemoteLockUnlockInstallState? {
        await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock<Bool>(initialState: false)
            let finish: @Sendable (RemoteLockUnlockInstallState?) -> Void = { value in
                let first = done.withLock { flag -> Bool in
                    guard !flag else { return false }
                    flag = true
                    return true
                }
                if first { continuation.resume(returning: value) }
            }
            guard let proxy = proxy(onError: { _ in finish(nil) }) else {
                return finish(nil)
            }
            proxy.lockUnlockPluginState { raw in
                finish(RemoteLockUnlockInstallState(rawValue: raw))
            }
        }
    }

    func arm(ttlSeconds: Double = 6.0) async -> String? {
        await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock<Bool>(initialState: false)
            let finish: @Sendable (String?) -> Void = { value in
                let first = done.withLock { flag -> Bool in
                    guard !flag else { return false }
                    flag = true
                    return true
                }
                if first { continuation.resume(returning: value) }
            }
            guard let proxy = proxy(onError: { _ in finish(nil) }) else {
                return finish(nil)
            }
            proxy.armLockUnlock(ttlSeconds: ttlSeconds) { finish($0) }
        }
    }

    func disarm(tokenID: String? = nil) async {
        await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock<Bool>(initialState: false)
            let finish: @Sendable () -> Void = {
                let first = done.withLock { flag -> Bool in
                    guard !flag else { return false }
                    flag = true
                    return true
                }
                if first { continuation.resume() }
            }
            guard let proxy = proxy(onError: { _ in finish() }) else {
                return finish()
            }
            proxy.disarmLockUnlock(tokenID: tokenID) { finish() }
        }
    }

    func install() async -> (Bool, String?) {
        await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock<Bool>(initialState: false)
            let finish: @Sendable (Bool, String?) -> Void = { ok, err in
                let first = done.withLock { flag -> Bool in
                    guard !flag else { return false }
                    flag = true
                    return true
                }
                if first { continuation.resume(returning: (ok, err)) }
            }
            guard let proxy = proxy(onError: { finish(false, $0.localizedDescription) }) else {
                return finish(false, String(localized: "无法连接辅助程序"))
            }
            proxy.installLockUnlockPlugin { ok, err in finish(ok, err) }
        }
    }

    func uninstall() async -> (Bool, String?) {
        await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock<Bool>(initialState: false)
            let finish: @Sendable (Bool, String?) -> Void = { ok, err in
                let first = done.withLock { flag -> Bool in
                    guard !flag else { return false }
                    flag = true
                    return true
                }
                if first { continuation.resume(returning: (ok, err)) }
            }
            guard let proxy = proxy(onError: { finish(false, $0.localizedDescription) }) else {
                return finish(false, String(localized: "无法连接辅助程序"))
            }
            proxy.uninstallLockUnlockPlugin { ok, err in finish(ok, err) }
        }
    }

    func unlockSessionKeybagIfNeeded(password: String) async -> Bool {
        guard !password.isEmpty else { return false }
        return await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock<Bool>(initialState: false)
            let finish: @Sendable (Bool) -> Void = { ok in
                let first = done.withLock { flag -> Bool in
                    guard !flag else { return false }
                    flag = true
                    return true
                }
                if first { continuation.resume(returning: ok) }
            }
            guard let proxy = proxy(onError: { _ in finish(false) }) else {
                return finish(false)
            }
            proxy.unlockSessionKeybagIfNeeded(password: password) { ok in finish(ok) }
        }
    }
}
