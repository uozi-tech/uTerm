# 雷电直连与 RDMA 远控演进方案（含多窗口无损投射）

> 2026-12-15 基于 MacBook Pro（TB5）↔ Mac Studio（`Mac15,14`，M3 Ultra）macOS 27.3（`26C62`）实机压测与原型验证整理。

---

## 1. 背景与目标

两台同桌 Mac 通过雷电线直连（并开启 macOS RDMA over Thunderbolt）时，物理链路具备 **40–80 Gbps** 带宽与 **微秒级** 延迟，但现有远控链路存在两层落差：

1. **局域网选路落差（全版本通用）**：macOS 默认网络服务顺序中 Wi-Fi（`en0`）常排在 Thunderbolt Bridge（`bridge0`）之前。实测同一对机器在 Wi-Fi 下 RTT 为 **15.3–94.9 ms（均值 41.6 ms，抖动 31.3 ms）**，而雷电桥 IPv6 链路本地仅 **0.48–0.80 ms（均值 0.694 ms，降 60×）**。
2. **编解码与多窗口形态落差（对标并超越 `beam.win`）**：
   - uTerm 现有远控已经具备单窗口枚举与分组图标（`RemoteDesktopWindows`）、按进程独立输入（`windowIndependentInput`）、窗口联动缩放与复原（`windowFit` / `desktopWindowRestore`）、前景保活（`windowKeepFront`）、无头 2× Retina 虚拟屏（`RemoteHeadlessDisplay`），但 `RemoteHostConnection` 目前每台 Mac 仅允许 1 条桌面流，`RemoteDesktopWindowID` 也按 `macID` 单例。
   - 在 Wi-Fi / 常规以太网上，多窗口同时 120Hz 推流受制于 Apple Silicon Media Engine 编码并发、`EnableLowLatencyRateControl` 静默降 4:2:0 色度抽样、编码排队抖动（6–14 ms）与静止精修闪烁。
   - 雷电 RDMA 提供了**彻底拿掉视频编解码器（Zero-Codec）**的物理基础：直接把 `ScreenCaptureKit` 产出的 `IOSurface`（BGRA8 / 10-bit Display P3 `'l10r'`）经 RDMA 零拷贝直送对端 `IOSurface`，再经 `CVPixelBufferCreateWithIOSurface` 喂入现有 `AVSampleBufferDisplayLayer`。

---

## 2. 实机压测数据与 Apple 驱动约束

测试环境：MacBook Pro（`rdma_en2`）↔ Mac Studio（`rdma_en4`），40 Gbps 线缆，macOS 27.3（`26C62`），`rdma_ctl status = enabled`。

### 2.1 实测性能（真实 `2400×1600` BGRA8 `IOSurface` 直接 `ibv_reg_mr`）

| 测试项 | 实测结果 | 对应场景意义 |
|---|---|---|
| `64 B` Ping-Pong RTT | Min **7.2 µs** / P50 **8.9 µs** / P95 **11.0 µs**（单向 **4.4 µs**） | 键鼠输入、帧头/信用 ACK、极速小 RPC |
| `4 KiB` Ping-Pong RTT | P50 **10.4 µs**（单向 **5.2 µs**，6.29 Gbps） | 远端文件 `stat` / 单页随机读 |
| `256 KiB` Ping-Pong RTT | P50 **120.8 µs**（单向 **0.060 ms**，34.72 Gbps） | 代码滚动 / 终端输出局部脏区 |
| `1 MiB` Ping-Pong RTT | P50 **453.9 µs**（单向 **0.227 ms**，36.96 Gbps） | 窗口水平条带（strip） |
| 120 帧 `2400×1600` BGRA8 连续流（1.84 GB） | **4.74 GB/s（37.92 Gbps，94.8% 线效）**，**308.6 fps**，单帧 **3.24 ms**，`integrity_err = 0` | 40G 线即可轻松跑 2–3 个满速 120Hz 窗口；换 80G TB5 线可硬吃 **5K 120Hz 全屏无损**（7.08 GB/s） |
| 15 秒实时可视化 120Hz 原型（`AVSampleBufferDisplayLayer`） | **1801 / 1801 帧，120.0 fps，14.75 Gbps**，零丢帧 | 验证零拷贝 `IOSurface → RDMA → IOSurface → CVPixelBuffer → AVSampleBufferDisplayLayer` 完整闭环 |

### 2.2 必须围绕设计的 5 条 Apple 驱动硬约束

