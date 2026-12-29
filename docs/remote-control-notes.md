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
  - **「控制」授权（PostEvent：键鼠、解锁、帘幕）按远控进程自身身份判定**，需在系统设置单独授权「uTerm 远程控制」。权限查询与申请一律走 `RemoteHostPermissionSource`，禁止在 App 进程拿 `CGPreflightPostEventAccess` 当被控端状态；远控没开、远控进程没起来时**不申请**（以 uTerm 的身份申请等于让用户授权两遍）。
  - **「控制」授权随系统版本变**（`SystemControlPermission`）：26 及更早叫「辅助功能」，27.0–27.2 叫「设备控制和数据访问」，申请时系统弹框；27.3 起叫「系统与 App 保护覆盖」，申请**不弹框**（只登记进「添加」菜单的「最近请求」），要用户点「添加」并选「覆盖系统保护」，且能只授权部分 App（这时 `AXIsProcessTrusted` 也是 true，注入无效）。界面上的名称一律取 `SystemControlPermission.name`。各接口的实测结果与官方依据见 [macos-permission-api.md](macos-permission-api.md)。
  - **授权后不用重启 uTerm**（27.3.1 真机、15.7.7、26.6.2、27.2、27.3 虚拟机里真 uTerm 走完整引导，2026-12-25）：两个 `CGPreflight…` 在跑着的进程里一直是旧值，换一个新的远控进程就读得到（外层 App 不用动，屏幕录制照样归在 uTerm 名下）；SCK 在跑着的进程里马上能用，注入在 27.3.1 上也是。27.2 是在系统设置里真的打开开关（SIP 开着）：切回 uTerm 约 1 秒后两项都变「已允许」，录屏在系统问「退出并重新打开」时选了「以后」也一样。其余虚拟机里的授权是关了 SIP 直接改 TCC.db 给的，所以「跑着的进程里注入是否立即生效」在 15 / 26 上没有结论；27.0、27.1 没测。控制授权 27.3 起查 `AXIsProcessTrustedWithOptions` + `kAXTrustedCheckTargetAllApplications`（靠系统的变更通知换新值，切回 uTerm 时仍是旧值就也换一次远控进程）；屏幕录制与更早系统的控制授权靠 `RemoteHostAgentBridge.restartForPermissions` 换一个新的远控进程重读，有设备连着时不重启。新进程仍读不到才在授权引导里给「重新启动」。
  - 授权引导窗口（`Features/PermissionGuide`）是申请授权的唯一入口，设置页的「去授权」只负责打开它；设置页里的同名开关保留，两边读写同一份设置。
  - 沙盒内无法直读用户文件，远程文件与命令委托给内嵌的 `uTermShellAgent.xpc`。
- **系统设置显示名与图标**：`uTermRemoteHost/Info.plist` 中未本地化 `CFBundleDisplayName` 必须等于 `uTermRemoteHost`，否则系统忽略 `*.lproj/InfoPlist.strings`。图标由 `scripts/render-helper-icon.swift` 生成。本机终端 `Helpers/uterm-holder.app` 同理（资源在 `Config/uterm-holder/`，不可放 `uTermHolder/` 共享源码目录）。开发机如出现旧名/白图标，用 `lsregister -dump` 查 DerivedData 副本并 `lsregister -u`。
- **不启用远控进程的场景**（退回 App 进程内服务）：测试宿主、未装在 `/Applications` 或 `~/Applications` 的构建、用户在登录项关掉它、`DefaultsKey.remoteHostAgentDisabled`。
- **宽限期与版本切换**：App 崩溃宽限 120s、Sparkle 更新宽限 300s（⌘Q 立即退出）；**回来的 App build 号不同时旧进程立即退出**（换包后过不了 `-67065` 验签，tccd 也不认录屏授权）。握手 10s 超时（`RemoteHostAgent.helloTimeout`），连续失败自动注销重注册。
- **进程身份与构建约束**：bundle id 前缀统一取自 `UTERM_BUNDLE_ID`（代码走 `AppIdentity` / `uTermHolder/CodeSigningTeam.swift`，iOS 用 `Bundle.main.bundleIdentifier`）；钥匙串服务名、日志 subsystem、队列名、UTType **不随前缀变**。新增被控端引用文件需同步加入 `project.pbxproj` 中 `uTermRemoteHost` 的 `membershipExceptions`（包含列表）；远控进程**不可链接包内动态库**（`verify-distribution-signing` 守门）；`Config/com.uozi.uTerm.RemoteHost.plist` 变更会触发注销重注册，尽量少改。

### 测试与发布验证
- 单元测试：`RemoteHostAgentTests`（匿名 XPC + 真 `RemoteMacClient`）。
- 实测脚本：`scripts/remote-host-live-test.sh`（登记临时 launchd 任务跑 `RemoteHostAgentLiveTests`，验沙盒、mach 通信、双端验签、内嵌文件服务与 App 重启续接）。
- 公证包手工清单：SMAppService 注册、辅助功能/录屏 TCC 归属、Sparkle 换包断连恢复、真机端到端远控。

