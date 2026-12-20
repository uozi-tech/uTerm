# 远程控制运行时、守护进程与系统验证框备忘

> 整合自原 `remote-control-daemon-plan.md` 与 `remote-control-research.md` 中持续有效的架构约束与线上踩坑记录（早期调研与开发日志见 git 历史）。

## 1. 被控端远控进程（`uTermRemoteHost.app`）

被控端的网络与采集跑在 `Contents/Helpers/uTermRemoteHost.app`：带沙盒的 LaunchAgent，由 `SMAppService.agent` 注册，launchd 在 App 连接 mach 服务 `com.uozi.uTerm.RemoteHost` 时按需拉起，使 App 崩溃或更新期间已建连接不断。

### 核心不变式
- **同源双跑 + 抽象终端入口**：`RemoteHostServer` / `RemoteHostConnection` / 桌面 / 中继代码在远控进程里真实服务；App 内同名实例在 `agent != nil` 时仅镜像状态（`applyAgentState`）并转发操作。服务端只能经 `RemoteHostSessions` 访问终端（进程内 `RemoteRegistrySessions`；远控进程内 `RemoteForwardedSessions`，经 XPC + 512 KiB 信用窗口流控）——**禁止被控端代码直接访问 `TerminalSession` / `TerminalSessionRegistry`**。
- **XPC 协议只加不改**（`Features/Remote/Agent/RemoteHostAgentProtocol.swift`）：更新后旧进程可能仍在服务，新操作加 case、新字段加可选。**所有交给 XPC 的闭包与监听器 delegate 必须标 `@Sendable`**（XPC 在自有队列回调，继承 `@MainActor` 会触发 `_dispatch_assert_queue_fail`）。
- **钥匙串与配置归 App**：远控进程无钥匙串访问组，App 在 `hello` 下发身份/信任表/中继配置/设置（内存持有），变更回传 App 落盘（App 不在时排队）。被控端账号清单见 `RemoteHostAgentBridge.secretAccounts`。
- **TCC 权限归属（2026-11-14 实测）**：
  - 屏幕录制（含音频）、本地网络归属父 App `uTerm`；
  - **辅助功能（PostEvent：键鼠、解锁、帘幕）按远控进程自身身份判定**，需在系统设置单独开启「uTerm 远程控制」。权限查询与申请一律走 `RemoteHostPermissionSource`，禁止在 App 进程拿 `CGPreflightPostEventAccess` 当被控端状态。
  - 沙盒内无法直读用户文件，远程文件与命令委托给内嵌的 `uTermShellAgent.xpc`。
- **系统设置显示名与图标**：`uTermRemoteHost/Info.plist` 中未本地化 `CFBundleDisplayName` 必须等于 `uTermRemoteHost`，否则系统忽略 `*.lproj/InfoPlist.strings`。图标由 `scripts/render-helper-icon.swift` 生成。本机终端 `Helpers/uterm-holder.app` 同理（资源在 `Config/uterm-holder/`，不可放 `uTermHolder/` 共享源码目录）。开发机如出现旧名/白图标，用 `lsregister -dump` 查 DerivedData 副本并 `lsregister -u`。
- **不启用远控进程的场景**（退回 App 进程内服务）：测试宿主、未装在 `/Applications` 或 `~/Applications` 的构建、用户在登录项关掉它、`DefaultsKey.remoteHostAgentDisabled`。
- **宽限期与版本切换**：App 崩溃宽限 120s、Sparkle 更新宽限 300s（⌘Q 立即退出）；**回来的 App build 号不同时旧进程立即退出**（换包后过不了 `-67065` 验签，tccd 也不认录屏授权）。握手 10s 超时（`RemoteHostAgent.helloTimeout`），连续失败自动注销重注册。
- **进程身份与构建约束**：bundle id 前缀统一取自 `UTERM_BUNDLE_ID`（代码走 `AppIdentity` / `uTermHolder/CodeSigningTeam.swift`，iOS 用 `Bundle.main.bundleIdentifier`）；钥匙串服务名、日志 subsystem、队列名、UTType **不随前缀变**。新增被控端引用文件需同步加入 `project.pbxproj` 中 `uTermRemoteHost` 的 `membershipExceptions`（包含列表）；远控进程**不可链接包内动态库**（`verify-distribution-signing` 守门）；`Config/com.uozi.uTerm.RemoteHost.plist` 变更会触发注销重注册，尽量少改。