1. **沙盒边界**：`uTerm.app` 与 `uTermRemoteHost.app` 均开启 App Sandbox，无法直接打开 `IORDMAFamilyUC`。但两者包内**均已内嵌无沙盒的 `uTermShellAgent.xpc`**，且实测普通无沙盒进程无需私有 entitlement 即可 `dlopen("/usr/lib/librdma.dylib")`、`ibv_open_device`、`ibv_alloc_pd`、`ibv_reg_mr`；同时已验证 **`IOSurfaceCreateXPCObject` → `IOSurfaceLookupFromXPCObject` → `ibv_reg_mr` → `MTLTexture(iosurface:)`**（含 BGRA8 与 10-bit `'l10r'`）全链路零拷贝成立。*(注：Mac App Store 版受沙盒限制不启 RDMA，仅 Developer ID / Sparkle 分发版启用。)*
2. **仅支持 `IBV_QPT_UC`（Send/Receive）与 `GID[0]`**：`IBV_QPT_RC` 返回 `EOPNOTSUPP (102)`；`max_qp_rd_atom = 0`（无 RDMA READ / 原子操作）。建立连接必须使用 `GID[0]`（Thunderbolt Domain UUID，`INIT→RTR→RTS` 实测 4 ms），`GID[1]`（`fe80::`）会 `ETIMEDOUT (60)`。
3. **每口最多 3 条 QP（`max_qp = 3`）**：实测第 4 条返回 `ENOMEM (12)`。多窗口不可按窗口建 QP，必须多路复用。
4. **单 QP 硬件管理环上限 `ringSize = 1024`（≈ 4 MiB 在途窗口）**：实测 `com.apple.AppleThunderboltRDMA` 映射的 RX/TX 管理环为 1024 描述符；直接挂多个 15.36 MB 整帧会报 `RX ring full`。解法：整张 `IOSurface` 注册为 1 块 MR（`max_mr_size = 0xfa0000 ≈ 15.6 MiB`），按 **1 MiB 条带 × 3 槽流水线（3 MiB < 4 MiB）**直写对应字节偏移。
5. **收发长度必须逐字节相等 + CQ 中断不可唤醒**：
   - `recv` 缓冲大于实际 `send` 长度时驱动报 `Message underflowed receive buffer, setting ring to error state`。解法：**3 条 QP 按固定包长拆分职责**（见 §4.2）。
   - `ibv_get_cq_event` 实测阻塞不唤醒，纯轮询会吃满单核。解法：**控制面休眠唤醒 + 帧内短轮询**（静止 0% CPU，收帧窗口 0.2–3.2 ms 内轮询收完即睡）。

---

## 3. 分阶段演进路线

### Phase 0：雷电 / 有线优先选路（已落地）

- **改动范围**：`RemoteLink.parameters(requiredInterfaceType:)`、`RemoteMacClient`、`RemoteMacDirectory`、`RemotePathMatrix`（全平台共享，沙盒与 Mac App Store 版均生效，零协议变更）。
- **机制**：
  - `RemoteMacDirectory` 在解析 `NWBrowser.Result` 时记录 `result.interfaces` 中包含 `.wiredEthernet`（覆盖雷电桥 `bridge0`、有线网卡、USB 网卡）的设备 ID。
  - `RemoteMacClient.runConnect()` 走 `.localNetwork` 时，若目标具备有线接口，先以 `requiredInterfaceType = .wiredEthernet` 与短时限（800 ms）尝试建连；一旦有线不可达或超时立即无缝回退到默认 `NWParameters()`（Wi-Fi），零感知、不影响首次配对审批。
  - 无有线接口的目标完全跳过有线尝试，0 ms 额外开销。
- **后续可在诊断页顺带补齐**：展示当前连接所走网卡（`bridge0` / `en0`）及本机活跃 `rdma_enX` 的协商线速提示（如 40G 提示可换 TB5 线升 80G）。

---

### Phase 1：单 Mac 多独立远程窗口（`beam.win` 形态融进 uTerm）

不依赖 RDMA，Wi-Fi / 雷电 / 公网全链路通用，解决「一台 Mac 只能开一个远程桌面窗口」的形态限制。

1. **协议与能力位**（`RemoteProtocol.swift`）：
   - 新增可选能力 `RemoteFeature.desktopMultiStream = "desktop-multi-stream"`。
   - 保持现有消息 `desktopStart (10)` / `desktopStarted (25)` / `desktopStop (11)` / `desktopFrame (26)` / `desktopInput (12)` 等**全部不变**——它们本来就自带 `channel: UInt32`，只是被控端和主控端此前各只保存了一份实例。
2. **被控端（`RemoteHostConnection.swift`）**：
   - 将 `private var desktop: (channel: UInt32, streamer: RemoteDesktopStreamer)?` 改为 `private var desktops: [UInt32: DesktopStreamSlot] = [:]`（每个 slot 独立持有 `streamer`、`windowRestore`、`windowKeepFrontTask`、`desktopStartGeneration`）。
   - 约束规则：
     - 整屏流（`windowID == nil`）同一时刻仍最多 1 路；
     - 按窗口开的流（`windowID != nil`）允许同一连接并发多路（建议默认上限 8 路，受 Media Engine 约束；RDMA 模式下可放开至 16 路）；
     - 同一 `windowID` 重复开流时复用或替换原通道，不重复采集；
     - 只有所有 slot 都关闭时才撤掉帘幕与释放无头虚拟屏（`RemoteHeadlessDisplay`）。
3. **主控端（`RemoteDesktopWindow.swift` + `RemoteDesktopSession.swift`）**：
   - 扩展窗口身份：
     ```swift
     nonisolated struct RemoteDesktopWindowID: Codable, Hashable, Sendable {
         let macID: String
         /// nil = 整屏 / 传统单窗口模式；非 nil = 独立投射的单个远端窗口。
         var windowID: UInt32? = nil
     }
     ```
   - `RemoteMacClient` 按 `channel` 分发每路桌面流的帧、光标、几何更新、剪贴板，各窗口拥有独立的 `RemoteDesktopSession`。
   - 独立窗口 chrome：精简标题栏（显示远端 App 图标 + 窗口标题 + 极简状态点），窗口尺寸与远端窗口通过已有 `windowFit` / `desktopWindowRefit` 双向同步，关闭本地窗口即发送该 `channel` 的 `desktopStop`。

