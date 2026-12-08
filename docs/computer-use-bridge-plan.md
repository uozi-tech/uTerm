# Computer Use 桥：让 AI 经远控链路操作配对过的 Mac（实施方案）

状态：方案 v2（2026-12-05），已定稿，开工。v2 相对 v1 的改动（维护者定）：**不加任何新开关，改为每次会话由人单次授权**；
**AI 与人的远程桌面共存**，不互相排斥。实施者先读完本文，再读文末「动手前必读」列的文件。

## 1. 要做什么

本机的 AI（Claude Code、Codex……）经 `utermctl` 对**配对过的另一台 Mac** 做 computer use：截屏、看窗口、点击、拖动、
滚动、按键、打字。链路复用现有远控（局域网 / 打洞 / 中继，端到端加密、配对信任），被控 Mac 不用开 SSH、不用装别的东西，
开着 uTerm、打开了「允许远程桌面」就行。

| 已有 | 这次加 |
|---|---|
| 远程桌面（人看视频流、人手操作） | 给程序用的**单张截图 + 高层动作**，不开视频流，可与人的远程桌面同时进行 |
| `utermctl mac-*`（文件、命令，走 `uTermShellAgent.xpc`） | `utermctl mac screen / click / type …`（走远控进程里的采集与注入） |

不做：
- 不给 iOS 做主控（命令行只在 Mac 上）；iPhone 也不是被控端。
- 不经命令行解锁屏幕、不往系统验证框 / 密码框里打字（§3.4）。
- 不加设置开关（主控端、被控端都不加）；不做「永久授权」。
- 不在本仓库里内置 AI 循环：AI 在调用方，uTerm 只做桥。

## 2. 形式：协议新能力 + `utermctl` 子命令 + 技能文档；MCP 适配器第二期

- uTerm 给 AI 的入口一直是「`utermctl` + `skills/uterm`」。截图写成 PNG 文件、命令行打印路径，Claude Code 用 Read 工具看图。
- 动作在**被控端展开**成事件序列（按下→抬起、拖动插值、组合键），不把底层鼠标事件一条条经网络发：中继往返几百毫秒时，
  按下与抬起分在两条消息里会变成长按、拖动会断。
- 动作词汇对齐 Anthropic computer use 工具（`screenshot` / `left_click` / `double_click` / `left_click_drag` / `key` /
  `type` / `scroll` / `mouse_move` / `cursor_position` / `wait` / `zoom` / `hold_key`）。
- 第二期 `utermctl mcp --mac <名字>`：纯 Python 标准库的 stdio MCP 服务，暴露同词汇的 `computer` 工具，图片作为 image content 回给模型。

## 3. 授权模型（硬约束）

### 3.1 单次授权：人在主控端点一次「允许」，只管这一次会话

没有设置开关。授权是**一次会话一次**，由坐在主控端（发命令的这台 Mac）前的人在 uTerm 的界面里批，命令行和 AI 批不了。

流程：
1. AI 第一次对某台 Mac 调 `mac screen` / `mac click` 等（这台 Mac 没有有效授权时），uTerm 在主控端弹一个浮动面板
   （`NSPanel`，做法同 `RemotePairingPanel` / `RemoteDeviceGroupPrompt`：uTerm 常以无窗口的后台模式运行，所有空间可见、
   不抢焦点但要醒目）：

   > **允许「claude」查看并操作「Jacky 的 MacBook Pro」的屏幕？**
   > 调用方：claude（进程 4312）· 自称 Claude Code
   > 它能截图、移动鼠标、点击和打字，直到你停止或 15 分钟没有操作。
   > 〔拒绝〕 〔允许〕

   - 「调用方」取**真实的对端进程**：`ControlServer` 在 accept 后用 `getsockopt(LOCAL_PEERPID)` 拿 utermctl 的 pid，
     再往上找第一个不是 shell / utermctl / python 的祖先进程，取它的可执行文件名（`proc_pidpath` / `proc_name`）。
     「自称」是 utermctl 传来的 `--agent` 名字（默认取环境变量 `UTERM_AGENT_NAME`，没有就不显示），只作参考，标明是自称。
   - 只有「允许 / 拒绝」两个选项；没有「总是允许」。
   - 命令行这边阻塞等批复，最长 90 秒（期间照常发心跳并 `IOActivity.touch()`，`ControlServer` 的静默预算是 120 秒）。
     超时回 `authorization_timeout`，拒绝回 `authorization_denied`。同一台 Mac 同时有多个请求在等时只弹一个面板，批复对它们一起生效。
   - 有应用锁时（`AppLockModel` 锁着）先解锁再显示面板，或面板上点「允许」时要求解锁——实施时选一种，原则是锁着的 uTerm 不能被放行。
