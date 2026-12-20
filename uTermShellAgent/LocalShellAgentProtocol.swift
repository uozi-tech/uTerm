import Foundation
import IOSurface

/// 本机 shell 辅助程序（`uTermShellAgent.xpc`）的约定。
///
/// 主程序是沙盒 app，它直接派生的 shell 也关在沙盒里（读不到主目录、很多命令跑不了），所以由这个不带沙盒的
/// 内嵌 XPC 服务拉起 `uterm-holder`，由 holder 持有 PTY 并跑登录 shell。holder 脱离 XPC 服务独立运行：
/// uTerm 退出、崩溃、被替换，shell 都不受影响，下次打开接回来。
///
/// 这个服务本身随 uTerm 生灭，只做两件事：拉起 holder；替沙盒里的主程序连上 holder 的 socket，把 fd 交过去
///（沙盒 app 连不了容器外的 Unix socket）。之后主程序直接和 holder 说话，线上格式见 `HolderProtocol`。
///
/// 为什么不用 LaunchAgent：沙盒 app 用 `SMAppService` 注册不带沙盒的代理会被后台任务管理拒绝
///（macOS 14.2 起，报 Operation not permitted）。
///
/// 这个文件同时编进主程序与辅助程序（`uTermShellAgent` 文件夹对 uTerm target 只放行它）。
nonisolated enum LocalShellAgent {
    /// XPC 服务名 = 辅助程序的 bundle id（`NSXPCConnection(serviceName:)` 用）。
    static let serviceName = AppIdentity.shellAgent
    /// 只接受同一团队签名的 uTerm 主程序来连：起的是这个用户的登录 shell，不能谁都能要。远控进程（`uTermRemoteHost`）包里
    /// 也嵌了一份这个服务，替它执行远程文件请求，所以也放行它。
    static let clientRequirement =
        CodeSigningTeam.requirement(identifiers: [AppIdentity.app, AppIdentity.remoteHost])
}