### 开屏提速：提前做的事与计时

2026-12-28 实测（iPhone Duo 经中继看 M5 Pro，只算 Mac 这头）：远控进程刚起来后的第一次开屏，收到请求到第一帧发出约 2.0 秒；
25 秒后再开约 0.26 秒。差的这些里，能提前做的有两样：

- **热编码器**（`RemoteVideoEncoder.prewarm`）：每个进程第一次建低延迟会话要 180–370 ms、查能力 70–100 ms，之后各约 1 ms，
  换尺寸、闲 25 秒不会重新变慢。服务启动时远程桌面开着就热一次；那时还没开的，等有设备连上来再补。每个进程一次。
- **预建虚拟屏要用的画面存在本机**（`RemoteDesktopViewerMemory`，`DefaultsKey.remoteDesktopViewerSizes`）：原先只在内存里，进程一重启
  （更新、重启 Mac）第一次开屏就没得预建，白等约 0.5 秒。文字缩放和刷新率要一起记、预建之前先设好，否则建出来的屏模式不对，
  开流时还得再换。只写配对过的设备，最多 8 台，撤销配对就删。安静连接（`quiet`）照旧不预建。

2026-12-29 在没接显示器、锁着屏的 Mac Studio（M3 Ultra）上，iPhone Duo 直连、远控进程刚重启后各开一次（只算 Mac 这头）：

| | 准备显示器 | 解锁 | 建好推流器 → 第一帧发出 | 合计 |
|---|---|---|---|---|
| 没记过画面，现建虚拟屏 | 359 ms | 443 ms | 228 ms | 1.03 s |
| 记着画面，连上时已预建（135 ms） | 6 ms | 688 ms | 127 ms | 0.82 s |

看日志（`category: remote`，都是 notice 级、会落盘），数字都是「距开始多少毫秒」，不是单步用时：

- `远程桌面开流计时：` 授权、准备显示器、显示器就绪；
- `远程桌面开流计时（续）：` 锁屏检查 → 窗口就绪（只看一个窗口时）→ 色度能力 → 数据报通道 → RDMA 协商 → 注入器 → 编码能力 → 推流器。
  锁着屏时「锁屏检查」里含挂幕帘和免密解锁，要 0.4–0.7 秒，是现在冷开里最大的一段；
  上面那次冷开，「显示器就绪」到「推流器」之间没有打点的约 820 ms 多半也是它；
- `等刚发出的锁屏生效`：换显示器、换窗口时才有。主控端先停旧流再开新流，停流会锁屏，而锁屏约 0.1 秒后才生效；
  新流几毫秒就到，不等的话会看到「没锁」、跳过免密解锁，接着锁屏生效，人就被要求输密码（2026-12-29 实测）。
  `waitForPendingSelfLock` 等锁上再判断，最多 2 秒；只是等，不取消也不推迟锁屏。
  窗口模式换窗口撞上它时是另一个样子：锁着屏调不动窗口，窗口停在原来的大小、手机上留大黑边
  （同日日志：要 1303×961，实际 2304×1200，锁屏在开流后 228 ms 生效）；
- `第一帧已发出（…）`：从建好推流器算起的编码器、采集启动、首张画面、开始推流，末尾另有这一帧的编码用时；
- `预热硬件编码器`、`预备显示器`：两样提前做的事各用了多久。

### 手机上的屏幕圆角与 Mac 菜单栏

手机上「适配屏幕」贴边铺满，不留窄边（2026-11-15 user 定）。画面的角落进屏幕圆角时按顺序有三层处理，都在
`RemoteDesktopViewport`（`uTerm/Core/Remote/RemoteDesktopFlow.swift`、`RemoteDesktopCornerFit.swift`）：

1. 上下或左右有黑边：画面往黑边里挪，角躲到圆弧外（`RemoteDesktopCornerFit.origin`）。真显示器大多走这条。
2. 没有黑边可挪：**菜单栏那一条单独横向收窄**（`RemoteDesktopMenuBarFit`），苹果菜单和时钟一直看得全。只在上面两个角
   真的切到菜单栏时才收，典型是没接显示器的 Mac（虚拟屏按手机比例建）、手机横握看整块屏幕。Duo 约窄 5%，普通 iPhone
   约 8%。菜单栏以下的画面不动。
3. 其余的角由屏幕切掉，靠 Mac 端让窗口让开（见下）。原先指针走到角上时画面会朝对角缩一点、空出的缝用画面边缘补满，
   2026-12-25 user 定去掉：画面不再因为指针动来动去。要看清角上的东西就放大。

菜单栏多高由 Mac 报：`desktopScreenState.menuBarHeight`（可选字段，点），从系统窗口表里认 WindowServer 那条层级 24 的窗口，
每半秒看一次。只看一个窗口、锁屏、App 全屏时不带；老 Mac 不发，手机照原样画。自动隐藏的菜单栏滑出来、收走时最多晚半秒跟上。

