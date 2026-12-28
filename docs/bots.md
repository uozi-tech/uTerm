# Bot（维护者说明）

bot = 在某个目录里长期留着同一个会话（Claude Code 或 Codex），由常驻的 `agentd` 跑，用户在 bot 窗口（「文件 ▸ 打开 bot」，⌥⌘K，整个 App 一扇）里和它聊天、
批准计划、答权限与提问；手机上在 Code 页的最上面。它能把活派给别的会话（另一种工具、另一个模型）。

`agentd`、协议、派任务见 [`agent-session.md`](agent-session.md)，这里只写 bot 多出来的那一层。它取代了旧版的「控制台」
（终端里常驻的 `claude` + Python 桥接），迁移见 §5。代码里聊天与远控那一层沿用 `Console…` 的名字：设备上的线格式就叫这个。

## 1. 组成

| 文件 | 职责 | 平台 |
|---|---|---|
| `uTerm/Features/Bots/BotProfile.swift` | 一个 bot 的设置与列表（`DefaultsKey.botProfiles`，只存本机） | mac |
| `BotRuntime.swift` | 全部 bot 的起停、新建、换设置、删除；和外面打交道的几样（`Environment`，测试换成假的） | mac |
| `BotDriver.swift` | 一个 bot 的聊天与它的会话之间：交话、放回复、审批、提问、工具 | mac |
| `BotTools.swift` | 会话能用的工具与规矩、交给会话的话怎么写、提问 ↔ 卡片 | mac |
| `BotMigration.swift` | 旧控制台迁成 bot；还在跑着的旧控制台（`LegacyConsole`） | mac |
| `Views/BotCodeTab.swift`、`BotCopy.swift` | 侧栏里的 bot、右边详情、编辑面板 | mac |
| `Views/BotBrowser.swift` | bot 窗口的内容：侧栏、聊天、右侧面板（`CodePanel…`：会话总览、过程、文件） | mac |
| `Window/BotWindowRouter.swift`、`BotWindowView.swift`、`TerminalWindowModel+Bots.swift` | 只有一扇的 bot 窗口：打开、选中、⌘W、点了通知去哪 | mac |
| `uTerm/Features/Console/ConsoleChatHub.swift` | 聊天的状态机：记录、排着的事件、已读、卡片、远控的增量同步 | mac |
| `ConsoleWire.swift`、`ConsoleChatLog.swift` | 事件、投递、卡片的样子；记录与磁盘格式（`<容器>/Application Support/uTerm/Bots/<id>/`） | 共享 |
| `ConsoleRemote.swift`、`uTerm/Core/Remote/RemoteConsoles.swift` | 远控链路上的列表与请求（66 / 67 / 68 号消息） | mac / 共享 |
| `ConsoleRemoteChat.swift`、`uTermMobile/Screens/Workspace/*Console*` | 设备上的聊天 | 共享 / iOS |
| `ConsoleNotifier.swift` | Mac 的系统通知 | mac |

包里没有 `agentd` 时 bot 不能运行，状态上直接说明；**没有终端里的退路**（维护者定）。

## 2. 会话

- **一直是同一个**：会话 ID 记在 `BotProfile.sessionID`。App 重启后按会话的 `tag`（`uterm-bot:<id>`）认回还在 `agentd` 里的那个；
  `agentd` 重启过的，下一句话按 ID 续接。只有换了工具或目录、用户点「开始新会话」才换。
- **开场白**只在新会话里说一次，走的就是用户说一句话那条路，聊天里看得到。
- **不加载用户自己的 MCP 服务器**（`onlyHostMcpServers`，只有 Claude 有这个开关）：长期会话每一轮都背着它们的全部定义，
  实测装着两百多个工具的 MCP 时一次分诊工作流上千万 token。
- **同一个会话只有一边在写**：续接之前先查 Claude Code 登记着在跑的会话（`~/.claude/sessions`）、`AgentSessionWriters`、进程的参数。
  占着时状态是「会话正在别处运行」，话留着，每 5 秒再看一次，空出来自动接上。