@objc nonisolated protocol LocalShellAgentProtocol {
    /// 探活：设置页据此显示「辅助进程正常」。回辅助进程的版本号。
    func ping(reply: @escaping @Sendable (String) -> Void)
    /// 连上会话 `id`；还没有就新起一个（用户的登录 shell，工作目录是 `directory`，nil = 主目录）。成功回（到 holder 的连接，nil）。
    /// `namespace` 隔开互不相干的 uTerm（正式版一份，每个 Debug 构建路径一份）。
    /// `ownsResponsibility`：新会话自己当责任进程，见 `LocalShellNetworkPolicy`。接回已有会话时不起作用。
    func openSession(namespace: String, id: String, directory: String?, columns: Int, rows: Int, ownsResponsibility: Bool,
                     reply: @escaping @Sendable (FileHandle?, String?) -> Void)
    /// SSH 会话版的 `openSession`：`id` 已有会话就只回（到 holder 的连接，nil，nil）；否则起一个跑 `uterm-ssh` 的 holder，
    /// 回（到 holder 的连接，控制通道，nil）。App 经控制通道把连接参数交给 `uterm-ssh`，见 `SSHBridgeMessage`。
    func openSSHSession(namespace: String, id: String, columns: Int, rows: Int,
                        reply: @escaping @Sendable (FileHandle?, FileHandle?, String?) -> Void)
    /// 只连已有的会话，没有就报错。
    func connectSession(namespace: String, id: String, reply: @escaping @Sendable (FileHandle?, String?) -> Void)
    /// 列出活着的会话 id。连不上的（holder 已经不在）顺手清掉 socket 文件。
    func listSessions(namespace: String, reply: @escaping @Sendable ([String]) -> Void)
    /// 远控文件服务：一条打包好的请求进、一条打包好的应答出（格式见 `RemoteFileWire`，执行在 `RemoteFileService`）。
    /// 主程序在沙盒里读不到主目录，文件操作和跑命令都得在这边做。该不该放行由主程序在转发之前判断。
    func fileRequest(_ payload: Data, reply: @escaping @Sendable (Data) -> Void)
    /// 同上，但只放行落在 `scope`（JSON 编码的 `RemoteFileScope`）里的请求：主控端把几个文件夹共享给被控的 Mac 时用。
    /// 路径要解析掉符号链接才能判断在不在范围里，沙盒里的主程序做不了，所以检查也在这边做。
    func scopedFileRequest(_ payload: Data, scope: Data, reply: @escaping @Sendable (Data) -> Void)
    /// 用户在本机终端里 ⌘ 点了一个路径（绝对路径）：文件用系统默认的 App 打开，目录与不该直接打开的东西在 Finder 里显示
    /// （规则见 `LocalPathOpenPolicy`）。沙盒里的主程序看不到主目录，打开也得在这边做。回 false = 不存在或打不开。
    func openLocalPath(_ path: String, reply: @escaping @Sendable (Bool) -> Void)
    /// 查询本机雷电 RDMA 状态与端口信息（`rdma_ctl status` 与 `ibv_devinfo -v`）。
    /// 主程序在沙盒里调不了这些系统工具，由辅助程序查询后以 JSON 编码的 `LocalRDMADiagnostics` 返回。
    func rdmaDiagnostics(reply: @escaping @Sendable (Data) -> Void)
    /// 准备一条 2-QP UC 雷电 RDMA 会话（进入 INIT 并预挂 QP0 接收缓冲），返回 JSON 编码的 `LocalRDMASessionEndpoint`。
    func rdmaPrepareSession(id: String, preferredDevice: String?, isSender: Bool, stripBytes: Int,
                            reply: @escaping @Sendable (Data?, String?) -> Void)
    /// 将已准备好的 RDMA 会话迁至 RTR → RTS；发送端附带 QP0 PING/PONG 物理可达探活，接收端启动混合唤醒轮询线程。
    func rdmaConnectSession(id: String, peerEndpoint: Data, probeTimeoutMillis: Int,
                            reply: @escaping @Sendable (String?) -> Void)
    /// 经 RDMA QP1 零拷贝发送一张 `IOSurface` 的脏条带（`header` 为 JSON 编码的 `LocalRDMAFrameHeader`），
    /// 返回 JSON 编码的 `LocalRDMASendResult`。
    func rdmaSendFrame(id: String, surface: IOSurface, header: Data,
                       reply: @escaping @Sendable (Data?, String?) -> Void)
    /// 等待接收端收到下一帧完整 RDMA `IOSurface`（超时且会话存活返回 `(nil, nil, nil)`，出错返回错误文案）。
    func rdmaReceiveNextFrame(id: String, timeoutMillis: Int,
                              reply: @escaping @Sendable (IOSurface?, Data?, String?) -> Void)
    /// 唤醒进入空闲休眠的 RDMA 轮询线程。
    func rdmaWakeSession(id: String)
    /// 主控端 → 被控端：经 RDMA QP0 直发远程桌面输入事件（1…176 字节，免 XPC 回复往返、微秒级送达）。
    func rdmaSendInput(id: String, channel: UInt32, sequence: UInt32, payload: Data)
    /// 被控端：等待主控端经 RDMA QP0 发来的下一条输入事件（超时返回 `(0, 0, nil, nil)`，出错返回错误文案）。
    func rdmaReceiveNextInput(id: String, timeoutMillis: Int,
                              reply: @escaping @Sendable (UInt32, UInt32, Data?, String?) -> Void)
    /// 主控端：经 RDMA QP0 PING/PONG 实测雷电直连真实往返耗时（微秒；`0` 表示超时/失败）。
    func rdmaMeasureRTT(id: String, timeoutMillis: Int,
                        reply: @escaping @Sendable (UInt32, String?) -> Void)
    /// 主控端：上报本地 `CAMetalDisplayLink` 的下一帧 VBlank 目标时间戳（纳秒）与刷新周期（纳秒），供 QP0 PING 同步被控端相位。
    func rdmaUpdateVBlank(id: String, targetNanos: UInt64, periodNanos: UInt32)
    /// 关闭并释放指定 RDMA 会话占用的 QP / CQ / MR 与 `IOSurface` 池。
    func rdmaCloseSession(id: String, reply: @escaping @Sendable () -> Void)
    /// QP2 大文件直传接收阶段 1：预挂 1 MiB 接收缓冲，支持传入沙盒已打开的 `handle` 或无沙盒解析的 `path`，返回传输令牌。
    func rdmaBulkPrepareReceive(id: String, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                                reply: @escaping @Sendable (UInt64, String?) -> Void)
    /// QP2 大文件直传接收阶段 2：收齐全部数据块写入文件并计算 SHA-256，返回 JSON 编码的 `LocalRDMABulkTransferResult`。
    func rdmaBulkFinishReceive(id: String, token: UInt64, timeoutMillis: Int,
                               reply: @escaping @Sendable (Data?, String?) -> Void)
    /// 取消已预挂但对端协调失败的 QP2 接收任务。
    func rdmaBulkCancelReceive(id: String, token: UInt64)
    /// QP2 大文件直传发送：按 1 MiB 流水线读取文件并发送，返回 JSON 编码的 `LocalRDMABulkTransferResult`。
    func rdmaBulkSend(id: String, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64, timeoutMillis: Int,
                      reply: @escaping @Sendable (Data?, String?) -> Void)
    /// 阶段 3：拉起独立 Dock & ⌘Tab 窗口投影代理进程（`Helpers/uTermWindowProxy.app`），
    /// 返回与代理进程直连的匿名内核 socketpair 控制端 `FileHandle` 及子进程 PID（无额外端口、主进程退出即自动清理）。
    /// `iconPNG`：远端 App 的图标，写给代理的壳。程序坞里最小化窗口的角标只认 App 起来之前包上就有的图标。
    func spawnWindowProxy(appName: String, macName: String, iconPNG: Data?,
                          reply: @escaping @Sendable (FileHandle?, Int32, String?) -> Void)
    /// 把一块画面表面交给 `spawnWindowProxy` 起的代理进程（经 mach port，见 `WindowProxySurfacePort`）。
    /// 回 true 时它已经排在代理的端口里，之后只发表面编号代理就认得。
    func shareSurfaceWithWindowProxy(pid: Int32, surface: IOSurface, reply: @escaping @Sendable (Bool) -> Void)
    /// 锁屏免密码直操：签发一次性短时效令牌并拉起 `lu/s` 供 `uTermLockUnlock.bundle` 校验；成功回 tokenID（UUID 字符串），失败回 nil。
    func armLockUnlock(ttlSeconds: Double, reply: @escaping @Sendable (String?) -> Void)
    /// 立刻作废待用的锁屏解锁令牌；`tokenID` 非空时精准匹配，`nil` 时仅作废当前连接持有的令牌。
    func disarmLockUnlock(tokenID: String?, reply: @escaping @Sendable () -> Void)
    /// 检查 `uTermLockUnlock.bundle`（属主、权限、二进制 SHA-256）与 `authorizationdb` 规则完整状态（`RemoteLockUnlockInstallState.rawValue`）。
    func lockUnlockPluginState(reply: @escaping @Sendable (String) -> Void)
    /// 检查 `uTermLockUnlock.bundle` 与 `system.login.screensaver` 规则是否已装好且为最新版本。
    func lockUnlockPluginInstalled(reply: @escaping @Sendable (Bool) -> Void)
    /// 仅主程序 `uTerm` 可调用：走一次系统管理员授权将包内已验签的 `uTermLockUnlock.bundle` 装入 `/Library/Security/SecurityAgentPlugins/` 并写入规则。
    func installLockUnlockPlugin(reply: @escaping @Sendable (Bool, String?) -> Void)
    /// 仅主程序 `uTerm` 可调用：卸载 `uTermLockUnlock.bundle` 并无损还原 `system.login.screensaver` 规则。
    func uninstallLockUnlockPlugin(reply: @escaping @Sendable (Bool, String?) -> Void)
    /// 免密码解锁桌面后，若当前会话的安全隔区 `MobileKeyBag` 仍处于锁定态（会导致 1Password / `ctkd` `akpu` 密钥报 `-25308`、`coreautha` 死循环），
    /// 用主控端单次传入的登录密码无界面评估 `system.login.screensaver`（不带 `.interactionAllowed`，零弹窗）触发 `authorizationhost` 解封 Keybag。
    /// Keybag 已处于解锁态时 0 ms 直接返回 `true`。密码只在内存中使用一次，用毕清零，不落盘不记日志。
    func unlockSessionKeybagIfNeeded(password: String, reply: @escaping @Sendable (Bool) -> Void)
}