手机上收窄的那一条由 `RemoteDesktopMenuBarStage` 画：三个显示层放同一张整块画面（中间压窄，两端把画面最边上 4 点拉开补满），
盖在底图上，下沿四分之一淡出——菜单栏是透明的，压窄后里面的壁纸和下面错开，硬切有一条明显的缝。放大后 0.25 秒内恢复
原样。画出来的位置和 Mac 上的位置互换只走 `displayedPoint(of:)` / `source(at:)`（光标、悬停、触摸落点共用），别再直接按
画面的框换算。展开的菜单仍在 Mac 上原来的位置，比画出来的图标偏外十几到三十几点。

**窗口也让开圆角**（2026-12-25 user 定，照 Porthole 的做法）：手机在画面贴满时把四个角各被切掉多大（那块屏的点）经
`desktopCorners`（97 号，只发给声明了 `desktop-window-corners` 的 Mac）报过来，Mac 端 `RemoteWindowCornerKeeper` 每半秒看一眼
那块屏上的窗口，落在圆角里的让开，没人看 3 秒后放回原处。规则在 `RemoteDesktopWindowCornerRoom`（纯函数）：

- 能挪就只挪、大小不变；铺满屏幕、占满半边的挪不开，缩到刚好让开（Duo 约十几点）。
- 不动的：连菜单栏都盖住的全屏窗口、人自己拖出屏幕一截的、正单独看着的窗口（那条流管大小）。只能看不能控制的设备不触发。
- 鼠标左键按着时不动，不和拖窗口的手抢；新开的窗口停稳了才让。挪不动的 App 同一个位置只试一次。
- 结束时窗口还在我们放的位置才放回去：人自己挪过的留在新位置。锁着屏改不动，走 `restoreWindowLater`，解锁后再放。
- 手机竖过来、角躲进黑边时不撤回，免得来回转手机窗口跟着跳；看完才放回去。
- 只管屏幕圆角，不管灵动岛 / 摄像头压住的地方。

看样子：`RemoteDesktopMenuBarProbe`（`TEST_RUNNER_UTERM_MENUBAR_HOLD=20`，横屏停住供截图）。

### 窗口模式让开屏幕圆角（2026-12-28 user 定）

只看一个窗口时没有菜单栏可收、也没有别的窗口要挪，办法是窗口本身短一截：竖握收上下、左右照旧铺满；横握收左右，
上下也各让 14 点（先定的是只收长边，Duo 上看过之后 user：「上下也得补」）。规则在
`RemoteDesktopWindowRoom`（纯函数，`uTerm/Core/Remote/RemoteDesktopWindowRoom.swift`），边距由 `ScreenCornerInsetsReader` 量。

- **让多少**：每头取「让开圆角」和「让开摄像头开孔」里大的那个。圆角按屏幕半径减去窗口自己的圆角算（半径 62 让 49 点，Duo 内屏
  55 让 41 点）；开孔读系统的遮挡保留区（iOS 27.1 起），更早的系统按安全区猜，横握时不知道岛在哪头，两头都让。
  直角屏、iPad 的小圆角切不到窗口里的东西，不让。
- **岛上有活动时不跟着变**：系统报的区域会变大，跟着变就得一次次请 Mac 重调窗口，所以封顶（`islandLimit`、`holeLimit`）。
- **窗口大小**：请 Mac 按去掉两头之后的大小调（`RemoteDesktopScreen.windowRoom`），不缩放画面，「最清晰」仍是一比一。
- **空出来的地方垫一层毛玻璃，不留黑**（2026-12-29 user 定）：先前是把画面最边上 4 点直接拉开，底边正好压在文字上时字会拉成长条
  （user：「文字都变形了」）。现在取窗口边上 3–20 点深的底色，沿着边揉匀。规则在 `RemoteDesktopWindowEdgeFill`（纯函数），
  画在 `RemoteDesktopWindowEdgeGlass`（Metal，不依赖视图）：
  - 每一处取离它最近的窗口边上那一点，角上绕着圆弧走。窗口圆角外面在采集的画面里是黑的，这样取不到，角上也没有接缝。
  - 画面本身不动，只收掉最外 2 点描边、切成 28 点圆角（窗口圆角最大 26 点），盖在玻璃上面。
  - 不用 `UIVisualEffectView`：它自带底色，和窗口接不上，也要逐帧重新采样整屏。
  - 只算一张屏幕上 4 点一格的小图，像素格式和色彩标记照搬原画面，不转换颜色；GPU 上异步算，送画面的队列不等它，来不及就只算
    最新的一张。先前要把整块画面同时送进最多 8 个显示层，现在只多一个很小的。
  - 取的是底色，不是平均色：直接取平均，文字一行行滚过底边时补边会一明一暗。文字、图标占得少、离平均色远，按远近压低，只留
    两成的影子（`trace`）。权重是连续的，深浅两块交界滚过时渐变，不会跳。
- 窗口调不到那么大（Mac 的屏幕放不下、App 按步长改大小）时多空出来的也一起补；比该让的多出 60 点以上才不补，照旧居中留黑。
- 弹出键盘时底边是键盘条，不用让；光标往上顶时窗口上沿能拖到圆角和灵动岛下面。放大后拖到长边两头，同样能多拖出这么多。