- 同时开着两个 uTerm（更新的那一会儿、不同位置各有一份）时只有一个管 bot（`BotOwnership`，一把文件锁）：不然同一句话会交两遍。另一个写明原因，前一个退出后接手。
- 用户说的话一句一轮；正忙时排着（`queued`），交过去标已读。同一张卡片上连着按的几下合成一句。断开的那一刻正在交的，
  连上以后先看那边有没有这一轮，有就不再交。
- 「插进这一轮」走 `turn.steer`，「打断」走 `turn.cancel`。

### 自动运行

它自己定的时间、循环到点就开始，不用人说话（`agentd` 的 `autoRun`，见 `agent-session.md`「自己接着做」）。只有 Claude Code 有，别的写明「不会自动运行」。

- `BotProfile.runsAlone`：新建的缺省开；从旧控制台迁来的、旧版建的是 nil = 用户还没决定，不自己开始，聊天顶上问一次。**不替用户打开**：会花额度。
- 用户点「开始」（或从菜单、编辑面板打开，到了上限后点「继续」）就是要它现在开工：马上跑一轮，把没做完的接着做，没有事就说一句、待命。只等定时的话用户会以为没反应（2026-12-27 用户报）。
- `agentd` 或电脑重启后接回来时，有被切断的工作（后台命令、子代理、没答完的一轮、没送回的任务结果）才自己接着做，没有就不花额度。要不要重启由模型看过现状再定，我们不重跑。
- App 更新后旧的 `agentd` 还在忙就先用着，空下来了自己换（`AgentdHost.replaceOldOne`）；有子代理、后台任务、排着的话、两分钟内的定时都不换，任务条下面写「等后台任务完成后更新」。换之前两边各查一遍：`AgentdUnfinished` 和 `agentd` 的 `daemon.retire`。
- 退出、强制退出、崩溃、更新 uTerm 都不停 `agentd`：它是单独的后台项目，见 `agent-session.md`「独立于 uTerm 运行」。没能登记、旧版起的那一份仍会被强制退出一起结束。
- 开着的 bot 一连上 `agentd` 就把会话接上（`BotDriver.keepReady`），不说话、不花额度；电脑重启、`agentd` 重启后靠它恢复。所以重启电脑后要打开过 uTerm。
- 名字下面写「自动运行已开启 · 有事会接着做 · 下一个定时 …」，放不下时从中间省（`AgentSessionText.runsAlone`）；不写「待命」，像是要到定时才动。手机上也有（`RemoteConsoleInfo.statusLines`）。
- 没人说话时最多连着 20 轮，到了停下，横幅上点「继续」或者说一句话就接着。
- 错过的一次性定时不补跑，在聊天里说一声：过了时间再做可能已经不合适。

### 审批方式

旧控制台没有指定，用的是 Claude Code 自己的（在终端里默认是 Auto，2026-12-27 之前写作「AI 审核」）。

- 现在迁来的照原来的（`BotDriver.settleApproval`，`approvalSource == .console`）；原来是「完全访问」的仍要用户点。
- 更早迁来的已经写成了「每次询问」：输入框里审批方式的按钮上有个点，菜单里说原因、给「恢复」和「保持每次询问」，**不自己改**。选过、改过设置的不再提。
- 输入框里的模型、推理强度、审批方式和 Code 会话是同一个组件（`AgentTurnMenus`，手机 `MobileAgentTurnMenus`），和「编辑 bot…」存的是同一份；手机上选了经 `configure` 交给 Mac。
- 换了从下一轮起生效，包括它自己开始的。正在等批准的那张卡片不受影响。

## 3. 会话 → 聊天

`BotDriver.sync` 只看「现在是什么样」：会话的样子一变就整个对一遍，放过的按编号跳过（`ConsoleChatArchive.posted`）。断线重连、
App 重启、`agentd` 重启走同一条路。App 不在时任务的结果可能让会话自己跑了好几轮，`session.get` 的 `earlierTurns` 补得回来。