/// XPC 与 `uTermShellAgent` 之间交换的本地/对端 2-QP RDMA 会话端点描述。
nonisolated struct LocalRDMASessionEndpoint: Codable, Equatable, Sendable {
    var deviceName: String
    var portNum: UInt8 = 1
    var gidIndex: UInt8 = 0
    var gidHex: String
    var controlQPN: UInt32
    var controlPSN: UInt32
    var pixelQPN: UInt32
    var pixelPSN: UInt32
    var mtu: Int = 4096
    var stripBytes: Int = 1024 * 1024
    var maxMRBytes: UInt64 = 15_728_640
    var linkGbps: Int? = nil
    var bulkQPN: UInt32? = nil
    var bulkPSN: UInt32? = nil
    var bulkChunkBytes: Int? = nil
}

/// QP2 大文件直传完成后的统计与 SHA-256 校验值。
nonisolated struct LocalRDMABulkTransferResult: Codable, Equatable, Sendable {
    var bytesTransferred: UInt64
    var sha256Hex: String
}

/// XPC 与 `uTermShellAgent` 之间传递的一帧 RDMA 像素元数据。
/// 热路径使用 64 字节定长小端二进制编解码（`encodeWire` / `decodeWire`），消除每帧多次 JSON 序列化开销；
/// 同时保留 `Codable` 向下兼容 JSON。
nonisolated struct LocalRDMAFrameHeader: Codable, Equatable, Sendable {
    var channel: UInt32
    var slot: UInt32
    var sequence: UInt32
    var width: Int
    var height: Int
    var bytesPerRow: Int
    var pixelFormat: UInt32
    var totalBytes: Int
    var dirtyStripMask: UInt64
    var captureNanos: UInt64
    var rxMicros: UInt32 = 0
    var transferredBytes: Int = 0

    private static let binaryMagic: UInt32 = 0x5244_4D48 // 'RDMH'
    private static let binarySize = 64

    func encodeWire() -> Data {
        var data = Data(count: Self.binarySize)
        data.withUnsafeMutableBytes { raw in
            guard let p = raw.baseAddress else { return }
            p.storeBytes(of: Self.binaryMagic.littleEndian, toByteOffset: 0, as: UInt32.self)
            p.storeBytes(of: channel.littleEndian, toByteOffset: 4, as: UInt32.self)
            p.storeBytes(of: slot.littleEndian, toByteOffset: 8, as: UInt32.self)
            p.storeBytes(of: sequence.littleEndian, toByteOffset: 12, as: UInt32.self)
            p.storeBytes(of: UInt32(clamping: width).littleEndian, toByteOffset: 16, as: UInt32.self)
            p.storeBytes(of: UInt32(clamping: height).littleEndian, toByteOffset: 20, as: UInt32.self)
            p.storeBytes(of: UInt32(clamping: bytesPerRow).littleEndian, toByteOffset: 24, as: UInt32.self)
            p.storeBytes(of: pixelFormat.littleEndian, toByteOffset: 28, as: UInt32.self)
            p.storeBytes(of: UInt32(clamping: totalBytes).littleEndian, toByteOffset: 32, as: UInt32.self)
            p.storeBytes(of: rxMicros.littleEndian, toByteOffset: 36, as: UInt32.self)
            p.storeBytes(of: UInt32(clamping: transferredBytes).littleEndian, toByteOffset: 40, as: UInt32.self)
            p.storeBytes(of: UInt32(0), toByteOffset: 44, as: UInt32.self)
            p.storeBytes(of: dirtyStripMask.littleEndian, toByteOffset: 48, as: UInt64.self)
            p.storeBytes(of: captureNanos.littleEndian, toByteOffset: 56, as: UInt64.self)
        }
        return data
    }

    static func decodeWire(_ data: Data) throws -> LocalRDMAFrameHeader {
        if data.count == binarySize {
            let magic = data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) }
            if magic == binaryMagic {
                return data.withUnsafeBytes { raw in
                    LocalRDMAFrameHeader(
                        channel: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self)),
                        slot: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
                        sequence: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self)),
                        width: Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt32.self))),
                        height: Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 20, as: UInt32.self))),
                        bytesPerRow: Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 24, as: UInt32.self))),
                        pixelFormat: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 28, as: UInt32.self)),
                        totalBytes: Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 32, as: UInt32.self))),
                        dirtyStripMask: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 48, as: UInt64.self)),
                        captureNanos: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 56, as: UInt64.self)),
                        rxMicros: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 36, as: UInt32.self)),
                        transferredBytes: Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 40, as: UInt32.self)))
                    )
                }
            }
        }
        return try JSONDecoder().decode(LocalRDMAFrameHeader.self, from: data)
    }
}