看样子：`RemoteDesktopWindowRoomProbe`（`TEST_RUNNER_UTERM_WINDOWROOM_HOLD=8`，竖握、两种横握各停住供截图，每种握法看编辑器、
浅色和深色网页、弹着键盘四种；`TEST_RUNNER_UTERM_WINDOWROOM_SHOTS=<目录>` 供脚本自动截）。

### 连着快速切换（2026-12-29）

换窗口、换显示器都是停旧流、开新流。手机上点得比 Mac 开得快时，前一次开流还没回话，后一次已经开始：

- **不要的开流当场取消**（`RemoteDesktopSession.openRequest`）。同一个目标的后一次请求会顶掉前一次，被顶掉的 Mac 不回话；以前主控端一直等着，
  满 15 秒（`desktopReplyTimeout`）当成连接假死，把正在看的整条连接断开重连。取消之后 Mac 才回「开好了」的，由 `RemoteMacClient` 请它停掉。
- **过时的那次醒来后什么都别碰**：接收端、数据报通道、开屏时间线、`state` 都已经归新的那次。以前它收尾时会解绑接收端，新画面就一直黑着。
- **被顶掉的请求 Mac 仍然不回话，这是有意的**：3.3.0 及更早的主控端一收到这样的回话就会解绑正在放的画面，变成一直黑屏，比断开重连更糟。

用例在 `RemoteRapidSwitchTests`：假 Mac 按真机的脾气设了延时，另有固定种子的随机乱点（`TEST_RUNNER_UTERM_SWITCH_SEEDS=1-66` 多跑几组，可以分段同时跑）。

### 窗口模式：窗口在后面也照样用

输入直接投给窗口所在的进程（`RemoteWindowInputTarget`），不动 Mac 的指针、不切前台。光有这一层不够：窗口被整个盖住、
或者人切到了别的桌面时，macOS 让它的 App 停止绘制，手机上画面停住，点了像没反应（2026-12-28 日志：ChatGPT 一退到后面，
采集从 48 fps 掉到 0，回到前台才恢复；其间没有一次前台切换是窗口模式引起的）。

- **看的时候放到虚拟屏上**（2026-12-28 user 定）：`RemoteWindowStage.fit(alwaysStages:)`。虚拟屏有自己的桌面，上面没有别的窗口。
  看完放回原处；那时人已经切到别的桌面的，会落在当前桌面（系统不让别的程序把窗口挪回指定的桌面）。
  它原来是 Mac 前那个人正用着的窗口时，把键盘让给屏幕上看得见的下一扇。
- **不搬的**：没开「独立键鼠」、没要大小（手机关了适应屏幕、Mac 上的独立窗口）、同时还看着别的窗口（同一块屏上会互相盖住）、
  系统全屏的窗口、锁着屏（解锁后补搬）、没接显示器的 Mac（本来就在虚拟屏上）。
- **停在别的桌面上的窗口**：App 报的窗口列表里没有它，先从主窗口 / 焦点窗口属性里找（只认编号完全对得上的）。还拿不到就先出画面，
  每秒看一眼，人切到那个桌面后马上搬、马上调大小。挪了却没显示在虚拟屏上的放回原处，等它回到眼前再试。
- **大小总要对得上**：调完 1 秒后核对（`keepWindowFitted`），不对就补，同一个大小最多 3 次；调到 App 最小尺寸的不算不对。
  同一个窗口的调大小和放回排成一队（`RemoteWindowMoveQueue`）；旧连接收尾时窗口正被新连接看着，就把原来的位置交过去，不放回。
- **打字只进看的窗口**：同一个 App 开着几扇时，停了半秒再打字先问 App 键盘在哪扇上，不在就拿回来；在它自己的 sheet、弹出面板上不动。

### 手机上的浮动控件、触摸屏模式与手势

- **没有常驻的顶栏和底栏**（2026-12-25 user 定）：画布横竖握都占满整块屏幕。`RemoteDesktopFloatingControls` 是一个能拖到两侧、
  几秒不动就变淡的小胶囊（键盘、「…」，目标是手机时多一个「快捷操作」）；点「…」它就地往上长成一竖列图标
  （关闭、窗口模式、触摸屏模式、声音、适配屏幕、更多、键盘、收起；用不上的不出现，「适配屏幕」只在放大着时有），没有另外的工具卡（同日 user 定）。底边不动，收起键就在「…」原来的位置；
  横握时让开侧边的灵动岛，始终只有一列（同日 user 定）：高度不够（横握又弹着键盘）先把图标排紧（最矮 33pt），
  再不够上半截滚动、键盘和收起键固定在底部。不常用的收在「更多」菜单里，菜单抬头写连的是哪台、什么状态。
- 窗口模式的列表（`RemoteWindowPickerList`，Mac 面板和远程桌面里两处共用）：搜索框一直在，不看窗口多少、读没读出来（2026-12-26 user 定）。
  打了字先列窗口，再列没有窗口的 App（注明「运行中」「未运行」），点一个就在那台 Mac 上打开、只看它的窗口；规则和 Mac 的窗口墙同一份
  （`RemoteWindowWallContent`）。Mac 太旧、或只能看不能控制时不要 App 列表，只搜窗口。