- **回复**：会话说的话写完一段放一段。工具调用不进聊天，在右侧面板的「过程」里看（`AgentdSessionView(isReadOnly:)`）。
- **工具**（`agentd` 的 `hostTools`，由 App 答复，没有另外的进程）：`notify`、`send_files`、`send_plan_card`、`update_plan_item`。
  要发的文件经辅助程序读（App 在沙盒里）。对不上的报错，让会话自己改。
- **审批**是聊天里的权限卡（「本会话都允许」、退回计划时写意见同 Code 会话）；派出的任务要的也在这里，写明是哪个任务。读用户自己发的附件不问。
- **提问**画成一张计划卡片（`ConsoleQuestionCard`，`planID` 以 `ask-` 开头）：选项是按钮，「其他」自己写，「跳过」不答。
  线格式不用加东西，旧版手机也能答。多选的只能按一个，要几个写在「其他」里。
- **派出的任务**在侧栏缩进在 bot 下面，点了开在右侧面板，聊天不动；聊天里各说一声派出、结束（手机上也看得到）。
- 用户发的附件拷到 `~/.claude/channels/uterm/<id>/inbox/`（沙盒的读写例外里有 `~/.claude/`），路径写在话的后面。

计划卡片的规矩（同一项只处理一次、有争议、新卡片顶替旧的、「其他」）在 `ConsoleChatHub` 与 `BotTools.instructions`。

## 4. 通知与手机

- **Mac 的系统通知**：`ConsoleChatHub.attention` 是最近一件要用户注意的事（提醒、新卡片与提问、权限确认），`seq` 比上次见过的大
  才发；正看着那个 bot 时不发。点通知回到它。
- **远控**：列表带着版本号，设备看到变了就取「这之后变了的」（`ConsoleChatHub.remoteHistory`）。门禁是「允许打开本机终端」。
  格式只加不改。相对旧版的变化：
  - `terminal`、`bridgeOutdated` 不再有，旧版设备上就没有「终端」开关和更新桥接的提示；
  - 新增 `agent`（聊天里怎么称呼它）、`working`（正在做一轮），旧版不认，一律写 Claude、显示「运行中」；
  - 会话被占着时报 `failed` 加原因。
- 设备上的「重新启动」是停下再接上同一个会话，不丢上下文。

## 5. 从旧控制台迁来

App 启动时 `BotMigration.run`：

- 旧的列表（`DefaultsKey.consoleProfiles`）与 `Console/<id>/` **只读**，旧版 App 照样能打开。之后在两边各自聊的不会合并。
- 编号不变，手机上还是同一个。名称、目录、开场白、模型、聊天记录（含附件）、最后那个会话的 ID 都带过来，工具是 Claude，审批方式照原来的
  （见 §2），要不要自动运行由用户点。
- 每个控制台只迁一次（`DefaultsKey.botMigratedConsoles`）；中途退出下次接着迁；删掉的不再冒出来。
- 没了结的事（`BotMigration.settled`）：没交出去的消息标「请重新发送」，没交出去的批准把按钮放回来，没答的权限收起。不替用户再交一遍。

**旧控制台可能还在跑**：它在 holder 持有的 shell 里，更新 App 不会结束它，App 也不替用户结束。这时 bot 是「会话正在别处运行」，横幅上有
「结束旧控制台」（只认同一个命名空间里的：正式版起的只有正式版看得到）。

**`scripts/uterm-console-bridge` 还留在包里**，App 自己不再用它：旧版起控制台时在那个目录的 Claude Code 本地配置里登记过一份休眠的
（`claude mcp add-json --scope local uterm-console`），指着包里的这个文件；删掉的话那些目录里的普通 `claude` 会报一个 MCP 服务起不来，
还在跑着的旧控制台也没法 `/mcp` 重连。要彻底删，先给用户一个清理登记的办法（`claude mcp remove --scope local uterm-console`）。