---

### Phase 2：雷电 RDMA Zero-Codec 无损引擎（Developer ID 版自动超频）

#### 4.1 协议扩展（接在 `RemoteMessage.Kind` 74 之后）

| 能力位 / 消息号 | 名称 | 方向 | 负载与用途 |
|---|---|---|---|
| 能力位 | `rdma-raw-v1` | 双向（`RemoteHello.features`） | 仅 Developer ID 且 `uTermShellAgent.xpc` 探测到至少 1 个 `PORT_ACTIVE` `rdma_enX` 时声明 |
| `75` | `rdmaOffer` | 双向（通道 0） | JSON：`{ deviceID, domainUUID (GID[0]), linkSpeedGbps, qps: [{ role, lid, qpn, psn }] }` |
| `76` | `rdmaReady` | 双向（通道 0） | JSON：`{ sessionID, accepted: Bool, reason? }`；双方都 `RTR→RTS` 后切入 RDMA 数据面 |
| `77` | `rdmaWake` | Host → Controller（通道 0） | 轻量化帧唤醒信号（仅当数据面从空闲休眠态转活跃时发 1 次，平时帧间连续流不发） |
| `78` | `rdmaTeardown` | 双向（通道 0） | 主动降级回 HEVC / TCP（拔线、RDMA 错包、休眠唤醒失败时触发） |

匹配判定：两端 `RemoteLink` 已完成 Ed25519 身份认证后，交换各自活跃 `rdma_enX` 的 `GID[0]` 与邻接对端 Domain UUID（或由 `rdmaOffer` 试探首包校验 `sessionToken`），避免接了多台 Mac 时连错端口。

#### 4.2 三 QP 固定包长架构（规避 `exact-length` 与 `ringSize = 1024` 约束）

| QP | 方向与固定长度 | 承载内容 |
|---|---|---|
| **QP #0** | 双向固定 **4 KiB**（或 256 B 控制包） | 帧头清单（`channel, frameSeq, width, height, pixelFormat, stripMask`）、条带信用 ACK、微秒级 `uTermFiles` 小 RPC |
| **QP #1** | Host → Controller 固定 **1 MiB**（`1,048,576 B`） | 所有窗口与整屏的原始 `BGRA8` / `10-bit RGB10A2 ('l10r')` 脏条带，直写目标窗口双缓冲 `IOSurface` MR；每帧最多 3 条在途（3 MiB < 4 MiB 硬件环） |
| **QP #2** | 双向固定 **1 MiB**（带极简序号 + 选择性重传） | `uTermFiles` 大文件 / 目录同步、反向共享大块读写、Computer Use 原始视觉帧回传 |

> 对宽高于 15.6 MiB 的整屏（如 5K `5120×2880` = 58.98 MB）：按 4 块 `5120×720`（14.75 MB）子 `IOSurface` 分别注册 MR（`max_mr = 100` 绰绰有余），复用同一条 QP #1 分条带送达后合成显示。

#### 4.3 跨沙盒 XPC 接口扩展（`LocalShellAgentProtocol.swift`）

遵循「只加不改」原则，在 `uTermShellAgent.xpc` 上新增 RDMA 桥接方法（被控端 `uTermRemoteHost` 与主控端 `uTerm` 共用同一份 helper）：

```swift
// 探测本机可用 RDMA 端口（无活跃端口或无 librdma 时返回空数组）
func rdmaListPorts(reply: @escaping @Sendable (Data) -> Void)
// 建立 RDMA 会话并返回本端 3 条 QP 的 GID[0]/LID/QPN/PSN（接收端辅助程序按 (channel, slot) 自建 IOSurface 池）
func rdmaPrepareSession(_ sessionID: String, deviceName: String, reply: @escaping @Sendable (Data?, String?) -> Void)
// 收到对端 rdmaOffer 后推进 INIT -> RTR -> RTS
func rdmaConnectSession(_ sessionID: String, peerOffer: Data, reply: @escaping @Sendable (String?) -> Void)
// 被控端发送已就绪的 IOSurface 及脏条带位图（仅发送变动的 1 MiB 条带）
func rdmaSendFrame(_ sessionID: String, channel: UInt32, slot: Int, frameSeq: UInt64, dirtyStripMask: UInt64, reply: @escaping @Sendable (String?) -> Void)
// 销毁会话并释放 QP / MR
func rdmaCloseSession(_ sessionID: String)
```

主控端 `uTerm.app` 收到 helper 回调的 `(channel, slot, frameSeq)` 后，直接对已绑定的双缓冲 `IOSurface[slot]` 执行 `CVPixelBufferCreateWithIOSurface` 并调用 `RemoteDesktopRenderer.enqueue(_:)` —— **零解码、零 YUV 转换、零像素拷贝、复用全套画布交互**。

#### 4.4 唤醒、功耗与无缝降级策略