2. 批了之后得到一份**授权**（`ControlScreenGrant`）：记在主控端内存里（不落盘、不进 iCloud），键是被控 Mac 的设备 ID，
   内容是调用方进程信息、批准时刻、最近一次使用时刻。授权结束的条件，任一满足即结束：
   - 15 分钟没有任何屏幕请求；
   - `utermctl mac release`；
   - 主控端的指示条或被控端的指示条上点了「停止」；
   - 调用方进程退出（授权绑定批准时的那个祖先进程 pid + 启动时间；之后来的请求祖先对不上就当成新调用方，重新问）；
   - uTerm 退出。
   结束后再来的请求重新弹面板。被控端点了「停止」的，回 `stopped_on_mac`，下一次请求同样重新弹面板。
3. 授权覆盖查看与操作全部动作，不再要求现有的「允许执行命令与写入」开关。命令行接口的主开关（`ControlSettings.isEnabled`，
   socket 是否监听）照旧，那是现有的基础设施，不属于这次新加的东西。

被控端：现有门禁照旧——必须是信任表里的设备（配对 / 设备组）、「允许远程桌面」开着、有屏幕录制授权；没有「uTerm 远程控制」的
辅助功能授权时只能截图（`canControl = false`，输入动作回 `no_control`）。被控端不另问人：它和人用远程桌面是同一份信任
（那台 Mac 是配对过、开了远程桌面的），而且被控 Mac 常常没人坐着。

### 3.2 两头都看得见、停得下

- **主控端**：授权有效期间屏幕顶部常驻一条胶囊（复用 `RemoteDesktopIndicator` 的视图样式，另起一个面板对象
  `ControlScreenGrantIndicator`）：「claude 正在操作 Jacky 的 MacBook Pro · 停止」。多台就列多个，点「停止」立即结束那份授权
  并关掉被控端的会话。
- **被控端**：AI 会话期间指示条常驻，与人的远程桌面并列显示：「‹设备名› 上的 AI 正在操作这台 Mac · 停止」。
  `RemoteHostServer` 新增 `agentViewer`（与 `desktopViewer` 并列，§3.3），指示条两者都有时显示两行或合成一句。
  点「停止」结束 AI 会话（回 74 `stoppedOnMac`），不影响人的远程桌面；之前的「断开」只断人的。
- 被控端每个动作记一条日志（`AppLogger.notice`，`RemoteLog.category`）：设备名、动作种类、坐标；**打字只记字数，不记内容**。
  主控端同样记一条（调用方进程名、目标 Mac、动作种类）。

### 3.3 与人的远程桌面共存

- AI 会话**不调** `claimDesktop`、不顶掉谁，也不被人的远程桌面顶掉：被控端的 `desktopViewer`（人，至多一个，后来者接管的老规矩不变）
  与 `agentViewer`（AI，每条连接至多一个，可以来自不同设备）互不影响。
- 视频流照常推：人在远程桌面窗口里实时看到 AI 的操作；AI 截图走单独的 `SCScreenshotManager`，不从视频帧里取。
- **人优先**：被控端只要收到人的输入——本机物理键鼠，或任何一条远程桌面流上的 `desktopInput`——就把所有 AI 会话的输入暂停 3 秒，
  期间 AI 的输入动作回 `user_active`（截图照常，调用方等一会儿重试）。实现：`RemoteHostServer` 记一个「人最后输入时刻」，
  `RemoteDesktopStreamer` 每次注入人的输入时更新（现在只有 `onFirstInput`，加一个每次都调、但做了节流的回调，或直接在流的注入路上写原子时间戳）；
  本机物理输入见 §5.5。
- 注入串行：人的流和 AI 会话可能在不同连接（不同队列）上注入。AI 的一个动作计划（如一次拖动：按下…抬起）执行前取一把
  全服务共享的「注入锁」，执行期间若有人的输入到来就中止计划并补发抬起（不留按着的键 / 键），回 `user_active` 和 `completedSteps`。
  人的输入不等锁（人优先、不能卡人的手感）。
- 同一条连接上既开着远程桌面又开着 AI 会话（主控端那台 Mac 上开着这台 Mac 的远程桌面窗口，AI 也在操作它）：同上，不特殊处理。

### 3.3.1 允许并观看（2026-12 补）

授权面板上开会话的那种请求多一个按钮「允许并观看」（「允许」「拒绝」照旧，确认系统授权框的那种请求不加）：
点它 = 允许 + 在主控端打开那台 Mac 的屏幕窗口（`RemoteDesktopWindow`，一台 Mac 一扇），从**旁观**起步，主控 Mac 前的人实时看着 AI 操作。
没有设置开关。