## 6. 测试

- `BotDriverTests`：真 socket 接假的 `agentd`（`FakeAgentd`）：说话、排队、插话、卡片与提问、任务、断开、两种重启、占着、换设置。
- `BotMigrationTests`：旧数据一个字节不动、重复迁、中断后接着迁、读不懂的记录。
- `BotToolsTests`、`ConsoleChatHubTests`、`ConsoleQueuedMessageTests`、`RemoteConsoleTests`（真客户端对真服务端）、`MobileConsoleTests`。
- `BotLiveTests`：起一份单独的 `agentd`（包里的程序，自己的 socket 与数据目录，`IsolatedAgentd`），跑真的 Claude Code。默认跳过，`TEST_RUNNER_UTERM_BOT_LIVE=1` 打开，会花少量额度。
- 画廊：`make gallery GALLERY_FILTER=bot`。

## 7. 已知限制

- 会话在后台起的命令（Claude Code 的 `run_in_background`）和它的进程在一起：`agentd` 退出（例如电脑重启）就没了。
- 上下文满了由编码工具自己压缩；没有手动压缩的入口。
- 离开时手机收不到推送：iOS 被挂起后要重新连上 Mac 才补最近的一件。
- Mac 控制另一台 Mac 的窗口里没有 bot 的界面（旧版也没有）；`ConsoleRemoteChat` 是共享的，加界面不用改协议。

## 用哪个工具、换工具

Claude Code、Codex、Antigravity 都行，能用的一样：提醒、发文件、计划卡片、派任务。Antigravity 没有只读的审批方式（限制不住它的工具），
也不能接只读的任务；要 `agentd` 有 `antigravityTools` 这项能力，旧的一份说明原因，不在没有工具的样子下跑。

各工具的会话不能互相续接，换工具时（`BotProfile.takeOver`）：

- 聊天记录留着，之前的回复仍写着是谁说的。原来的会话记在 `parked` 里，换回来接着用。
- 开新会话，最近的聊天（最多 30 条、8000 字）写在下一条消息前面交过去，只带一次；换回来的只带离开期间的。编辑面板里事先说清楚，
  换完聊天里也写着带几条，全文在「过程」里看得到。
- 之后批准换之前的计划卡片，把那一项的内容一起带上：新的会话没见过它。
- 正在做事、等着批准权限或回答提问时不能换。换了目录的不带。

## 点进去要快

聊天马上显示，不等 `agentd`；没连上时也能打字、发送，先排着。

- 一打开只排最近一页，按分量算（`ConsoleChatFeed.weight`、`ChatTailWindow`）：卡片、附件是嵌进文档的 SwiftUI，要逐个量高，一张抵几十条字。
  只按条数算的话，最近四百条里有一百多张卡片，每次点进去主线程要卡四百多毫秒（2026-12-26 用户报）。
- 往上翻：下一页的卡片趁空闲一张张先量好（`MarkdownDocumentSlots.measureAhead`），接的那一下不再量。快速翻到顶超过 33 毫秒的帧从 36 到 0。
- 数字（侧栏、手机列表）是没批的计划项、没答的权限和提问（`ConsoleChatHub.waitingCount`），不是未读。`AttentionBadge` 按数字本身居中，不按行高；两端各有一个量偏移的用例。
- `BotEnterCostTests`：`TEST_RUNNER_BOT_ENTER_COST=1` 量首次进入、再次进入、bot 之间切换、往前接一页、普通会话和任务。停顿超过 0.2 秒时
  打印主线程当时在做什么（`MainThreadWatch`；`sample` 会把被量的拖慢好几倍）。
- 2026-12-26 读数（Debug，1000 条，按真实记录的构成造）：再次进入 424–447 → 75–97 毫秒，首次 456 → 122 毫秒，往前接一页约 50 毫秒。