- **0% 空闲 CPU**：无画面变化超过 50 ms 时，接收端 helper 退出 `ibv_poll_cq` 紧轮询进入睡眠；下一帧产出前被控端发 1 条 `rdmaWake`（经 `bridge0` TCP 仅 0.35 ms）叫醒接收端，帧流连续期间直接保持紧轮询，单帧仅耗时 0.2–3.2 ms。
- **热降级（零断连）**：
  - 雷电线被拔出（`wc.status != IBV_WC_SUCCESS` 或心跳超时 300 ms）→ 立刻关闭 RDMA 会话，沿既有 `RemoteLink`（或 Wi-Fi 重连）无缝切回 `RemoteVideoEncoder`（HEVC）+ `RemoteDesktopRenderer`，窗口不关闭、终端与文件会话不断开。
  - 若对端是旧版本或 Mac App Store 沙盒版，握手不含 `rdma-raw-v1`，全程走 Phase 0 + Phase 1 原有路径。

---

## 5. 现状（2026-12-16 审查后）

### 5.1 已落地

- **消息与能力**：75 `rdmaOffer` / 76 `rdmaReady` / 77 `rdmaWake` / 78 `rdmaTeardown` / 79–80 QP2 批量请求与回复，能力位 `rdma-raw-v1`。
- **3 条 UC QP**（每口 max_qp = 3，所以一个口同时只能有一条会话）：QP0 控制 256 B（64 个预挂接收）；QP1 像素条带 1 MiB，
  3 槽 credit 流水；QP2 大文件只跑 1 MiB 数据块，credit 走 QP0，两端各算「分块 SHA-256 再对摘要串做 SHA-256」。
  §4.2 说的「QP0 上跑文件小 RPC」「QP2 选择性重传」没有做：一次传输里出任何错这次就失败，上层回退 TCP。
- **与 §4.3 的差别**：没有 `rdmaBindSurface`。接收端（主控端的辅助程序）自己按 (channel, slot) 建 IOSurface 池（40 格，
  受 MR 预算 84 限制），收完一帧把 surface 经 XPC 交给 App。5K 整屏不再拆成 4 块子 surface，而是一块 surface 注册
  1–5 段互相重叠 1 条带的 MR。
- **线格式 v2**（`RDMA_CAP_WIRE_V2`，在 QP0 的 PING / PONG 标志里）：心跳包、ACK 状态位、「新 surface 先收全帧」都依赖它。
  2043 及以前的版本没有这一位：新被控端探活收到旧 PONG 直接失败，新主控端收到旧 PING 不回 PONG，两端都回退 HEVC / TCP，
  不会互相画乱。
- **会话生命周期**（`RDMABridgeCore.c`）：除 shutdown / close 外的每个调用进出都计数。close 的顺序是：置 closed、唤醒所有条件变量 →
  等在途调用归零（条件变量，不是定时睡眠）→ join 控制线程 → 三条 QP 进 ERR → 排空 CQ → 销毁 QP / CQ → 注销 MR →
  释放 IOSurface 与内存 → PD → context。辅助程序里每条会话由一个句柄（`RDMASessionManager.RDMASessionHandle`）拥有：
  调用期间一直持有句柄，关闭只做 shutdown，最后一个引用放掉时才真正 close，所以不会有调用拿着已经释放的会话。
  **QP 进 ERR 后 Apple 驱动的行为没有实测过**：按标准 verbs，挂着的 WQE 会以 FLUSH_ERR 冲出、硬件不再碰对应内存；
  就算驱动不冲，接下来的 destroy QP 也先于注销 MR。
- **一条会话两个方向共用**（2026-12-22）：每口的 QP 只够一条会话，两台 Mac 互相投屏时后来的方向复用已有的那条
  （`rdma-duplex-v1`，offer 带 `reuseSessionID`）。
  - 会话的名字是建它时的会话 ID，到拆掉都不变，与现在谁挂在上面无关；哪个方向先断、断几次都能接回来，全部走光才关。
    走的那位还等着的收帧 / 收输入调用当场返回，不会拿走下一位的帧。
  - 对端指名哪条就只认哪条，找不到就拒绝（被控端随后重新协商），不拿别的顶替；断了的、没连通的都不能再挂。
- **不淘汰活着的会话**（2026-12-22，替换原来的「淘汰最旧的」）：口被占时，辅助程序只收拾已经断了的（控制线程报过错）、
  或协商超过 15 s 还没连通的；否则回 `portBusy`，带上占着的是哪条，由调用方决定：
  - 被控端：每 100 ms 看一次能不能复用，最多 3 s，等不到才换口。
  - 主控端：占着的若是本机被控端正在协商的那条，说明两边同时开始了，按 `RemoteRDMAPortTie` 留一条：被控端那一侧 GID
    字典序小的留下，让掉的那边收到 `rdma_duplex_yield` 后等着复用。占着的是别的会话就等它断或放掉，最多 4 s。
  - 旧规则下两边同时协商，各自的主控端会把本机被控端那条淘汰掉，两条都连不通（假驱动复现过）。
  另一个进程（本机另一份辅助程序）占着名额时，只等 1.2 s 再试一次。