- **只看**：本机键鼠、滚轮、粘贴、系统快捷键捕获、剪贴板一律不发也不收；不要光标形状，本机指针在画布上就是普通箭头，
  画面上另画那台 Mac 的指针。窗口顶栏名字后面一块醒目的「旁观中」，右边一个「接管」按钮；窗口选择、帘幕、远程解锁、
  替验证框填密码在旁观时都不给（锁屏 / 验证框只在底部提示「先点「接管」」）。主控端靠 `RemoteDesktopSession.watchOnly`
  把门：`canControl` 在旁观时恒为 false，画布、粘贴、快捷键钩子本来就都看它。
- **协议**：开流请求加可选的 `watchOnly`（老 Mac 不认这个键，照常开流，主控端这一侧照样什么都不发）。新 Mac 对旁观的这一路
  按不能控制处理（不建注入器、不调 / 不提窗口、不回传剪贴板，`DesktopViewer.canControl = false`，于是帘幕、解锁、验证框代填
  在被控端也被拒），`DesktopViewer.isWatching` 让指示条写「×× 正在观看这台 Mac」（设置页里写「正在观看」），回复里
  `watchOnly: true` 照回。远控进程报给 App 的状态（XPC）里 `DesktopViewer` 加可选的 `isWatching`，老远控进程不报当作不是旁观。
  旁观的人不发输入，所以不触发「人优先」，AI 照常操作。
- **接管**：点了才变成普通远程桌面。被控端那一路是按旁观开的（没有注入器），所以按可控制**重开一次流**（`RemoteDesktopSession.takeOver`）：
  画布留着上一张画面不盖「正在连接」，几百毫秒后新流接上，之后与平时完全一样。代价就是这一次重开（采集与编码器重建、
  第一帧是关键帧）；不做流内切换，省掉一条新消息和能力协商。
- **不挤掉正在看的人**：被控端的人的远程桌面只有一路（`desktopViewer`，后来者接管）。旁观请求不带 `displaceViewer` 时，
  别的连接正看着就不开，回 `desktopStarted`（`failure: occupied`，`occupiedBy` 是它的设备名）；窗口盖一层
  「×× 正在看 YY 的屏幕。旁观会把它挤掉……」，按钮「仍要旁观」（带 `displaceViewer` 重开），或点顶栏「接管」（普通开流，
  照老规矩接管），或者直接关窗口（AI 照常操作）。`occupied` 只回给发了 `watchOnly` 的新主控端。老 Mac 不认旁观，照旧会挤掉。
- **授权结束**（放掉、任一端停止、闲置 15 分钟、调用方退出、换了调用方）：还在旁观的窗口自动关掉；点过「接管」的不动
  （那是人自己的会话了）。那台 Mac 的屏幕窗口原本就开着时，点「允许并观看」只把它带到前面，不改它的模式。
  落点：`RemoteDesktopWatchRouter`（mac-only，记每台 Mac 的屏幕窗口开着没有、是不是旁观；开窗口的入口由 App 在 Scene 环境里装上）、
  `ControlScreenGrants.respond(_:allow:watch:)` 与 `onWatch` / `onWatchEnded` 两个钩子。
- 没接显示器的 Mac：旁观开流和平时一样会整理显示器（占位屏 → 2 倍虚拟屏），AI 的会话照旧跟着主显示器走，换屏后第一个输入回
  `display_changed`，重新截图后照常（`RemoteComputerUseEndToEndTests.test_allow_and_watch_opens_a_watching_screen_alongside_the_program`）。

### 3.4 绝不经 AI 做的事（不是开关，写死）

- 锁屏：截图回 `locked: true`（照样给图），一切输入动作回 `screen_locked`。不提供解锁动作。
- 系统验证框在屏上（`RemoteAuthPrompt` 能识别 SecurityAgent / coreautha）：输入动作回 `auth_prompt`。
- 系统隐私授权框在屏上（TCC：「uTerm 想要控制 System Events」「想要访问桌面文件夹」）：程序的合成点击点得到它，也就能替人点
  「允许」（2026-12-08 两台真机实测）。所以这时程序的输入动作（含聚焦窗口）先回 `consent_prompt`，附上框那块的截图
  （`ImageMeta.region` 是框的范围），不注入；截图、光标、窗口列表、`wait` 照常。主控端收到后经 `ControlScreenGrants.confirm`
  在同一个面板上问人（调用方、Mac 名、动作的人话描述、框的截图，按钮「允许这一次」「拒绝」，点允许同样要过应用锁），
  人点了才带 `consentConfirmed: true` 重发同一个动作；拒绝回 `consent_denied`，90 秒没人点回 `authorization_timeout`。
  确认只管那一个动作，不缓存，下一个动作再问；带了确认的请求只跳过这一条，锁屏、验证框、安全输入、有人在用照旧拒绝。
  识别：`RemoteConsentPromptDetector` 按窗口所属进程名 `UserNotificationCenter`、layer > 0 认（不按框里的文字，文字随语言变；
  macOS 27.2.1 实测 layer 26、约 410×342 点）。