- 性能读数简单、完整两种都用 `RemoteDesktopHUD` 浮在画面上，和 Mac 同一份。
- 键盘条（`RemoteDesktopKeyBar`，`MKeyBar` 的 `floating` 样式）浮在键盘上沿，键盘和面板都收了就自己撤掉。画布一直画到键盘上沿，
  被它盖住的高度经 `coveredBottom` 告诉画布：排版、跟指针按没盖住的那块算，画面不缩（2026-11-30 user 定）。
- 胶囊只躲摄像头开孔本身（系统报的遮挡区，`RemoteDesktopTopInsets.cutouts`），不按整条侧边安全区让：Duo 外屏那条 84pt 宽，摄像头只占一小块。占着屏幕角的遮挡区是状态栏，不算；
  只贴一条边的是普通 iPhone 横握时的灵动岛，要算，深度封顶 48pt。
  会碰上时先贴着边上下挪、把图标排紧，上下都放不下整列才往里让。各设备、横竖握、左右两侧的实际位置用 `RemoteDesktopFloatingControlsProbe` 核对。
  收着和展开停在同一条竖线上，展开时横向不动（2026-12-26 user）。
- 弹着键盘、平时那一块放不下整列（或只能往里让）时，再用上状态栏那一条（2026-12-29 user：「应该用上状态栏的区域」，
  `RemoteDesktopFloatingControls.Spare`）：往上到屏幕圆角为止；键盘条没铺到的那一侧（Duo 外屏摄像头那条）往下到键盘条底边。
  先贴着边，不行才往里让。这样仍放不下才滚动，高度取整数格、滚动也停在整格上。键盘收着时位置不变。
- 触摸屏模式看整个屏幕时也能开，和窗口模式各记一个开关（`remoteDesktopTouchMode` / `remoteDesktopWindowTouchMode`）。
  放大后双指拖动平移画面，**只在触摸屏模式这样**：那里单指已经管滚动。触控板模式放大后双指照旧滚动（2026-11-04 user 定）。
- 快捷手势：三指点按开关键盘；三指左右 / 上 / 下扫 = 切换桌面 / 调度中心 / 当前 App 的窗口；四指左右 / 上 / 下扫 = 上一个 App
  （⌘Tab）/ 聚焦搜索（⌘空格）/ 显示桌面（F11）。这些系统操作只能靠按快捷键触发，按的是那台 Mac 上**实际绑着的**
  那个：Mac 从 WindowServer 读出来（`RemoteSystemHotKeys`）随 `desktopScreenState.shortcuts` 报上来，半秒内跟上改动；老 Mac 不报就用默认键
  （2026-12-26：user 的 Mac 上 ⌘空格是切输入法，聚焦搜索一直打不开）。别再在主控端写死键位。⌘Tab 要连 ⌘ 自己的按下、抬起
  一起发，否则 App 切换器会停在屏幕上。只看一个窗口时没有四指手势；iPad 的四指手势归系统。菜单里「手势…」有一页说明。

- **快捷面板**（像游戏里的操作提示）：按住浮动胶囊 0.35 秒呼出（`RemoteDesktopHoldGesture`）。手指不离开屏幕，滑到哪项哪项亮，抬手执行；
  选过又滑回原处是取消；没滑就松手则留着点选。每一项下面标同一件事的快捷手势。排布与选择在 `RemoteQuickPanelLayout`（纯函数）。
  - 只留这一种呼出方式（2026-12-26 user 定）。试过双指往内（两个拇指往中间推、一只手捏），容易误触也不好认，去掉了，别再加回来。
  - 胶囊上的长按必须让按钮、拖动等它判定失败（代理的 `shouldBeRequiredToFailBy`），否则它们先抢到触摸，按多久都呼不出来。
  - 手动验：`RemoteDesktopGlassProbe/testHoldForQuickPanel` 停屏，用模拟器的合成触摸按住再滑。
- 手势引导（`RemoteDesktopGestureIntro`）：第一次能操作一台 Mac 时放一遍，触控板、触摸屏两种操作方式各记一次看过没有；看过其中一种，
  另一种只讲不一样的两步；「快捷面板」是后加的一步，单独记，看过老引导的只补这一步。锁屏、验证框、弹着键盘时不放；从「手势…」那一页可以再看。测试里挂 `RemoteDesktopScreen` 要传 `gestureIntro: false`。
- 浮在画面上的控件（胶囊、快捷操作面板、键盘条、引导卡片）的底统一用 `mRemoteGlass`：液态玻璃里垫一层黑，画面是白窗口时图标才看得清；
  iOS 26 以下退回磨砂材质。玻璃和视频层进程内截不到，看样子用 `RemoteDesktopGlassProbe` 停屏、在外面截。