/// RDMA 单帧发送完成后的对端接收耗时与实际传输字节数（16 字节定长二进制编解码，免每帧 JSON 开销；
/// 也认旧的 12 字节格式，那时还没有 `needsFullFrame`）。
nonisolated struct LocalRDMASendResult: Codable, Equatable, Sendable {
    var rxMicros: UInt32
    var transferredBytes: Int
    /// 接收端给这一 (channel, slot) 新建了 surface，而这一帧不是全帧：接收端没有交给 App。
    /// 发送端必须重置该通道的槽位记账，立刻补发全帧。
    var needsFullFrame: Bool = false

    private static let binaryMagic: UInt32 = 0x5244_4D52 // 'RDMR'
    private static let legacyBinarySize = 12
    private static let binarySize = 16
    private static let flagNeedsFullFrame: UInt32 = 1 << 0

    func encodeWire() -> Data {
        var data = Data(count: Self.binarySize)
        data.withUnsafeMutableBytes { raw in
            guard let p = raw.baseAddress else { return }
            p.storeBytes(of: Self.binaryMagic.littleEndian, toByteOffset: 0, as: UInt32.self)
            p.storeBytes(of: rxMicros.littleEndian, toByteOffset: 4, as: UInt32.self)
            p.storeBytes(of: UInt32(clamping: transferredBytes).littleEndian, toByteOffset: 8, as: UInt32.self)
            let flags: UInt32 = needsFullFrame ? Self.flagNeedsFullFrame : 0
            p.storeBytes(of: flags.littleEndian, toByteOffset: 12, as: UInt32.self)
        }
        return data
    }

    static func decodeWire(_ data: Data) throws -> LocalRDMASendResult {
        if data.count == binarySize || data.count == legacyBinarySize {
            let magic = data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) }
            if magic == binaryMagic {
                return data.withUnsafeBytes { raw in
                    let flags = data.count == binarySize
                        ? UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self)) : 0
                    return LocalRDMASendResult(
                        rxMicros: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self)),
                        transferredBytes: Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self))),
                        needsFullFrame: flags & flagNeedsFullFrame != 0
                    )
                }
            }
        }
        return try JSONDecoder().decode(LocalRDMASendResult.self, from: data)
    }
}

/// 经 XPC 在沙盒与无沙盒辅助进程之间零拷贝传递 `IOSurface` 用的并发封装盒。
nonisolated struct LocalRDMASurfaceBox: @unchecked Sendable {
    let surface: IOSurface
}

