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
// 建立 RDMA 会话并返回本端 3 条 QP 的 GID[0]/LID/QPN/PSN
func rdmaPrepareSession(_ sessionID: String, deviceName: String, reply: @escaping @Sendable (Data?, String?) -> Void)
// 收到对端 rdmaOffer 后推进 INIT -> RTR -> RTS
func rdmaConnectSession(_ sessionID: String, peerOffer: Data, reply: @escaping @Sendable (String?) -> Void)
// 绑定 / 解绑某个桌面通道的双缓冲 IOSurface（NSXPCConnection 原生零拷贝传 IOSurface）
func rdmaBindSurface(_ sessionID: String, channel: UInt32, slot: Int, surface: IOSurface, reply: @escaping @Sendable (String?) -> Void)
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

## 4. 安全与认证边界备忘

- **RDMA 不越权**：Apple Silicon 的硬件 DART（IOMMU）默认拒绝一切未注册内存，对端只能访问显式 `ibv_reg_mr` 的用户态缓冲区，无法触及内核、WindowServer、`SecurityAgent`、TCC 或 Secure Enclave。
- **跨 Mac 验证体验**：日常解锁与管理员审批优先依赖同一 Apple Account 的 **Apple Watch**；手表未连时，回退到 uTerm 的 `RemoteAuthPrompt`（可进一步在 Mac 主控端结合本机 `LAContext` Touch ID 验本人后从本机钥匙串代填目标 Mac 登录密码）。