- 触摸屏模式按住 0.45 秒先悬停，这一刻就按长按那一档震一下（`signalHold`），移动后按下左键不再震第二下。
- **原生触摸**（看整个屏幕的触摸屏模式一律用它，没有开关，2026-12-27 user 定）：手指原样送进 Mac，由系统当触摸屏处理。用不了时照旧模拟鼠标。
  - macOS 只收自家「屏幕共享」送来的触摸（27.3 起，RFB 消息 `0x26`）。被控端在本机登录自己的屏幕共享（`RemoteScreenSharingTouch`，
    127.0.0.1:5900，登录方式 30），只借它送触摸，不要画面、不送键鼠。2026-12-26 用独立测试窗口实测（macOS 27.3.1）：按住关闭按钮时
    系统弹出放大的红绿灯窗口（`NSStopLightControlWindow`），滑动带惯性，App 收到的是直接触摸。CoreHID 虚拟触摸屏那条路要向 Apple
    申请权限，而且红绿灯不会放大，没走。
  - 登录要那台 Mac 的登录密码：手机用远程解锁存的那一份（面容 ID 取出），随请求送一次，Mac 不存、不进日志。通道按主控端留 10 分钟
    （`RemoteNativeTouchHost`），转屏、重连不用再输；连着错 5 次就不再试。
  - 协议 98–100，两端都声明 `desktop-native-touch` 才发。能不能用要问：系统太旧、没开屏幕共享各有各的结果。
  - **Mac 的指针动过之后 2 秒内，系统会悄悄丢掉触摸**（不报错）；刚登录的几秒也是。所以打开之后手指一律送触摸，
    不发指针移动。刚打开的头 2 秒点按可能丢，按住和拖动靠重发自己接上。原先这 2.3 秒里退回模拟鼠标，可每一下模拟鼠标又把时间重新算起，
    隔一两秒试一次就永远换不过来（2026-12-26 真机：登录成功了，Mac 收到的仍全是鼠标）。
  - 刚连上要登录、等系统就绪，约 5 秒才能用，期间按下的算模拟鼠标。好了的那一刻手指还按着没动就直接接过来（`adoptHeldTouches`），
    不用松手重按；开始和好了各提示一次（2026-12-27 真机：按住跨过这一刻没反应，以为要手动切换）。
  - 头一根手指落下后先等 50 毫秒（走出 8pt 就不等），凑到三根就整组归 uTerm 的手势，免得 Mac 先收到一次双指点按。双指张合归 Mac，
    不再缩放手机上的画面。
  - 被控端按 60 Hz 重发按着的手指；按下至少留 40 毫秒才放行抬起（网络会把两者挤到一起，系统当没点过）；2 秒没收到就全部抬起。
  - 锁屏时退回模拟鼠标；帘幕只有真的盖着正在看的那块屏时才退回（`curtainCovers`，触摸能不能穿过黑窗口没验证过）。没接显示器的 Mac
    没有黑窗口，开着帘幕照常用：触摸不产生鼠标事件，不经过帘幕的本机输入拦截，不会锁屏（2026-12-27 在 Mac Studio 上用只读的事件监听看过，开着帘幕按住红绿灯会放大）。
    老 Mac 不报 `curtainCovers`，按盖着算。
  - 每次连上自动打开（判定在 `RemoteNativeTouchStep`，记忆在 `RemoteNativeTouchMemory`），同一件事不反复打扰：手机里没存密码就问一次，
    关掉密码框后这台 Mac 不再主动要，存了新的解锁密码再恢复；没开「屏幕共享」每台 Mac 只说一次；系统太旧不说。没取到密码、登录失败时
    这次打开画面不再试，重新切到触摸屏模式会再试。远程解锁刚用过的密码直接接着用（内存里最多留 15 秒），不要第二次面容 ID。
  - 帘幕盖着屏时每次打开画面提示一次，不弹框、也不替用户关帘幕；关掉之后自己接上。
  - 之前是一个图标加一次询问，去掉了，别再加回来。

### 拖窗口过边缘与桌面空间