- 安全输入开着（`IsSecureEventInputEnabled()`，密码框、终端的安全键盘输入）：`type` 与 `key` 回 `secure_input`，点击照常。
  宁可误拒，文案说明原因，让人自己处理。
- 不开帘幕（`RemoteCurtain`）：AI 操作时 Mac 前的人必须看得见。

## 4. 协议

能力：`RemoteConstants.Feature.computerUse = "computer-use"`，被控 Mac 在握手里声明。主控端只对声明了的 Mac 发下面的消息
（老 Mac 收到未知类型会断开整条连接），没声明时 CLI 回 `mac_too_old`。

消息（编号接着 68；动手前 grep 确认没被占）：

| 编号 | 名字 | 方向 | 通道 | 负载 |
|---|---|---|---|---|
| 70 | `computerUseOpen` | 主控 → Mac | 0 | `RemoteComputerUseOpenRequest`（JSON） |
| 71 | `computerUseOpened` | Mac → 主控 | 会话通道 | `RemoteComputerUseInfo`（JSON，失败时 `failure` 非 nil） |
| 72 | `computerUseRequest` | 主控 → Mac | 会话通道 | `RemoteComputerUseRequest`（JSON） |
| 73 | `computerUseReply` | Mac → 主控 | 会话通道 | `[u32 JSON 长度][RemoteComputerUseReply JSON][图片字节，可空]` |
| 74 | `computerUseClose` | 双向 | 会话通道 | `RemoteComputerUseClose`（JSON：`reason` = `released` / `stoppedOnMac` / `idle` / `targetGone` / `error`） |

新文件 `uTerm/Core/Remote/RemoteComputerUseProtocol.swift`（`nonisolated`，两端共用，**也编进 `uTermRemoteHost`**）：

```swift
nonisolated struct RemoteComputerUseOpenRequest: Codable, Equatable, Sendable {
    var requestID: UUID
    /// 给被控端指示条看的调用方名字（主控端核过的进程名，不是自称）。
    var agentName: String
    var displayID: UInt32?        // nil = 主显示器
    var windowID: UInt32?         // 只操作一个窗口；坐标按窗口算（同远程桌面窗口模式）
}

nonisolated struct RemoteComputerUseInfo: Codable, Equatable, Sendable {
    enum Failure: String, Codable, Sendable { case disabled, screenPermission, captureFailed, windowGone }
    var requestID: UUID
    var failure: Failure?
    var message: String?
    var canControl: Bool = false
    var controlNote: String?
    var target: RemoteComputerUseTarget = .init()   // 点尺寸、原生像素尺寸、displayID、windowID、窗口标题
    var displays: [RemoteDesktopDisplaySummary]?
}

nonisolated struct RemoteComputerUseRequest: Codable, Equatable, Sendable {
    var requestID: UUID
    var action: RemoteComputerUseAction
    var settleMillis: Int?                     // 做完等多久再回，默认 250，上限 3000
    var screenshotAfter: RemoteComputerUseShot? // 做完顺带截一张
}

nonisolated enum RemoteComputerUseAction: Codable, Equatable, Sendable {
    case screenshot(RemoteComputerUseShot)
    case move(x: Double, y: Double)
    case click(x: Double, y: Double, button: RemoteComputerUseButton, count: Int, modifiers: [String])
    case mouseDown(x: Double, y: Double, button: RemoteComputerUseButton)
    case mouseUp(x: Double, y: Double, button: RemoteComputerUseButton)
    case drag(path: [RemoteComputerUsePoint], button: RemoteComputerUseButton, modifiers: [String], durationMillis: Int)
    case scroll(x: Double, y: Double, dx: Double, dy: Double, unit: RemoteComputerUseScrollUnit, modifiers: [String])
    case key(combo: String, repeatCount: Int)          // "cmd+shift+t" / "return" / "escape"
    case holdKey(combo: String, durationMillis: Int)
    case type(text: String)
    case cursor
    case windows
    case focusWindow(id: UInt32)
    case wait(millis: Int)
}

nonisolated struct RemoteComputerUseShot: Codable, Equatable, Sendable {
    var maxLongEdge: Int = 1456
    var maxPixels: Int = 1_150_000
    var region: RemoteComputerUseRect?    // 归一化区域（zoom）：按原生像素裁、再按上面两项缩
    var format: Format = .png              // png | jpeg（质量 0.8）
    var includesCursor: Bool = true
}

nonisolated struct RemoteComputerUseReply: Codable, Equatable, Sendable {
    var requestID: UUID
    var error: RemoteComputerUseError?    // code（§8）+ message + completedSteps
    var target: RemoteComputerUseTarget?  // 窗口挪了 / 改了大小时更新
    var image: ImageMeta?                 // width/height(像素)、region、format、capturedAt
    var cursor: RemoteComputerUsePoint?   // 归一化
    var windows: [RemoteDesktopWindowSummary]?
    var locked: Bool?
    var humanActive: Bool?                // 有人（本机或远程桌面）在操作
}
```