/// 经 RDMA QP0 直传的远程桌面输入事件。
nonisolated struct LocalRDMAInputEvent: Equatable, Sendable {
    var channel: UInt32
    var sequence: UInt32
    var payload: Data
}

/// XPC 与 `uTermShellAgent` 间 RDMA 桥接调用的错误。
nonisolated enum LocalRDMABridgeError: LocalizedError, Sendable {
    case unavailable(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message), .failed(let message): return message
        }
    }
}

/// 主程序（`LocalShellAgentClient`）与远控进程（`RemoteHostFileClient`）共用的 RDMA XPC 桥接抽象，方便单测注入。
nonisolated protocol LocalRDMABridgeClient: AnyObject, Sendable {
    func rdmaDiagnostics() async -> LocalRDMADiagnostics?
    func rdmaPrepareSession(id: UUID, preferredDevice: String?, isSender: Bool,
                            stripBytes: Int) async throws -> LocalRDMASessionEndpoint
    func rdmaConnectSession(id: UUID, peerEndpoint: LocalRDMASessionEndpoint,
                            probeTimeoutMillis: Int) async throws
    func rdmaSendFrame(id: UUID, surface: LocalRDMASurfaceBox, header: LocalRDMAFrameHeader) async throws -> LocalRDMASendResult
    func rdmaReceiveNextFrame(id: UUID, timeoutMillis: Int) async throws -> (surface: LocalRDMASurfaceBox, header: LocalRDMAFrameHeader)?
    func rdmaWakeSession(id: UUID)
    func rdmaSendInput(id: UUID, channel: UInt32, sequence: UInt32, payload: Data)
    func rdmaReceiveNextInput(id: UUID, timeoutMillis: Int) async throws -> LocalRDMAInputEvent?
    func rdmaMeasureRTT(id: UUID, timeoutMillis: Int) async throws -> UInt32
    func rdmaUpdateVBlank(id: UUID, targetNanos: UInt64, periodNanos: UInt32)
    func rdmaCloseSession(id: UUID) async
    func rdmaBulkPrepareReceive(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64) async throws -> UInt64
    func rdmaBulkFinishReceive(id: UUID, token: UInt64, timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult
    func rdmaBulkCancelReceive(id: UUID, token: UInt64)
    func rdmaBulkSend(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                      timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult
}

nonisolated extension LocalRDMABridgeClient {
    func rdmaSendInput(id: UUID, channel: UInt32, sequence: UInt32, payload: Data) {}
    func rdmaReceiveNextInput(id: UUID, timeoutMillis: Int) async throws -> LocalRDMAInputEvent? { nil }
    func rdmaMeasureRTT(id: UUID, timeoutMillis: Int) async throws -> UInt32 {
        throw LocalRDMABridgeError.unavailable("RDMA RTT measurement unsupported")
    }
    func rdmaUpdateVBlank(id: UUID, targetNanos: UInt64, periodNanos: UInt32) {}
    func rdmaBulkPrepareReceive(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64) async throws -> UInt64 {
        throw LocalRDMABridgeError.unavailable("QP2 bulk transfer unsupported")
    }
    func rdmaBulkFinishReceive(id: UUID, token: UInt64, timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult {
        throw LocalRDMABridgeError.unavailable("QP2 bulk transfer unsupported")
    }
    func rdmaBulkCancelReceive(id: UUID, token: UInt64) {}
    func rdmaBulkSend(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                      timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult {
        throw LocalRDMABridgeError.unavailable("QP2 bulk transfer unsupported")
    }
}

/// XPC 的回复与错误回调可能都来（连接断在回复途中），continuation 只能 resume 一次。
nonisolated final class LocalShellAgentXPCOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        take()?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        take()?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let taken = continuation
        continuation = nil
        return taken
    }
}

/// 到 `uTermShellAgent.xpc` 的线程安全连接容器，由 `LocalShellAgentClient`（主程序）与
/// `RemoteHostFileClient`（远控进程）共用。连接中断或失效后下次调用自动重建。
nonisolated final class LocalShellAgentXPCConnection: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection?

    func proxy(onError: @escaping @Sendable (Error) -> Void) -> (any LocalShellAgentProtocol)? {
        lock.lock()
        defer { lock.unlock() }
        if connection == nil {
            let made = NSXPCConnection(serviceName: LocalShellAgent.serviceName)
            made.remoteObjectInterface = NSXPCInterface(with: LocalShellAgentProtocol.self)
            let madeID = ObjectIdentifier(made)
            let dropped: @Sendable () -> Void = { [weak self] in self?.dropConnection(madeID) }
            made.invalidationHandler = dropped
            made.interruptionHandler = dropped
            made.resume()
            connection = made
        }
        return connection?.remoteObjectProxyWithErrorHandler(onError) as? any LocalShellAgentProtocol
    }

    func invalidate() {
        lock.lock()
        let old = connection
        connection = nil
        lock.unlock()
        old?.invalidate()
    }

    func call<T: Sendable>(
        unavailable: @escaping @Sendable (String) -> Error = { LocalRDMABridgeError.unavailable($0) },
        fallbackReason: String = "无法连接辅助程序",
        _ invoke: (any LocalShellAgentProtocol, LocalShellAgentXPCOnce<T>) -> Void
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let once = LocalShellAgentXPCOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: unavailable($0.localizedDescription)) }) else {
                once.resume(throwing: unavailable(fallbackReason))
                return
            }
            invoke(agent, once)
        }
    }

    private func dropConnection(_ dead: ObjectIdentifier) {
        lock.lock()
        if let connection, ObjectIdentifier(connection) == dead { self.connection = nil }
        lock.unlock()
    }
}