- 真指针按着窗口顶在屏幕边上不动会触发系统边缘热区：实测苹果阈值为 Dock 换桌面 `0.75 s` / 距边 `1 pt` / `20 pt` 顶角 / `10×10 pt` 防抖盒、Stage Manager `16 pt` @ `150 ms`、WindowManager `20 pt` 软热区 @ `200 ms` 与 `60 pt` 快速甩窗分屏区 @ `50 ms` 速度窗。所以虚拟指针一到对端，真指针就退到离边 64 点（`dragHoldClearance`）的地方停住（`holdPointerOffEdge`）；对端的鼠标在拖时，注入的位置也夹在这条线以内（`injector.confine`）。
- 远控进程在后台，`CGAssociateMouseAndMouseCursorPosition(0)` 停不住指针（2026-12-23 录屏：挪开后又被推回边上，还弹出贴边分屏）；且 `CGWarpMouseCursorPosition` 不会补发 `leftMouseDragged`，导致 2026-12-24 实测中 `WindowManager` 的活动拖拽会话仍冻结在跨缝前边缘帧上，200 ms 后弹出贴边分屏预览、松手即触发 `Add Tiled Window (hotzoneDrag)`。现已双管齐下：① 过边后先用 `RemoteScreenBridgeEventTap(scope: .leftDrag(heldAt:))` 截住后续 `leftMouseDragged`（当隐藏硬件光标漂移 ≥ 12 pt 时自动重钉回 `heldAt` 以防再踩入 Dock 1 pt 热边，松手 `leftMouseUp` 放行前把位置钉死在 `heldAt` 且位移清零）；② `warpPointer(held)` 后立即补发两步带 `screenBridgeDragRetreatTag` 与同组 `mouseEventNumber` 的内缩 `leftMouseDragged` 回撤帧（穿透 `.leftDrag` tap 且被自身 `dragMonitors` 忽略），让 `WindowServer` / `WindowManager` 当场退出 20 pt / 60 pt 分屏热区并取消 0.75 s 换桌面驻留计时器。
- `CGWarpMouseCursorPosition` 那条路会顺带恢复「指针跟着鼠标」，要先挪、再停。
- 空手跨屏在接缝两端保留 `20 pt` 顶角死区（`seamCornerGuard`，拖文件跨屏不设死区），并经 `MagicEdgeGate` 控制切屏节奏（`100 ms` 防抖 / `1000 ms` 驻留超时 / 贴边回弹助推）。
- 跨屏隐藏光标期间配合 `SLSSetDockCursorOverride` 防止前台切换时系统把指针放出来；指针定位走零抑制 warp，不压制紧随其后的本地硬件输入。
- 键鼠中继出口启用 `2 s` 空闲心跳看门狗（`defaultKeepaliveInterval`），用户不动鼠标时也能在断连或对端卡死后自动归还本机输入；同时支持 `⌃⌥⌘Esc` / `⌃⌥⌘Delete` 双紧急中断立即放开接管。
- 停在别的桌面上的窗口不在 `kAXWindows` 里。按编号找不到就是没有，不能退回按位置大小猜：同一个 App 常有几扇一样大的，会动错窗口。挪动它时缓存的元素仍然有效。
- 系统不许别的程序把窗口挪到另一个桌面（27.3 上 `CGSMoveWindowsToManagedSpace`、`CGSAddWindowsToSpaces`、`SLSSetWindowListWorkspace` 都不生效），归还时只能切到它所在的桌面（`switchDesktop`）。

### 跨屏时的触控板 / Magic Mouse 手势（`screen-bridge-gestures-v1`）

- 切换桌面、调度中心、智能缩放、捏合、旋转不是滚轮事件，是 `CGEventType` 29 / 30 等未公开类型。拦截的掩码里漏了它们，指针在对端、动的却是本机（2026-12-23 用户实测）。
- 必须**整条原样**转发（`CGEvent.data`）：事件里带着一段 IOHID 数据，系统只认带着它的。只用公开字段拼出来的，投递后程序坞没有反应。
- `CGEvent(withDataAllocator:data:)` 遇到坏数据会直接崩，而它跑在远控进程里。对端来的数据先过 `RemoteScreenBridgeGesture.isWellFormed` 逐段核对长度；核对过的打乱数据跑了约 55 万份，没有一次崩溃。
- 接管时本机正做到一半的手势留给本机做完；收场时对端做到一半的补一条「取消」，否则会停在两个桌面之间。
- 旧版本不认得手势，收到也不回话，会被当成断线：对没声明这项能力的不发，本机照样不动。
- 手势动作以拿着鼠标的那台 Mac 的系统设置为准（驱动在那边就认好了）。

### 拖着文件推过屏幕边缘（`screen-bridge-files-v1`）

系统的拖放会话出不了一台 Mac，所以是「在这边接下来、到那边另起一次」：

1. **认出是文件**：按下左键时记下 `NSPasteboard(name: .drag).changeCount`，顶到接缝时变了、且类型里有文件或图才算；拖窗口和框选都不动拖放剪贴板。已确认在动的窗口（`activeDrag.confirmedMove`）不走这条路。
2. **接下来**：对端答应后，被控端在指针底下放一块透明面板（`RemoteScreenBridgeDropCatcher`）。**系统报了 `draggingEntered` 才能装 tap、补松手**，否则东西会掉在屏幕边上随便什么地方。
3. **接着拖**：对端由 uTerm 主程序起拖放（`RemoteBridgeFileDrop`）：到来源的连接、按令牌取内容都在主程序里，远控进程没有。赶在 300 ms 内取完的给真的文件，否则给「放下时才取」的。
4. **收场**：推回、断线、锁屏、本机有人动键鼠时先让拖放来源不许放下、再按 Esc、最后才松左键（`injector.end(cancelsDrag:)`）；顺序反了就是在指针停着的地方放下。
5. 反方向（对端的键鼠拖着本机的文件推回它自己的屏幕）走 `.fileReturnStart / Ready / Go / Stop`，收回键鼠前要核对键鼠确实借给了那台、左键还按着。

## 2. 被控 Mac 系统验证框（Touch ID / 密码）

指纹无法跨设备转发，走系统框的「使用密码…」退路并复用主控端解锁密码（协议能力 `desktop-auth-prompt`，消息 60 `desktopAuthPrompt` / 61 `desktopAuthPromptResult`，门禁同 `canUnlockRemotely` 且与解锁互斥）。