约定：
- **线上坐标一律是目标（显示器或窗口）的归一化坐标 0…1，左上角原点**，与 `RemoteDesktopInput` 相同。像素坐标只存在于主控端（§6.3）。
- 修饰键用字符串（`cmd` / `shift` / `option` / `control` / `fn`），组合键解析在被控端；解析失败回 `invalid_key`，列出认得的名字。
- 一条 `computerUseReply` 一帧放得下（帧上限 4 MiB）；超了降 JPEG 质量重编，仍超回 `capture_failed`。
- 会话通道和文件通道一样单独排（`RemoteLinkFlow`），传图时不卡终端按键。
- 授权是主控端的事，**协议里没有授权消息**；被控端只认配对信任与「允许远程桌面」。

## 5. 被控端实现（跑在远控进程里）

### 5.1 落点

- 新文件 `uTerm/Features/Remote/Desktop/RemoteComputerUseSession.swift`（mac-only，对 iOS 排除；**加进 `uTermRemoteHost` 的编译列表**——
  pbxproj 里 `Exceptions for "uTerm" folder in "uTermRemoteHost" target`）。
- `RemoteHostConnection` 接 70 / 72 / 74，每条连接至多一个会话（新开时关旧的）。连接断开、远控进程退出时关会话、清 `agentViewer`。
- **不写第二份采集、注入、窗口逻辑**：全部经 `server.desktopEnvironment`（`RemoteDesktopEnvironment`，可注入的闭包表）。
  缺的能力（单张截图、安全输入、验证框是否在屏、本机物理输入时刻）作为**新的闭包字段**加进去，`live` 接真实现，测试换假的。
- App 进程里镜像状态的那份 `RemoteHostServer`（`agent` 不为 nil 时）要能看到 `agentViewer`：经现有的状态镜像（`applyAgentState`）带过去，
  XPC 结构只加可选字段。

### 5.2 打开会话

「允许远程桌面」→ 屏幕录制（必需）、辅助功能（决定 `canControl`）→ 叫醒显示器 → 取目标（窗口模式先 `raiseWindow`）→
登记 `agentViewer` → 回 71。不建编码器、不推流、不改窗口大小、不开帘幕、不碰 `desktopViewer`。
注入器 `environment.makeInjector(display, false)`（全局通道：AI 的点击要落到最上面的窗口上，和人看到的一致）。
空闲 120 秒没请求自动关会话（发 74 `idle`），指示条随之消失。

### 5.3 截图

- `SCScreenshotManager.captureImage(contentFilter:configuration:)` 取一张：显示器用 `SCContentFilter(display:excludingWindows:)`，
  **不排除**指示条（截进去正好让 AI 知道 Mac 上有提示）；窗口用 `desktopIndependentWindow`。`showsCursor = shot.includesCursor`。
- 尺寸用共享纯函数 `RemoteComputerUseGeometry.imageSize`（§6.3）。编码在后台队列做（`CGImageDestination`），不占连接队列。
- 和正在跑的远程桌面视频流（`SCStream`）同时截没有问题，实施时在真机上确认一次不掉帧。

### 5.4 动作展开

新文件 `uTerm/Core/Remote/RemoteComputerUsePlanner.swift`（共享、纯函数、`nonisolated`）：
`RemoteComputerUseAction` → `[RemoteComputerUseStep]`，`Step` = `.input(RemoteDesktopInput)` / `.pause(millis)`。
被控端取注入锁（§3.3）后按序交给注入器的 `inject(_:)`——**和人的远程桌面同一条注入路**（`mouseEventNumber` 成组、
`RemoteInjectedEvent.userDataTag` 现成）。规则：