- **远控进程有两条 XPC 连接**（2026-12-22）：文件、命令、终端一直走它自己包里的辅助进程；只有 RDMA 改用主程序交来的匿名端点，
  两边才在同一个会话池里。主程序退出后 RDMA 退回自己的辅助进程、画面走 HEVC 再重新协商，在途的文件与命令不受影响。
  匿名监听器和具名服务用同一个 delegate，照样核签名（`LocalShellAgent.clientRequirement`）。
  端点跟着主程序的辅助进程走：交出端点后不让 launchd 空闲回收它；它真没了，主程序 1 s 后重新交，远控进程换池后立刻重新协商。
- **2026-12-22 真机上的来回互抢**（build 2236，上面这些改动之前）：三个问题叠在一起。
  - 被控端每次协商都淘汰本机主控端正在用的会话，两个方向轮流把对方顶掉。
  - 淘汰函数自己攥着句柄的强引用等它释放，每次必等满 5 s（与有没有阻塞的调用无关），期间控制队列上别的操作全堵着。
    等释放之前手里不能留句柄：`portOccupancy` 只返回值。
  - Mac Studio 上主程序与远控进程的辅助进程都被重启过，端点作废后没有重新交，两个进程跨进程抢 QP，
    主控端 1.2 s 重试后仍是 `errno=12`。
- **端口选择**：GID[0] 是各自一侧的 Thunderbolt domain UUID，两端的值没有对应关系，查不出哪个口接着哪台 Mac，所以按顺序轮换。
  被控端按自己活跃口的名字顺序逐个准备。探活失败就回 `rdmaReady(false)`，主控端按被控端的 GID 记下「下次换本机下一个口」
  （`RemoteRDMAPortMemory`）。被控端看到主控端回到试过的组合，就换自己的下一个口。单口对单口只探活一次，最多 8 轮。
- **唤醒与功耗**：只有数据（帧、条带 credit、ACK、输入）算活动，心跳 / PING / PONG 不算。控制线程的轮询分级是：
  0–250 ms 纯自旋，250 ms–2 s 每 500 µs 醒一次，2–30 s 每 4 ms，之后每 10 ms；本机发帧或对端经 TCP 发来 `rdmaWake` 时立即回到自旋。
  RTT 测量发两个 PING，两端各自旋 10 ms；激活时测一次，之后只在 2 s 内有画面时每秒测。
  假 verbs 测试读数：空闲 3 s 加一次 RTT，整个进程约 40–50 ms CPU（ASan 构建）；旧实现每测一次 RTT，两端各纯自旋 250 ms。
  深度空闲（> 30 s）时，如果 TCP 上的 `rdmaWake` 晚到，第一帧最多多等 10 ms（原来是 4 ms）。
- **心跳（§4.4）**：两端控制线程在推流（2 s 内有数据）时每 100 ms、空闲时每 1 s 发一个心跳包，包里带自己的间隔；
  对端按「宣告间隔 × 3 + 250 ms」判死：空闲约 3.25 s，推流约 0.55 s。间隔变了立刻发一个，免得对端按旧的短间隔误判。
  判死后主控端的 `receive_frame`、被控端的 `receive_input`（被控端常驻的活性监听）报 ETIMEDOUT，Swift 侧拆除并发 78。