- **沙盒限制与触发方式**（`Features/Remote/Desktop/RemoteAuthPrompt.swift`）：沙盒内 AX 读不到 `SecurityAgent` / `coreautha`（-25204），按 `proc_name`（避免窗口属主名本地化）+ `layer > 0` + 边长 ≥ 100 识别。窗口弹出时不一定在前台，必须先点标题区（顶边下 30pt）激活；未进密码框时 `LocalAuthentication` 按回车、`SecurityAgent` 先 Tab 再回车（2026-12-05 复测 `pam_tid` 触控 ID 页需回车切密码框）。
- **安全输入归属核对（2026-11-30 事故教训）**：禁止用全局 `IsSecureEventInputEnabled()`（1Password / 终端安全输入开着时会导致把密码打进只有「好」的 `SecurityAgent` 提示框）。**每次打字前必须核对 `CGSessionCopyCurrentDictionary()` 的 `kCGSSessionSecureInputPID` 等于目标验证框的 PID**；否则返回 `noPasswordField` 并忽略该窗口号。
- 仅支持生物识别的框（`.deviceOwnerAuthenticationWithBiometrics`、Apple Pay）无密码退路，界面明确提示。

## 3. 中继（`relay/`）与跨网音频

- `relay/` 为独立 Go 模块（TCP 中继 + UDP STUN，只转发不解密，见 `relay/PROTOCOL.md` 与 `relay/README.md`）。测试需加 `GOWORK=off`（`cd relay && GOWORK=off go test -race ./...`），端到端跑 `make test-relay-e2e`。成员私钥严禁写入日志。
- **发送节奏（`RemoteLinkEstimator`）按瓶颈的类型各看各的信号**，不押单一算法：
  - 深缓冲（蜂窝、多数家宽）：往返变长；抖动大、往返看不清时看「一秒里到得比发得慢」（`stretchLimit`）。
  - 限速器、浅缓冲（运营商对 UDP 限速、小路由器）：从不排队，超了直接丢。看丢包比链路自带的多出多少（`excessLoss`），
    认出来后每次连发从 12 ms 收到 2 ms。随机丢包的链路丢得再多也不退。
  - 到达慢到 1.8 倍以上算带宽塌了，按最近一小段退，不按一秒平均退。
  - 节奏超过 3 秒没被实际发送印证，就收回到实测过的速率附近；送达速率按发送、到达里慢的那头算。
  - 改算法先跑 `RemoteLinkSimulationTests`（生产代码 + 离散事件仿真，几秒跑完，可加网络类型；含 2026-12-23 实测的公网打洞模型 `measuredNight` / `measuredPeak`：约 111 Mbps 令牌桶、桶深 1.83 MB 超额直丢不排队 + 接收端 Wi-Fi 每 524 ms 离信道停 50–75 ms），再跑弱网矩阵
    （`test_matrix_10_shallow_buffer` 是浅缓冲档）和真机。试过没采用的：整套 BBR 式模型（3G 上几乎没画面）、
    记住上次撞顶的速率（带宽恢复后爬得慢）。
  - 日志「桌面码控」里节奏后面带「（浅缓冲）」就是最近因丢包退避过。
- **公网也会先卡在编码器上**：5120×2880 在 M3 Ultra 上一帧 40–78 ms。`RemoteEncoderThroughput` 对内网、直连、中继都生效，
  公网要求 30 fps（内网 60），只有小块在变时 20 fps，跟不上就按 2/3 编。看日志「桌面延迟分段」里的「编码」。
- 远程桌面音频经真实 `uterm-relay` 端到端用例在 `make test-relay-e2e` 中校验（需启用 `link-flow`）；弱网仿真脚本 `make test-weak-network` / `make test-network-lab` 报告输出至 `build/`。

## 4. 系统监控（「我的 Mac」详情）

协议能力 `system-stats`，消息 92 `systemStatsSubscribe` / 93 `systemStats`。被控端在远程控制开着时一直每 2 秒采一次、留最近 2 分钟的 CPU（`RemoteSystemRecorder`）；主控端有人在看才订阅，第一份带上整段曲线（`cpuHistory`），之后只推新的一份。老 Mac 收到 92 会断开整条连接，只对声明了的发。

- **采样跑在带沙盒的远控进程里**（2026-12-20 探针）：`host_statistics` / `getloadavg` / 卷容量都放行；**网卡计数必须走 `IFMIB`**，`NET_RT_IFLIST2` 给沙盒进程只报低 32 位。CPU 计数是 32 位的，按绕回相减。
- **看详情就会去连那台 Mac**（`RemoteSystemMonitor`，和窗口共用一条连接，走 `acquireClient` / `releaseClient`）：窗口最小化、被完全盖住、锁屏时放手。
- 自动连一律用 `connect(quietly: true)`：那台 Mac 已经不认得本机时当场作罢，不在那边留一个审批框；握手带 `quiet`，没接显示器的 Mac 不会为它叫醒屏幕、预建虚拟屏。