- `click`：`move` → `button(down, clickCount: n)` → `button(up, clickCount: n)`；双击 / 三击逐次递增 `clickCount`，中间 30 ms。
- `drag`：按下 → 沿路径插值（每 8 点一个 `move`，总时长默认 300 ms）→ 抬起。
- `scroll`：`.lines` 换像素（与 `RemoteDesktopEventMapper` 的换算对齐，实施时核对），不带阶段，拆成若干小步。
- `key` / `holdKey`：组合键解析器（共享纯函数，基于 `RemoteKeyMap`）→ 修饰键依次按下 → 主键按下 / 抬起 → 修饰键倒序抬起。
- `type`：拆成 ≤ 64 字符的块走 `.text`（Unicode 直接注入，绕开 Mac 的输入法），块间 10 ms；换行拆成 `return` 键。
- 每一步前查 §3.4 的拒绝条件与「人在不在」（§3.3 / §5.5）；中途停下时**补发未抬起的鼠标键与修饰键**，回 `completedSteps`。

### 5.5 本机物理输入

首选复用帘幕区分本机与注入事件的办法（读 `RemoteCurtain` / `RemoteInjectedEvent`）：listen-only 监听，`userData` 不是我们标记的
鼠标键盘事件就更新「人最后输入时刻」。若这条路需要远控进程没有的授权（「输入监控」），退到不要授权的办法：每一步前比对
`cursorLocation()` 与注入器最后放下的位置，偏差 > 4 点且两次检查之间变过即认定有人动了鼠标（只感知鼠标，实施记录里写明）。

## 6. 主控端实现

### 6.1 `RemoteMacClient`

照 `performConsoleRequest` 的等待者写法：

```swift
func openComputerUse(_ request: RemoteComputerUseOpenRequest) async throws -> RemoteComputerUseHandle
func performComputerUse(_ handle: RemoteComputerUseHandle, _ request: RemoteComputerUseRequest,
                        timeout: Duration) async throws -> (reply: RemoteComputerUseReply, image: Data?)
func closeComputerUse(_ handle: RemoteComputerUseHandle, reason: RemoteComputerUseClose.Reason)
```

发 70 前看对端能力。收到 74 时把句柄标为已关并通知授权层（`stoppedOnMac` → 结束那份授权）。超时：截图 15 秒、动作 `settle + 计划时长 + 10 秒`。

### 6.2 授权层与命令分发

- 新文件 `uTerm/Core/Control/ControlScreenGrants.swift`（mac-only，`@MainActor`）：授权表、等批复的请求合并、过期回收、
  调用方进程识别（pid → 祖先 → 名字 + 启动时间，纯函数部分单独可测，进程表读取做成注入的闭包）、给面板与指示条的可观察状态。
- 新文件 `uTerm/Features/Control/ControlScreenGrantPanel.swift`、`ControlScreenGrantIndicator.swift`（mac-only，视图层，放在现有
  控制相关视图旁边，位置按仓库现状定）。
- `ControlServer`：accept 后取 `LOCAL_PEERPID`，放进 `ControlRequestContext`（新增只读属性 `peerPID`）。
- `ControlMacSessions`：`ControlMacSession` 增加惰性的 computer use 句柄；同一台 Mac、同一目标连续调用复用，目标变了关旧开新；
  授权结束时关掉；`mac release` 立即关。只对 `role = mac`（我配对过的 Mac）开放，`role = controller` 回 `invalid_request`。
- 新 action（`ControlProtocol.Action`）：`mac-screen`、`mac-windows`、`mac-cursor`、`mac-act`。门禁只有一道：
  `ControlScreenGrants.authorize(mac:, caller:)`（有就过，没有就弹面板等）。`mac-act` 收 `ControlMacScreenAction`
  （与 CLI 同词汇、**坐标是截图像素**），在这里换成归一化后发。
- 截图回给 CLI：`ControlResponse.mac.screen = { width, height, format, base64, target, locked, humanActive }`；客户端写文件，
  JSON 输出只给路径（`--base64` 才带原文）。

### 6.3 坐标换算（两端同一份纯函数）

`RemoteComputerUseGeometry`（共享）：`imageSize(target:shot:)`（原生像素按 `maxLongEdge` / `maxPixels` 等比缩、取整）与
`normalized(pixel:imageSize:region:)` 及反向。主控端在 `ControlMacSession` 里记**这台 Mac、这个目标最近一次整屏截图的尺寸**，
动作里的像素坐标按它换算；没截过图时按默认 shot 的 `imageSize` 算（目标尺寸在 71 里给了）。`--norm` 直接收 0…1。
zoom（带 `region` 的截图）不改换算基准，和 Anthropic 工具的约定一致，技能文档写明。

## 7. `utermctl` 命令

都在 `mac` 组下，`--mac <名字|ID>` 指定目标（只有一台配对的 Mac 时可省）。`--window <id>` / `--display <id>` 指定目标，不写是主显示器。
`--agent <名字>` 或环境变量 `UTERM_AGENT_NAME` 给面板上的「自称」。