- **画面正确性**：
  - 三个槽位轮着写，各自累积没收到的脏条带（独立窗口直接显示接收表面：一块正显示、一块等上屏、一块在收；接收端撞上在用的会换备用表面）。
  - 被新帧顶掉的那帧，脏区并进新帧。
  - 接收端新建 surface（首次、换尺寸、池满淘汰）时，收到全帧之前不交给 App，ACK 里要求发全帧，发送端重置记账并立即按全帧补发。
  - App 还在用的 surface（`IOSurfaceIsInUse`，CVPixelBuffer / 图层会递增 use count）不往上写：换一块，拷入旧内容后再收。
    这一点依赖 CVPixelBuffer 跨进程递增 use count，要在真机上确认。
  - 不再设 `IOSurfaceIsGlobal`。
  - 独立窗口零拷贝（2026-12-17）：收画面的表面经 mach port 交给代理进程（`WindowProxySurfacePort`，辅助程序起代理时用继承端口牵线，
    一块表面只交一次，之后每帧只发编号），代理把它直接设成图层内容。真代理进程喂 4608×2400、每秒 110 帧、60 Hz 屏，从屏幕上读帧号：
    给出到看见 p50 37.9 → 21.4 ms，不漏刷新，画面逐像素一致。窗口比画面小时仍走 Metal 缩小（约 45 ms）。
  - 只看一扇窗口时的采集（2026-12-17）：平时框住窗口在屏幕上的那一块、只采这扇窗（`SCContentFilter(display:including:)` 加
    `sourceRect`），伸出窗口一两点的气泡直接切掉，内容一个像素都不动；菜单、面板伸出超过 24 点才换回跟着窗口采（系统整幅缩小）。
    规则见 `RemoteWindowCapturePlanner`。两个坑：改采集设置要一个生效了再发下一个，否则后到的冲掉先到的；
    框住采时窗口关了流不会停，要自己查。真采集验证：每次新建的气泡进出 14 次约 260 帧，没有一帧糊或错位。
  - 伸出窗口外的菜单、面板（2026-12-18）：独立窗口开流时带 `popupOverlay`，主画面一直框住采、不缩放；伸出去的那块由
    `RemotePopupOverlayCapture` 反复截下来（带透明度），经消息 90 `desktopPopupOverlay` 送到，代理进程在窗口外用透明面板画，
    点击坐标可以超出窗口（`RemoteDesktopGeometry.globalPoint(reach:)`）。弹出后约 0.2 秒出现，一张约 25 KB。坑：截单张时只有
    `captureImage` 截得到菜单，`captureSampleBuffer` 给的是全透明；采集范围里只有建它那一刻已在屏幕上的附属窗口；
    玻璃菜单在透明底下发灰，浅色外观时另按白底截一张取颜色。没要 `popupOverlay` 的（手机、内嵌窗口）照旧整幅缩小。
  - 独立窗口的声音（2026-12-18）：声音请求带 `windowAppOnly`，只采窗口所属 App（辅助进程放的也算），一条连接上各通道各放一路；
    整台 Mac 的声音仍同时只有一路。同一个 App 的几扇窗口只由一扇带着。
  - 全屏（2026-12-18）：窗口进、出全屏的约 0.5 秒里系统的窗口表查不到它，框住采时不能当成关窗（连续查不到 1.5 秒、或 App 退了才报）。
    几何消息带 `fullScreen`（窗口占满整块屏），独立窗口跟着铺满本机屏幕（不走系统全屏：无边框窗口进不去），退出时回原位。
  - 锁屏（2026-12-18）：那台 Mac 锁着时提不了窗、键鼠落在登录界面；独立窗口盖解锁入口（代理消息 0x1D），盖着时键鼠不发。
  - 红绿灯（2026-12-18）：被控端经辅助功能接口读出窗口自己三个按钮的位置随几何消息发来（`windowButtons`），独立窗口把自己的按钮
    叠在上面、各垫一个圆点盖住远端的。刚开流、锁屏时读不到，隔 0.5 秒重试；不知道位置时照 macOS 27 的位置摆并垫一块底。
  - 「打开窗口」的窗口墙（2026-12-18）：浮在屏幕中间的一面缩略图墙（`RemoteWindowWall`，照 AltTab），方向键 / ↩ / Esc。
    缩略图走窗口列表那对消息（请求里带 `thumbnailsFor`，一次 4 个，JPEG），只给列表里有的窗口截。
    墙上另摆没有窗口的 App，打字还能搜到装了没启动的（`RemoteWindowWallContent`、`RemoteAppLauncher`，后者与 iOS 共用）；
    原来单独的「打开 App」面板并进来了（2026-12-19）。
  - 试过、没做：让被控端按主控端的刷新节拍发帧。画面不再排队之后，系统每次刷新本来就取最新一帧；模拟里对齐反而多 2 ms、
    余量小时还漏帧。主控端的刷新相位仍随 QP0 PING 送到被控端（`uterm_rdma_session_get_peer_vblank`），目前没人用。
- **对端数值校验**：TCP 上来的 offer / 批量请求在 `RemoteRDMAPeerCheck` 一处校验。QP0 上的帧头、LZ4 条目、端点由 C 层校验：
  `frame_begin_is_valid`、LZ4 条目的落点与长度不超出帧、`peer_endpoint_is_valid`。
- **QP2**：两端都用 pread / pwrite，不再 mmap，所以文件被截断时只会报错，不会 SIGBUS。第一块数据要在 3 s 内到。
  被控端 uploadPrepare 后 5 s 等不到 finish 就撤销预挂。传输状态 `isBulkTransferInFlight` 交给服务端判断能不能让出。
  校验的含义是：两端对线上字节算的分块 SHA-256 一致、写入无错；不 fsync。
  - 两个方向各一条道，同时跑（2026-12-22，能力位 `RDMA_CAP_BULK_LANES`）。原来的 ACK 也走 QP2，两个方向同时传会撞在一起、
    两边都失败；现在收端的累计 credit、中止、发完三种包都走 QP0。offer 里带 `bulkLanes`，没有它的老版本在协商时
    就当没有 QP2，文件走 TCP，画面和输入照走 RDMA。
  - 同方向的几个文件在 C 层排队，等的上限按文件大小算（每 MiB 2 ms，50 ms 到 5 s），过了回 `EBUSY`。
  - 每次接收有一个令牌，发送必须带着它：晚到的旧请求不会写进下一个文件。
  - 「这一次没走成」（忙、文件打不开、取消、对端读盘出错）和「QP2 坏了」分开：前者两端对账（≤ 500 ms）之后接着用，
    错误标成 `bulkSkipped`；只有 QP 出错、对账对不上、SHA 不一致才在本会话停用 QP2（回复里带 `laneBroken`）。
  - 读盘后马上发，哈希和发送同时算。每个方向 30 MiB 缓冲，第一次用到才分配登记，到关会话才还。