/// 持有 `LocalShellAgentXPCConnection` 的客户端（主程序 `LocalShellAgentClient` 与远控进程 `RemoteHostFileClient`）
/// 共用的 `LocalRDMABridgeClient` 实现，避免在两个 target 里重复维护 15 个 XPC 桥接方法。
nonisolated protocol LocalShellAgentXPCClient: LocalRDMABridgeClient {
    var agentConnection: LocalShellAgentXPCConnection { get }
}

nonisolated extension LocalShellAgentXPCClient {
    func rdmaDiagnostics() async -> LocalRDMADiagnostics? {
        guard let data: Data = try? await agentConnection.call({ agent, once in
            agent.rdmaDiagnostics { once.resume(returning: $0) }
        }) else { return nil }
        return try? JSONDecoder().decode(LocalRDMADiagnostics.self, from: data)
    }

    func rdmaPrepareSession(id: UUID, preferredDevice: String?, isSender: Bool,
                            stripBytes: Int) async throws -> LocalRDMASessionEndpoint {
        let data: Data = try await agentConnection.call { agent, once in
            agent.rdmaPrepareSession(id: id.uuidString, preferredDevice: preferredDevice,
                                     isSender: isSender, stripBytes: stripBytes) { data, error in
                if let data {
                    once.resume(returning: data)
                } else {
                    once.resume(throwing: LocalRDMABridgeError.failed(error ?? "RDMA prepare failed"))
                }
            }
        }
        return try JSONDecoder().decode(LocalRDMASessionEndpoint.self, from: data)
    }

    func rdmaConnectSession(id: UUID, peerEndpoint: LocalRDMASessionEndpoint,
                            probeTimeoutMillis: Int) async throws {
        let encoded = try JSONEncoder().encode(peerEndpoint)
        try await agentConnection.call { (agent, once: LocalShellAgentXPCOnce<Void>) in
            agent.rdmaConnectSession(id: id.uuidString, peerEndpoint: encoded,
                                     probeTimeoutMillis: probeTimeoutMillis) { error in
                if let error {
                    once.resume(throwing: LocalRDMABridgeError.failed(error))
                } else {
                    once.resume(returning: ())
                }
            }
        }
    }

    func rdmaSendFrame(id: UUID, surface: LocalRDMASurfaceBox,
                       header: LocalRDMAFrameHeader) async throws -> LocalRDMASendResult {
        let encoded = header.encodeWire()
        let data: Data = try await agentConnection.call { agent, once in
            agent.rdmaSendFrame(id: id.uuidString, surface: surface.surface, header: encoded) { data, error in
                if let data {
                    once.resume(returning: data)
                } else {
                    once.resume(throwing: LocalRDMABridgeError.failed(error ?? "RDMA send failed"))
                }
            }
        }
        return try LocalRDMASendResult.decodeWire(data)
    }

    func rdmaReceiveNextFrame(id: UUID,
                              timeoutMillis: Int) async throws -> (surface: LocalRDMASurfaceBox, header: LocalRDMAFrameHeader)? {
        let result: (LocalRDMASurfaceBox, Data)? = try await agentConnection.call { agent, once in
            agent.rdmaReceiveNextFrame(id: id.uuidString, timeoutMillis: timeoutMillis) { surface, headerData, error in
                if let surface, let headerData {
                    once.resume(returning: (LocalRDMASurfaceBox(surface: surface), headerData))
                } else if let error {
                    once.resume(throwing: LocalRDMABridgeError.failed(error))
                } else {
                    once.resume(returning: nil)
                }
            }
        }
        guard let (box, headerData) = result else { return nil }
        let header = try LocalRDMAFrameHeader.decodeWire(headerData)
        return (box, header)
    }

    func rdmaWakeSession(id: UUID) {
        agentConnection.proxy(onError: { _ in })?.rdmaWakeSession(id: id.uuidString)
    }

    func rdmaSendInput(id: UUID, channel: UInt32, sequence: UInt32, payload: Data) {
        agentConnection.proxy(onError: { _ in })?.rdmaSendInput(id: id.uuidString, channel: channel, sequence: sequence, payload: payload)
    }

    func rdmaReceiveNextInput(id: UUID, timeoutMillis: Int) async throws -> LocalRDMAInputEvent? {
        try await agentConnection.call { agent, once in
            agent.rdmaReceiveNextInput(id: id.uuidString, timeoutMillis: timeoutMillis) { channel, sequence, payload, error in
                if let payload {
                    once.resume(returning: LocalRDMAInputEvent(channel: channel, sequence: sequence, payload: payload))
                } else if let error {
                    once.resume(throwing: LocalRDMABridgeError.failed(error))
                } else {
                    once.resume(returning: nil)
                }
            }
        }
    }

    func rdmaMeasureRTT(id: UUID, timeoutMillis: Int) async throws -> UInt32 {
        try await agentConnection.call { agent, once in
            agent.rdmaMeasureRTT(id: id.uuidString, timeoutMillis: timeoutMillis) { micros, error in
                if let error {
                    once.resume(throwing: LocalRDMABridgeError.failed(error))
                } else {
                    once.resume(returning: micros)
                }
            }
        }
    }

    func rdmaUpdateVBlank(id: UUID, targetNanos: UInt64, periodNanos: UInt32) {
        agentConnection.proxy(onError: { _ in })?.rdmaUpdateVBlank(id: id.uuidString, targetNanos: targetNanos, periodNanos: periodNanos)
    }

    func rdmaCloseSession(id: UUID) async {
        _ = try? await agentConnection.call { (agent, once: LocalShellAgentXPCOnce<Void>) in
            agent.rdmaCloseSession(id: id.uuidString) { once.resume(returning: ()) }
        }
    }

    func rdmaBulkPrepareReceive(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64) async throws -> UInt64 {
        try await agentConnection.call { agent, once in
            agent.rdmaBulkPrepareReceive(id: id.uuidString, handle: handle, path: path, offset: offset, length: length) { token, error in
                if let error {
                    once.resume(throwing: LocalRDMABridgeError.failed(error))
                } else {
                    once.resume(returning: token)
                }
            }
        }
    }

    func rdmaBulkFinishReceive(id: UUID, token: UInt64, timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult {
        let data: Data = try await agentConnection.call { agent, once in
            agent.rdmaBulkFinishReceive(id: id.uuidString, token: token, timeoutMillis: timeoutMillis) { data, error in
                if let data {
                    once.resume(returning: data)
                } else {
                    once.resume(throwing: LocalRDMABridgeError.failed(error ?? "RDMA bulk receive failed"))
                }
            }
        }
        return try JSONDecoder().decode(LocalRDMABulkTransferResult.self, from: data)
    }

    func rdmaBulkCancelReceive(id: UUID, token: UInt64) {
        agentConnection.proxy(onError: { _ in })?.rdmaBulkCancelReceive(id: id.uuidString, token: token)
    }

    func rdmaBulkSend(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                      timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult {
        let data: Data = try await agentConnection.call { agent, once in
            agent.rdmaBulkSend(id: id.uuidString, handle: handle, path: path, offset: offset, length: length,
                               timeoutMillis: timeoutMillis) { data, error in
                if let data {
                    once.resume(returning: data)
                } else {
                    once.resume(throwing: LocalRDMABridgeError.failed(error ?? "RDMA bulk send failed"))
                }
            }
        }
        return try JSONDecoder().decode(LocalRDMABulkTransferResult.self, from: data)
    }
}

/// 本机一个雷电 RDMA 端口的诊断信息（来自 `ibv_devinfo -v`）。
nonisolated struct LocalRDMAPortInfo: Codable, Equatable, Sendable, Identifiable {
    var id: String { deviceName }
    var deviceName: String
    var isActive: Bool
    var linkGbps: Int?
    var width: String?
    var speedPerLaneGbps: Double?
    var maxQP: Int?
    var maxMRBytes: UInt64?
    var domainGID: String?
}

/// 本机雷电 RDMA 状态与端口列表。
nonisolated struct LocalRDMADiagnostics: Codable, Equatable, Sendable {
    var supported: Bool
    var enabled: Bool
    var ports: [LocalRDMAPortInfo]

    var activePorts: [LocalRDMAPortInfo] {
        ports.filter(\.isActive)
    }

    var inactivePortCount: Int {
        ports.reduce(0) { $0 + ($1.isActive ? 0 : 1) }
    }

    /// 本机所有 RDMA 端口上报过的最大链路速率（Gbps），例如未连接的雷电 5 端口报 `8X × 10.0 Gbps = 80`。
    var maxReportedPortGbps: Int? {
        ports.compactMap(\.linkGbps).max()
    }

    /// 已连接但协商速率低于本机最大端口速率的端口（例如在支持 80 Gbps 的机器上只跑到 40 Gbps，通常是线缆瓶颈）。
    var cableUpgradeCandidate: LocalRDMAPortInfo? {
        guard let maxGbps = maxReportedPortGbps else { return nil }
        return activePorts.first { port in
            guard let gbps = port.linkGbps else { return false }
            return gbps < maxGbps
        }
    }

    /// 解析 `/usr/bin/rdma_ctl status` 与 `/usr/bin/ibv_devinfo -v` 的输出。
    static func parse(statusOutput: String?, devinfoOutput: String?) -> LocalRDMADiagnostics {
        let normalizedStatus = statusOutput?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ports = parseDevinfo(devinfoOutput)
        let enabled = normalizedStatus == "enabled"
        let supported = enabled || normalizedStatus == "disabled" || !ports.isEmpty
        return LocalRDMADiagnostics(supported: supported, enabled: enabled, ports: ports)
    }

    private struct PortBuilder {
        var deviceName: String
        var isActive = false
        var width: String?
        var lanes: Int?
        var speedPerLaneGbps: Double?
        var maxQP: Int?
        var maxMRBytes: UInt64?
        var domainGID: String?

        func build() -> LocalRDMAPortInfo {
            let linkGbps: Int?
            if let lanes, let speedPerLaneGbps {
                linkGbps = Int((Double(lanes) * speedPerLaneGbps).rounded())
            } else {
                linkGbps = nil
            }
            return LocalRDMAPortInfo(
                deviceName: deviceName,
                isActive: isActive,
                linkGbps: linkGbps,
                width: width,
                speedPerLaneGbps: speedPerLaneGbps,
                maxQP: maxQP,
                maxMRBytes: maxMRBytes,
                domainGID: domainGID
            )
        }
    }

    private static func parseDevinfo(_ output: String?) -> [LocalRDMAPortInfo] {
        guard let output, !output.isEmpty else { return [] }
        var ports: [LocalRDMAPortInfo] = []
        var current: PortBuilder?
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "hca_id" {
                if let built = current?.build() { ports.append(built) }
                current = value.isEmpty ? nil : PortBuilder(deviceName: value)
                continue
            }
            guard current != nil else { continue }
            switch key {
            case "max_mr_size":
                current?.maxMRBytes = parseUInt64(value)
            case "max_qp":
                current?.maxQP = Int(value)
            case "state":
                current?.isActive = value.contains("PORT_ACTIVE")
            case "active_width":
                if let token = value.split(whereSeparator: \.isWhitespace).first.map(String.init), !token.isEmpty {
                    current?.width = token
                    if token.lowercased().hasSuffix("x"), let lanes = Int(token.dropLast()), lanes > 0 {
                        current?.lanes = lanes
                    }
                }
            case "active_speed":
                if let first = value.split(whereSeparator: \.isWhitespace).first,
                   let speed = Double(first),
                   value.lowercased().contains("gbps") {
                    current?.speedPerLaneGbps = speed
                }
            default:
                if key.hasPrefix("GID["), key.hasSuffix("]") {
                    let index = key.dropFirst(4).dropLast().trimmingCharacters(in: .whitespaces)
                    if index == "0", current?.domainGID == nil, !value.isEmpty {
                        current?.domainGID = value
                    }
                }
            }
        }
        if let built = current?.build() { ports.append(built) }
        return ports
    }

    private static func parseUInt64(_ raw: String) -> UInt64? {
        if raw.hasPrefix("0x") || raw.hasPrefix("0X") {
            return UInt64(raw.dropFirst(2), radix: 16)
        }
        return UInt64(raw)
    }
}

/// 本机终端里 ⌘ 点一个路径怎么处理。终端里的文字谁都能写（`cat` 一个下载来的文件、程序的输出），点一下不能变成
/// 「运行了什么」：可执行文件、App 与安装包、脚本、快捷方式一类只在 Finder 里显示，不打开。
nonisolated enum LocalPathOpenPolicy {
    enum Action: Equatable {
        /// 交给系统默认的 App 打开（`open <路径>`）。
        case open
        /// 在 Finder 里显示（`open -R <路径>`）。
        case reveal
    }

    /// 打开就会运行点什么、或者改系统设置的扩展名（小写）。
    static let revealOnlyExtensions: Set<String> = [
        "app", "command", "tool", "terminal", "workflow", "action", "scpt", "scptd", "applescript",
        "pkg", "mpkg", "dmg", "jar", "webloc", "inetloc", "fileloc", "url", "prefpane", "kext", "mobileconfig",
        "shortcut", "service", "plugin", "bundle", "framework", "appex", "xpc", "systemextension", "dext",
        "saver", "qlgenerator", "mdimporter", "osax",
    ]

    /// `isDirectory`：是目录（App 也是目录）；`isExecutable`：普通文件带任意一个执行位。
    static func action(path: String, isDirectory: Bool, isExecutable: Bool) -> Action {
        if isDirectory || isExecutable { return .reveal }
        let ext = (path as NSString).pathExtension.lowercased()
        return revealOnlyExtensions.contains(ext) ? .reveal : .open
    }

    /// 交给 `/usr/bin/open` 的参数。路径是绝对路径（以 `/` 开头），不会被当成选项。
    static func openArguments(path: String, action: Action) -> [String] {
        switch action {
        case .open: return [path]
        case .reveal: return ["-R", path]
        }
    }
}