```
utermctl mac screen   [--out FILE] [--jpeg] [--max 1456] [--region X,Y,W,H] [--no-cursor]
utermctl mac windows
utermctl mac cursor
utermctl mac click    X Y [--right|--middle] [--double|--triple] [--mods cmd,shift] [--shot]
utermctl mac move     X Y
utermctl mac down|up  X Y [--right]
utermctl mac drag     X1 Y1 X2 Y2 [X3 Y3 ...] [--duration 300] [--shot]
utermctl mac scroll   X Y (--up|--down|--left|--right) [N] [--pixels] [--shot]
utermctl mac key      COMBO [--repeat N] [--hold MS] [--shot]
utermctl mac type     TEXT | --stdin [--shot]
utermctl mac focus    WINDOW_ID
utermctl mac wait     MS [--shot]
utermctl mac release  [--mac X]          # 现有命令，额外结束屏幕授权
```

- 等批复时在 stderr 打一行「等待你在 uTerm 里允许…」（不进 `--json` 的 stdout）。
- `--shot`：动作做完顺带截图（同 `mac screen` 的输出）。截图默认写 `$TMPDIR/uterm-screens/<mac>-<时间>.png`，打印路径与 `宽×高`。
- 坐标默认是最近一次截图的像素，`--norm` 改收 0…1。
- 文案进 `TRANSLATIONS`（五种语言），`make check-cli`；`--json` 字段名、错误码不翻译。

第二期 `utermctl mcp --mac <名字>`：stdio JSON-RPC，工具 `computer`（schema 照 Anthropic `computer_20250124` 的
action / coordinate / text / scroll_direction / scroll_amount / duration / region），内部调同一批请求，图片回成 image content。

## 8. 错误码（加进 `ControlErrorCode` 与技能文档）

`authorization_denied` · `authorization_timeout`（90 秒没人批）· `mac_too_old` · `desktop_disabled` · `screen_permission` ·
`no_control`（被控端没辅助功能）· `stopped_on_mac`（被控端有人点了停止；**AI 不要自动重试**，要告诉用户）·
`grant_stopped`（主控端有人点了停止；同上）· `consent_denied`（屏上有系统授权框，用户拒绝了这一个动作；**不要自动重试**，先问用户）·
`screen_locked` · `auth_prompt` · `secure_input` · `user_active`（等几秒可重试）·
`window_gone` · `invalid_key` · `capture_failed`。

## 9. 界面与文案（多语言）

- 没有设置项。新界面只有：主控端的授权面板（含「允许并观看」，§3.3.1）、主控端指示条、被控端指示条的 AI 文案与「正在观看」、
  屏幕窗口旁观时的「旁观中」标记与「接管」按钮。
- 新文案一次改齐 zh-Hans / en / zh-Hant / ja / ko：`make sync-strings` → `scripts/translations.py missing` → 翻 → `merge` →
  `make sync-strings` → `make check-translations`。远控进程用到的新文案**必须是字面量**（它有自己的字符串子集）。
- 技能文档 `skills/uterm/references/mac.md` 加「屏幕」一节：AI 循环写法（先 `screen` → 看图 → 动作带 `--shot`）、坐标基准、
  第一次调用会等用户在 uTerm 里点允许（别反复重试、别以为卡死）、哪些错误不能重试、被控 Mac 要开「允许远程桌面」与辅助功能。
  `SKILL.md` 的错误码表补新码。README 五份如有命令行能力表格，补一行。CHANGELOG 留给发版。

## 10. 测试（XCTest 为主，不靠点界面验证）

macOS（`uTermTests`）：
1. `RemoteComputerUseProtocolTests`：70–74 编解码往返；`computerUseReply` 二进制拼接与截断报错；对没声明能力的 Mac 不发 70。
2. `RemoteComputerUseGeometryTests`：图尺寸（长边、像素上限、竖屏、窗口、region）；像素 ↔ 归一化往返；zoom 不改基准。
3. `RemoteComputerUsePlannerTests`：各动作展开的 `RemoteDesktopInput` 序列（clickCount 递增、拖动插值、组合键顺序、`type` 分块与换行、
   非法组合键）；接真 `RemoteEventInjector`（`hidPost` 换记录器）核 `mouseEventNumber` 成组；中途中止时补发抬起。
4. `RemoteComputerUseSessionTests`（假 `RemoteDesktopEnvironment`）：远程桌面关着、屏幕录制、辅助功能、锁屏、验证框、安全输入、
   空闲关闭、`agentViewer` 登记与清除、**与人的远程桌面共存**（人开流不关 AI 会话、AI 会话不动 `desktopViewer`）、
   **人优先**（流上来了人的输入 → AI 动作回 `user_active`、计划中止并补发抬起）。