- **测试**：`make test-rdma-core`（`scripts/rdma-core-test/`）用假 verbs 在一个进程里连两条会话，ASan+UBSan 与 TSan 各跑一遍。
  覆盖：
  - 并发关闭、关闭时有在途批量传输、收帧中途关闭（检查注销 MR 时没有挂着的接收）；
  - 接收池满、被占用的 surface 不被改写；
  - SHA 不一致、短包、错误 CQE；
  - 恶意帧头与 LZ4 条目、非法端点、旧版本对端；
  - ENOMEM 与指定口不回退；
  - 心跳判死与不误判、空闲 CPU；
  - QP2 双向同传、同向排队、失败与取消后还能用、旧请求、传输中拔线、画面和文件一起跑；
  - 会话池（`rdma_manager_test.swift`，两个 `RDMASessionManager` 各当一台 Mac）：同时协商、任一方向断开重连、断了的会话让出口。

  `scripts/rdma-core-test/bench.sh [Gbps] [MiB]` 是吞吐与延迟探针：假驱动按给定线速异步送，量单向、双向、和画面一起时的读数。
  它量的是我们自己的代码（流水、拷贝、哈希、调度），线和 QP 之间怎么抢带宽是模拟的。

  旧实现跑「在途批量传输时关闭」，ASan 报 heap-use-after-free；把释放顺序改回旧的，「收帧中途关闭」的用例会报违规和 UAF。

- **拔线瞬间的门铃页**（2026-12-17 真机，两台共 4 次）：内核在拔线时当场收回驱动映射的设备页，正在 `post_send` 的线程
  写门铃时段错误，整个 `uTermShellAgent` 退出，远程文件、命令一起断。现在只在「本线程正在调驱动发送」时兜住这一次写踩空：
  跳过那条写指令（反汇编核过：写门铃是最后一步、不拿锁），把会话标成 `device_gone`，控制线程马上以 ENODEV 报错，上层退回 HEVC，
  不等心跳判死。别处的段错误照旧崩溃、照旧出报告。
- **插回怎么发现**：`RemoteLinkStateWatcher` 听 configd 的网卡链路状态（`State:/Network/Interface/*/Link`），一变就在约 0.5 / 1.5 /
  3.5 / 7.5 / 15.5 s 各查一次端口，连上就给开着的桌面重新协商。原来用的 `NWPathMonitor` 在雷电口插回时不报（它不在默认路径上），
  只能等 60 s 的兜底复查。兜底复查还在，有人开着屏幕时改成 10 s。

- **会话活着时不注销任何 MR**（2026-12-17 真机）：驱动把刚注销的登记号立刻分给下一次登记，活着的 QP 还按旧映射访问，内核
  几毫秒内把整条通道打成错误态。三次换缓冲里，重用旧号的两次都断，拿到新号的那次没事。表现是刚接上 RDMA 约 1 s 就掉回 HEVC
  6 s，拖拽明显卡。现在两端换下来的 surface 连同登记留作备用、轮着用，只在 close 里、QP 销毁之后注销；名额
  （`RDMA_MR_CACHE_BUDGET`）用光后（一直拖着改窗口尺寸会走到这一步）新的 surface 不再登记，条带经已登记的中转缓冲多拷一次，
  会话照常用（2026-12-22；原来是这一帧以 ENOBUFS 失败、整条会话重来）。
  不到一条带的小画面经 staging 收，不占名额。假驱动会模拟重用登记号，测试拦着。
- **没有 RDMA 时的内网帧率**（2026-12-17 真机）：低延迟码控的硬件编码器是串行的，4608×2592 画面在动时 M3 Ultra 一帧 28 ms、
  M5 Pro 22 ms，上限就是 34 / 40 fps。现在编码器跟不上时主流按 2/3 编（13 / 10 ms，60 fps），停下来由旁路精修补全尺寸
  （`RemoteEncoderThroughput`）。同一天还修了 10-bit 低延迟模式在 3840×2160@60 整帧全丢：声明帧率要按 16 对齐后的尺寸算、
  且严格低于级别上限。

- **独立窗口（代理进程）的画面缓冲归主程序拿着**（2026-12-17）：发给代理的只是 IOSurface 编号，代理不增加使用计数；收端看使用计数
  决定能不能往上写。在途的和正显示着的那一帧由 `WindowProxyFrameFlow` 拿着。名额满时只留最新一帧、有回执就补发，不能丢：
  画面停下后没有下一帧。
- **内网 Wi-Fi 卡的多半是 AWDL**（2026-12-17 两台实测）：到路由器的 ping 每 524 ms 停 80–300 ms，占 22–26% 的时间，信号 -23 dBm、
  不丢包。524 ms 是 AWDL 的周期；路由器在 40 信道，AWDL 的信道表是 `40 40 149 149 …`，网卡要定期离开去 149。看 `wifip2pd` 日志的
  `Updated AWDL channel sequence`，用它的服务里有通用控制。App 关不掉它。

### 5.2 还没做 / 要在真机上确认的

- Phase 1 之外的方案项：QP0 文件小 RPC、QP2 选择性重传、诊断页显示当前走的网卡与 `rdma_enX` 线速。
- QP 进 ERR 的冲刷行为、`IOSurfaceIsInUse` 跨进程语义：在两台真机上验证（见 5.3）。
- QP2 真坏了（QP 进错误态）之后，本会话的文件一直走 TCP，直到会话重建；没有单独重建 QP2。
- 2026-12-22 的改动只在假驱动上测过，真机要看的见 5.3 第 9–12 条。

### 5.3 真机验证清单（两台 Mac 雷电直连，Developer ID 构建）