### 测试与发布验证
- 单元测试：`RemoteHostAgentTests`（匿名 XPC + 真 `RemoteMacClient`）。
- 实测脚本：`scripts/remote-host-live-test.sh`（登记临时 launchd 任务跑 `RemoteHostAgentLiveTests`，验沙盒、mach 通信、双端验签、内嵌文件服务与 App 重启续接）。
- 公证包手工清单：SMAppService 注册、辅助功能/录屏 TCC 归属、Sparkle 换包断连恢复、真机端到端远控。

## 2. 被控 Mac 系统验证框（Touch ID / 密码）

指纹无法跨设备转发，走系统框的「使用密码…」退路并复用主控端解锁密码（协议能力 `desktop-auth-prompt`，消息 60 `desktopAuthPrompt` / 61 `desktopAuthPromptResult`，门禁同 `canUnlockRemotely` 且与解锁互斥）。

- **沙盒限制与触发方式**（`Features/Remote/Desktop/RemoteAuthPrompt.swift`）：沙盒内 AX 读不到 `SecurityAgent` / `coreautha`（-25204），按 `proc_name`（避免窗口属主名本地化）+ `layer > 0` + 边长 ≥ 100 识别。窗口弹出时不一定在前台，必须先点标题区（顶边下 30pt）激活；未进密码框时 `LocalAuthentication` 按回车、`SecurityAgent` 先 Tab 再回车（2026-12-05 复测 `pam_tid` 触控 ID 页需回车切密码框）。
- **安全输入归属核对（2026-11-30 事故教训）**：禁止用全局 `IsSecureEventInputEnabled()`（1Password / 终端安全输入开着时会导致把密码打进只有「好」的 `SecurityAgent` 提示框）。**每次打字前必须核对 `CGSessionCopyCurrentDictionary()` 的 `kCGSSessionSecureInputPID` 等于目标验证框的 PID**；否则返回 `noPasswordField` 并忽略该窗口号。
- 仅支持生物识别的框（`.deviceOwnerAuthenticationWithBiometrics`、Apple Pay）无密码退路，界面明确提示。

## 3. 中继（`relay/`）与跨网音频

- `relay/` 为独立 Go 模块（TCP 中继 + UDP STUN，只转发不解密，见 `relay/PROTOCOL.md` 与 `relay/README.md`）。测试需加 `GOWORK=off`（`cd relay && GOWORK=off go test -race ./...`），端到端跑 `make test-relay-e2e`。成员私钥严禁写入日志。
- 远程桌面音频经真实 `uterm-relay` 端到端用例在 `make test-relay-e2e` 中校验（需启用 `link-flow`）；弱网仿真脚本 `make test-weak-network` / `make test-network-lab` 报告输出至 `build/`。

## 4. 系统监控（「我的 Mac」详情）

协议能力 `system-stats`，消息 92 `systemStatsSubscribe` / 93 `systemStats`。被控端在远程控制开着时一直每 2 秒采一次、留最近 2 分钟的 CPU（`RemoteSystemRecorder`）；主控端有人在看才订阅，第一份带上整段曲线（`cpuHistory`），之后只推新的一份。老 Mac 收到 92 会断开整条连接，只对声明了的发。

- **采样跑在带沙盒的远控进程里**（2026-12-20 探针）：`host_statistics` / `getloadavg` / 卷容量都放行；**网卡计数必须走 `IFMIB`**，`NET_RT_IFLIST2` 给沙盒进程只报低 32 位。CPU 计数是 32 位的，按绕回相减。
- **看详情就会去连那台 Mac**（`RemoteSystemMonitor`，和窗口共用一条连接，走 `acquireClient` / `releaseClient`）：窗口最小化、被完全盖住、锁屏时放手。
- 自动连一律用 `connect(quietly: true)`：那台 Mac 已经不认得本机时当场作罢，不在那边留一个审批框；握手带 `quiet`，没接显示器的 Mac 不会为它叫醒屏幕、预建虚拟屏。