5. `ControlScreenGrantsTests`：无授权弹面板（面板换成可编程的假批复者）、允许 / 拒绝 / 超时、并发请求合并成一次、15 分钟过期
   （注入时钟）、调用方换了重新问、主控端停止 / 被控端停止 / release 结束授权、祖先进程识别（假进程表：claude → node → zsh → utermctl）。
6. 端到端：同进程真 `RemoteMacClient` ↔ 真 `RemoteHostServer`（照 `RemoteHostAgentTests` 夹具，环境用固定图的假截图与记录器注入器），
   跑 授权 → 截图 → 点击 → 顺带截图 → 被控端停止 一整轮。
7. `ControlServer`：`LOCAL_PEERPID` 取到的是对端进程（用例里自己连 socket，核对是本进程 pid）。
8. App 进程的状态镜像带上 `agentViewer`（`RemoteHostAgentTests` 补一条）。

命令行：`make check-cli`；有 Python 自测就补组合键与坐标参数解析。
全量：`make test-fast`，`make check-strings`，`make check-translations`。
真机（手动，最后做，按维护者规矩只用指定机器）：两台 Mac，正式签名装在 `/Applications`，局域网与中继各跑一轮，确认授权面板、
两头指示条与停止、与人的远程桌面同时用、锁屏与密码框拒绝。可加默认跳过的活体用例，开关 `TEST_RUNNER_UTERM_LIVE_CU_MAC=<Mac 名>`。

## 11. 分期与验收

- **P1（本次）**：§3–§10 全部，MCP 除外。验收：1–8 全绿；主控端用 Claude Code 只靠 `utermctl mac *` 完成「在被控 Mac 上打开 TextEdit、
  新建文档、输入一段中文并保存到桌面」，同时在主控端开着那台 Mac 的远程桌面窗口看着它做。
- **P2**：`utermctl mcp`；`mac ui`（被控端用辅助功能读前台 App 的元素树：角色 / 标题 / 值 / 归一化框，同受 §3 约束）。

## 12. 动手前必读

- `CLAUDE.md`：「被控端的远控进程 `uTermRemoteHost/`」（XPC 只加不改、闭包 `@Sendable`、加文件要进它的编译列表、权限归属）、
  「多语言」、「iOS / macOS 共享代码」（共享文件不裸用 AppKit、`nonisolated`、新文件 mac-only 要进 iOS 的 `membershipExceptions`）。
- `uTerm/Core/Remote/RemoteProtocol.swift`、`RemoteDesktopProtocol.swift`。
- `uTerm/Features/Remote/RemoteHostConnection.swift` 的 `startDesktop` / `stopDesktop`；`RemoteHostServer` 的 `claimDesktop` / `desktopViewer` /
  `applyAgentState`。
- `uTerm/Features/Remote/Desktop/`：`RemoteDesktopEnvironment`、`RemoteEventInjector`、`RemoteDesktopStreamer`（`onFirstInput`）、
  `RemoteDesktopIndicator`、`RemoteCurtain`、`RemoteAuthPrompt`、`RemoteDesktopWindows`。
- `uTerm/Features/Remote/RemotePairingPanel.swift`、`RemoteDeviceGroupPrompt.swift`（浮动面板的做法）。
- `uTerm/Core/Remote/RemoteMacClient.swift` 的 `performConsoleRequest` / `performFile`。
- `uTerm/Core/Control/`：`ControlServer`、`ControlRequestContext`、`ControlProtocol`、`ControlHandler+Mac`、`ControlMacSessions`。
- `scripts/utermctl` 的 `mac` 组与 `TRANSLATIONS`；`skills/uterm/references/mac.md`；`docs/cli-and-skills.md` 的「配对过的 Mac」。

## 13. 已知的坑

- 新消息编号、能力名先 grep 查重；协议与 XPC 只加不改。
- 远控进程不读钥匙串、不读 App 的 `UserDefaults`；授权在主控端，被控端不需要新设置。
- 辅助功能授权按远控进程自己的身份判：`canControl` 只经环境的 `canPostEvents` / `RemoteHostPermissionSource` 查。
- 等批复期间别饿死 `ControlServer` 的静默预算（120 秒）：等待循环里 `IOActivity.touch()`。
- 授权面板只能由人点：别给命令行加任何能代替点击的参数或动作。
- 标识类整数（pid、窗口 id）插进 `String(localized:)` 用 `String(x)`。
- 测试里别真往这台机器注入事件：注入器一律用记录器的 `hidPost`；面板用假批复者，别弹真窗口。
- `xcodebuild` 用隔离的 `-derivedDataPath`（维护者常开着 Xcode）；zsh 里 `-only-testing` 用数组，核对实际跑了几个用例。