1. 开远程桌面、看日志「数据面已连通」。拔线：空闲时约 3–4 s、推流时 1 s 内看到「数据面已拆除」，画面继续以 HEVC 出、窗口不关。
2. 空闲连接（不开桌面）放 1 分钟：活动监视器里两边的 uTermShellAgent CPU 接近 0（旧版约一核 25%）。
3. 开 9 路以上窗口流，挨个切换、缩放：不出现黑块或残留条带（新 surface 先收全帧）。
4. 快速滚动长文档：无撕裂、无错位条带（被占用的 surface 不覆写、脏区合并）。
5. `utermctl mac-put` / `mac-get` 传 1 GB 文件：两边 SHA 一致。传到一半拔线，命令回退 TCP 完成，辅助进程不崩。
6. 一台装 2043 旧版、一台装新版，互相连：两个方向都直接走 HEVC，日志里探活失败，画面正常。
7. 一台 Mac 两个雷电口接两台 Mac：两条连接各自通（端口轮换），关掉其中一条不影响另一条。
8. App 强退后马上重开、对端 Mac 重启、合盖休眠再开：RDMA 能重新连通，不出现 ENOMEM 卡死。
9. 两台 Mac 互相投屏：同时打开、任一边断开重连、拔线再插，两个方向都回到 RDMA，日志里没有来回互抢。
10. 两个方向同时各传 4 GB，另开一路 4K 画面：记下各方向吞吐、帧耗时与输入延迟。假驱动里各 QP 平分线速，
    真驱动怎么在 QP1 / QP2 之间排、双向能不能各跑满，只有真机知道。
11. 传 10 GB 文件时强退再打开 uTerm：文件不断（走远控进程自己的辅助进程），画面先退 HEVC 再回 RDMA。
12. 连着拖动改窗口尺寸 2 分钟：画面不掉回 HEVC；名额用光之后看帧耗时多了多少（多一次拷贝）。

### 5.4 真机结果（2026-12-17，MacBook Pro M5 Pro ↔ Mac Studio M3 Ultra，80 Gbps 直连，build 2084 / 2085）

- **激活与恢复**：换包后自动激活；主控端、被控端各重启一次都自己恢复（建连发起到激活约 1.4 s），没有 ENOMEM。
- **旧版混用**：2084 连 2045 时 RDMA 不激活，连接与文件传输照常。
- **空闲功耗**：连接空闲时主控端辅助程序 60 s 用 0.23 s CPU。
- **完整性**：1 GB / 4 GB 收发，两端 SHA-256 一致。
- **QP2 核心吞吐**（直接调 `RDMABridgeCore.c`，4 GB，新旧交替各两轮）：pread / pwrite 新版除一次 7.3 GB/s 外都在 9.0–9.4 GB/s；
  mmap 旧版（`485ac9084`）1.5–7.5 GB/s，收到新文件时只有约 2 GB/s。
- **经 App 的 `mac-get` / `mac-put`**：RDMA 段和核心一样快，10 ms 步长的时间线里 4 GB 收 0.46 s（9.4 GB/s），辅助程序 96% 的
  CPU 时间在性能核上。命令总时长 1.2–2.2 s，多出来的主要是**最后一次 `close()` 等 SSD 消化刚写的数据**：客户端关 `.part` 用了
  0.76–1.06 s；普通程序写 4 GB 再关文件也一样（MacBook 约 0.7 s，Studio 约 0.5 s，1 GB 约 0.1 s）。这是系统行为，不用改。
  所以 `utermctl` 报的 MiB/s 是含落盘的整条命令速率，不是线速。
- **QP2 预分配 + I/O 策略解限 + 遥测（build 2090 双机复测）**：`RDMABridgeCore.c` 加入 `F_PREALLOCATE + ftruncate`、
  `IOPOL_IMPORTANT`、`DISPATCH_BLOCK_DETACHED | DISPATCH_BLOCK_ENFORCE_QOS_CLASS` 与 `RDMA QP2 RX/TX perf` 分段日志后，
  4 GiB `mac-get` QP2 段实测 `495.5 ms`（`8.67 GB/s`，`io_sum=336.7 ms`，`io_max=1.5 ms`，`stalls=0`），端到端命令降至 `0.95 s`（`4.31 GiB/s`）；
  4 GiB `mac-put` QP2 段实测 `462.5 ms`（`9.29 GB/s`，`drain=0.4 ms`），端到端 `1.09 s`（`3.76 GiB/s`）；2 GiB 往返 SHA-256 逐字节一致。
- **别用 `sample` 量这条路**：它反复暂停进程，会把 0.46 s 的传输拖成几秒，还显示线程「卡在 `pwrite`」。用
  `proc_pid_rusage`（性能核用时、周期数）和文件增长的时间线。
- **还没做**：5.3 的第 1、3、4、7 条，第 5 条的中途拔线，第 8 条的休眠再开。

## 6. 安全与认证边界备忘

- **RDMA 不越权**：Apple Silicon 的硬件 DART（IOMMU）默认拒绝一切未注册内存，对端只能访问显式 `ibv_reg_mr` 的用户态缓冲区，无法触及内核、WindowServer、`SecurityAgent`、TCC 或 Secure Enclave。
- **跨 Mac 验证体验**：日常解锁与管理员审批优先依赖同一 Apple Account 的 **Apple Watch**；手表未连时，回退到 uTerm 的 `RemoteAuthPrompt`（可进一步在 Mac 主控端结合本机 `LAContext` Touch ID 验本人后从本机钥匙串代填目标 Mac 登录密码）。
