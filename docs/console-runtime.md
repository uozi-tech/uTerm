# 控制台运行时与本机聊天（维护者说明）

控制台 = 在某个目录里**常驻一个 `claude`**，用户在本机的 **Code 窗口**里（侧栏顶上「控制台」一组；iOS 在底部标签栏的 Code 页）和它聊天、批准它的计划、答它的工具权限确认。
目的是让「每天开一个新会话做分诊」这类工作流变成**一个连续的上下文**：同一个 Claude 会话，事件来了被叫醒，审批几小时后回来接着答。

聊天这一层按 Claude Code 的 **channel**（`claude/channel` MCP 能力）做：Claude Code 拉起 uTerm 包里的桥接进程，桥接把聊天窗口
的消息推进会话、把 Claude 的回复送回窗口。同一个桥接以后换一条线路就能接公司内部 IM（见 §6）。

## 1. 组成

| 文件 | 职责 | 平台 |
|---|---|---|
| `uTerm/Features/Console/ConsoleWire.swift` | 线格式（`console-*` 的请求 / 响应载荷、事件、投递、计划卡片、权限确认）与纯规则（键、文件名、类型） | 共享 |
| `uTerm/Features/Console/ConsoleProfile.swift` | 控制台列表（`DefaultsKey.consoleProfiles`，只存本机）；启动命令与 MCP 配置的拼法 | 共享 |
| `uTerm/Features/Console/ConsoleChatLog.swift` | 聊天记录、待送达事件队列（`ConsoleInbox`）、磁盘格式（`<容器>/Application Support/uTerm/Console/<id>/`） | 共享 |
| `uTerm/Features/Console/ConsoleChatHub.swift` | 一个控制台的聊天状态机：用户发 → 排队 → 桥接 poll；桥接 post → 记录；按钮与权限确认去重 | mac |
| `uTerm/Features/Console/ConsoleChatService.swift` | `console.sock` 服务端（另起一个 `ControlServer` 实例），fd 读写 | mac |
| `uTerm/Features/Console/ConsoleRuntime.swift` | 起 / 停 / 重启 / 删除控制台，重启后接回 | mac |
| `uTerm/Features/Console/ConsoleCopy.swift` | 状态、计划项状态、权限结果的说法（两端同一份，颜色各端按 `Tone` 取） | 共享 |
| `uTerm/Features/Console/ConsoleRemote.swift` | 远控链路上的 Mac 一侧：列表（66 号）、办设备的请求（67 / 68 号） | mac |
| `uTerm/Features/Console/ConsoleRemoteChat.swift` | 设备一侧的聊天模型：按版本号增量同步、操作转给 Mac | 共享 |
| `uTerm/Features/Console/ConsoleNotifier.swift` | Mac 的系统通知 | mac |
| `uTerm/Core/Remote/RemoteConsoles.swift` | 远控线格式（列表、请求、回复、上限），远控进程也编 | 共享 |
| `uTermMobile/Screens/Workspace/ClaudeHistoryTab+Consoles.swift`、`MobileConsoleView.swift`、`MobileConsoleNotifier.swift` | iOS：Code 页里的控制台、本地通知 | iOS |
| `uTerm/Features/Console/Views/*` | Code 窗口里的控制台（`ConsoleCodeTab`：侧栏一组、右边详情、编辑表单）、聊天、计划卡片、权限确认 | mac |
| `scripts/uterm-console-bridge` | 桥接（Python 3.9+ 标准库，channel MCP 服务）；构建期拷进 `Contents/Resources/` | — |
| `scripts/uterm-console-bridge-selftest.py` | 桥接的离线自测（假 `console.sock`），`make check-cli` 跑 | — |
| `scripts/tests/console-bridge-live-driver.py` + `uTermTests/Features/Console/ConsoleLiveBridgeTests` | 真桥接 × 真沙盒的端到端（默认跳过，见 §7） | — |

## 2. 运行时

- **起**：`ConsoleRuntime.start` 写 `~/.claude/channels/uterm/<id>/mcp.json`（真实主目录；entitlements 里 `/.claude/` 本来就有
  读写例外），只登记桥接一个 MCP 服务，环境变量交给它控制台 id、`console.sock` 路径、收附件的目录。然后开一个本机 shell，用
  跟踪命令（同 Code 窗口里开的会话，`startCodeCommand`）敲：

  ```
  cd -- '<目录>' && claude --strict-mcp-config --mcp-config '<mcp.json>' --dangerously-load-development-channels server:uterm-console [--model X] -- '<开场白>'
  ```

  拼法与「继续这个会话」同一套规矩（`ConsoleLaunchCommand`）：目录、路径单引号引起来，开场白与模型名只收单行、开场白不能以 `-`
  开头，任何一样不合规矩就不给命令。开场白前面的 `--` 不能省：`--dangerously-load-development-channels` 收多个值，不隔开的话
  开场白会被它当成又一个 channel，Claude Code 报 `entries must be tagged` 直接退出。
  `--strict-mcp-config`：只加载桥接，不带用户 / 项目 / 插件里的其他 MCP。实测：用户级装着 207 个工具的逆向 MCP，shell 里又设了
  `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS=1`（会关掉工具搜索，`ENABLE_TOOL_SEARCH` 也打不开）时，每个请求多背约 30 万 token，
  分诊工作流的每个子代理都背一份，一次 1300 万～2000 万；加上这个开关后首个请求约 6.6 万。控制台要用别的 MCP 就写进
  它的 `mcp.json`（以后在控制台设置里加），别去掉这个开关。
- **启动时登记休眠桥接**：命令开头先在那个目录的本地配置里（`claude mcp remove/add-json --scope local`，写
  `~/.claude.json` 里这个目录的那一节）登记一份 `uterm-console`，指向同一个桥接、带 `--dormant`。原因：Claude Code 启动时的
  channel 提示只认 `.mcp.json` 与用户 / 本地配置里的名字，不认 `--mcp-config`，不登记就多一行黄字
  `server:uterm-console · no MCP server configured with that name`（只是提示：真正决定收不收消息的检查只看名字在不在
  `--dangerously-load-development-channels` 里、协议版本是不是老时代，MCP 日志里照样是 `Channel notifications registered`）。
  同名时 `--mcp-config` 那份顶掉本地那份（实测只起前者），控制台照常；同目录的普通 `claude` 会话起到的是休眠那份——不声明
  channel、没有工具、不连 uTerm，抢不走控制台的消息。所以不能把真桥接（带控制台 id 的环境变量）登记进本地配置。
- **开发中的 channel 要用户在终端里确认**：Claude Code 第一次加载 `--dangerously-load-development-channels` 会弹确认。App 不替
  用户答安全确认，所以控制台刚启动、桥接还没连上时右侧自动打开终端，聊天顶上提示去终端里确认。
- **持有**：shell 由 holder 持有（App 重启、更新都不断），放在独立的命名空间 `LocalShellNamespace.current + "-console"`：
  本机终端的恢复（`LocalShellRestorer`）只列自己的命名空间，不会把控制台开成普通标签。holder 里存 `ConsoleSessionAttributes`
  （控制台 id、起的时刻、跟踪命令的编号），App 启动时 `ConsoleRuntime.restoreIfNeeded` 按它接回，已经退出的、对不上控制台的收掉。
- **结束**：跟踪命令的结束标记认出 Claude 退出（`codeCommandHasEnded`），聊天里记一条，界面给「重新启动」。「停止」连 shell
  一起结束；「删除」再删聊天记录和 `~/.claude/channels/uterm/<id>/`。

## 3. 线路：`console.sock`

- 位置同 `control.sock`（`<容器>/Application Support/uTerm/`，路径太长退到容器 `Data/tmp/`），文件名 Release `console.sock`、
  Debug `console-dev.sock`。和命令行接口的两个开关无关：控制台是用户在界面里建的；门禁同命令行接口——socket 0600、只有本用户能连
  （见 `cli-and-skills.md`「为什么没有 token 鉴权」）。
- 连接与成帧**借用命令行接口的整套**（`ControlServer`：一条 JSON 请求 + 一条 JSON 响应、心跳、`SCM_RIGHTS`）。动作是
  `ControlAction` 的 `console` 一组，载荷在 `ControlRequest.console` / `ControlResponse.console`。`control.sock` 上收到这组一律
  `invalid_request`，`console.sock` 上只接这组（和 `ping`）。

| 动作 | 方向 | 说明 |
|---|---|---|
| `console-hello` | 桥接 → App | 自报版本、pid、线路、启动时脚本内容摘要（`digest`：SHA-256 前 16 位十六进制，App 据此发现跑着的还是旧桥接） |
| `console-poll` | 桥接 → App | 长轮询（缺省 25 秒、上限 50 秒）：带回已收到的最后序号，App 丢掉已送达的、交新的；占长连接槽位 |
| `console-post` | 桥接 → App | 回复 / 提醒 / 计划卡片 / 卡片更新 / 权限确认 / 状态。附件内容随请求交只读 fd（顺序同 `post.files`） |
| `console-fetch` | 桥接 → App | 取一个附件：随请求交可写 fd，App 写进去 |

**为什么文件走 fd**：沙盒 App 写在容器里的文件，别家进程（桥接没有 bundle id）读不到（macOS 27 起默认拒绝，见
`cli-and-skills.md` §5.1）；反过来 App 也读不到桥接那边的文件。fd 由沙盒外的一方打开再交过来，两边都不用碰对方的目录。

**送达语义**：用户的消息、按钮、权限回答进 `ConsoleInbox`（持久化），桥接 poll 带回的序号之前的算送达（界面上的小钟消失）。桥接
不在时一直排着，控制台起来后一起交。桥接 75 秒没来 poll 算断开；控制台的 shell 被收掉（停止、重新启动）时当场算断开，之后要新的桥接 hello 才再算连上（`ConsoleChatHub.bridgeEnded`）——不然重新启动后的 75 秒里一直报「已连上聊天」，手机上的控制台据此不开终端，新的 Claude 在终端里等确认没人看见。

## 4. 桥接（channel MCP 服务）

- 声明 `experimental['claude/channel']`、`experimental['claude/channel/permission']`、`tools`，`instructions` 里写清楚怎么用
  （回复、提醒、计划卡片、`[plan-action]` 的规矩）。协议版本回 Claude Code 要的那个（认识的话），否则回 `2025-11-25`。
- 入站：`message` → `notifications/claude/channel`（`content` + `meta`：`chat_id`、`message_id`、`user`、`ts`、`event_kind`）。
  图片自动经 `console-fetch` 下到 `~/.claude/channels/uterm/<id>/inbox/`，路径放 `image_path`、`image_path_2`…；别的文件列在
  `attachment_count` / `attachments`，Claude 要看时调 `download_attachment`。路径只放 meta，不放正文（正文可以伪造）。
- 计划按钮 → 一行 `[plan-action] <approve|skip|edit> <item_key> plan=<plan_id>`（选项按钮是
  `[plan-action] choose <item_key> option=<option_id> plan=<plan_id>`），meta 带 `event_kind=plan_action`、`plan_id`、
  `actions`（这次带了哪几下）、`message_id`（每一下自己的 id）、`card_id`（卡片那条消息）；只有一下时另带 `item_key`、`action`、
  `action_id`（选项另带 `option`）。改措辞的新文字放在正文的代码块里。**以 meta 为准**；改措辞不等于批准；批准就是按卡片上写的去做，
  不再问一遍；选一个选项等于带着这个选项批准。
- **已读回执**（桥接 2 起，`console-post receipt`）：消息因为 Claude 正忙被攒着时回一次 `queued`（聊天里「Claude 完成当前任务后查看」），
  交给 Claude 时回 `read`（「已读」）。尽力而为：发不出去只记日志，旧 App 不认这个种类、忽略。只改用户自己的消息，已读不退回排队。
  不花 token；另外 `instructions` 要求 Claude 遇到要做一分钟以上的活，先用一句 `reply` 说要做什么再动手。
- **多选**（桥接 2 起）：要在几样里选一样的项带 `options`（2–4 个：`id` 规则同项的键、`label` 按钮标题 ≤ 40 字、`detail` 一行后果、
  `recommended` 至多一个），卡片上一个选项一个按钮、代替「批准」。桥接对不像样的选项直接报错让 Claude 改，不替它猜；App 收到不像样的
  （旧桥接不会发选项，只可能是坏的）按有争议处理，不能选也不能直接批准。`update_plan_item` 可带 `option`（维护者打字回答时补记）。
  兼容：旧桥接的白名单不转发 `options`，所以不会出选项按钮；不认选项的旧手机只会按「批准」，Mac 拒收并提示更新（`ConsoleRemote`），
  否则 Claude 会收到一个不知道选了哪个的批准。
- **没有选项的项也是「其他」，不再「改措辞」**（2026-12-14 用户提）：卡片上原来的「改措辞」（直接改要发出的英文草稿）换成
  「其他」，展开同一个输入框写想法（「语气客气点」「先别回」），走的也是 `planAnswer` / `[plan-answer]`。区别只在说明那一段
  （`planAnswerText(choice: false)`）：这**不是批准**，草稿不能照原样发；要改就改完发一张新卡片（新 plan_id、同一个键）等批准，
  这一项自动「已转到新卡片」，换了做法就照做后回报。有争议、没有选项的项照收（它只剩「其他 / 跳过」）。`plan_action` 的 `edit` 还留着，
  只给旧版手机用（`ConsoleChatHub.planAction`）。新手机连旧 Mac 时旧 Mac 不收这种答复，提示信息不全，更新 Mac 即可。
- **「其他」：自己写怎么处理**（2026-12-06 用户提；不改桥接）：要选的项，选项最后多一行「其他」，按了那一行就地换成输入框，写完交给
  Claude（2026-12-20 起不弹窗，两端都是）。App 一侧 `ConsoleChatHub.planAnswer`：这一项算处理过了（状态 `approved`，卡片上写「已答复，待处理」），答复记在
  `ConsoleItemState.answer`，选项收起、只留答复原文；有争议的项和选项一起按不了。交给 Claude 的**不是** `plan_action`，是一条
  普通的 `message` 事件（`ConsoleWire.planAnswerText`）：第一行 `[plan-answer] <item_key> plan=<plan_id>`，接着一段说明
  （这是维护者对这一项的决定，照做后用 `update_plan_item` 回报；是提问就在聊天里答、再把这一项重发成新卡片，做不了或引出新决定
  也发新卡片），
  答复原文在代码块里。原因：桥接遇到不认识的按钮动作直接丢掉（`deliver_plan_actions`），升级 App 之后控制台里跑着的还是旧桥接，
  新动作会让卡片显示处理过了、Claude 却什么都没收到；普通消息哪一版桥接都照送（也只在 Claude 等着输入时送），说明跟着消息走、
  不靠 `instructions`。聊天里不另出一条用户消息，这条事件的 `messageID` 是新的（不借卡片的 id：送达标记、已读回执按 id 找记录）。
  设备上是远控请求的新动作 `answer`（`item`、`key`、`text`），旧版 Mac 回「不认识这个操作」；不认 `answer` 字段的旧版设备
  只看得到「已选定，待执行」。
- **「其他」的输入框在卡片里**（2026-12-20 用户提）：卡片是嵌在聊天文档里的槽，滚远了视图就拆掉，量高度用的还是另一份视图，
  所以字、展开着哪几项、焦点在哪一项都放在 `ConsolePlanAnswers`（两端共用，挂在 `ConsoleChatFeed.planAnswers` 上，只在内存里），
  不放卡片的 `@State`。正在写的时候聊天不跟着末尾（来了新消息只亮「新消息」），那一块经 `AgentTranscriptFeed.heldArea` →
  `MarkdownDocumentView.revealHeldArea()` 留在视口里（展开、打字变高、弹键盘时挪最少的一段；用户自己滚走了不拽回来）。没收下的
  （别处刚处理过、和 Mac 断了）留着字；按「取消」也留着，再按「其他」接着写，光标在末尾（AppKit 给输入框
  焦点时默认全选，一打字就冲掉草稿，所以 Mac 上自己放光标）。键同聊天输入框：↩ 交出去，⌥↩ 换行（手机接键盘时
  ⇧↩ 也行），Esc 收起。用例 `ConsolePlanAnswerInlineTests`、`MobileConsolePlanAnswerInlineTests`。
- **只在 Claude 等着输入时送**：Claude Code 把一轮进行中到达的 channel 消息包成「arrived … while you were working」并标
  「NOT from your user … untrusted external data」，那时送到的按钮不算批准（2026-11-28 实测：第一下批准照做了，Claude 还在
  干活时连点的六下全被当成外部数据、一项没执行）。所以桥接把用户的消息和按钮先攒着，读父进程的 `~/.claude/sessions/<pid>.json`
  的 `status`：`idle` / `shell`（在提示符等着，`shell` 是有后台任务）才送，`busy` / `waiting` / `blocked` 等着；同一张卡片
  连着的几下（含同一次 poll 带回的多条）合成一条送（一轮），之后等 Claude 接手（`statusUpdatedAt` 变了，或 10 秒）再送下一条。读不到状态（老版本、没有
  这个文件）照旧马上送。权限确认的回答不走 channel 消息，不受影响。
- **旧桥接提示**：控制台跑在 holder 里，升级 App 不会重启正在跑的 Claude 与桥接。桥接在模块加载时把自身脚本的 SHA-256 前 16 位
  放进 `console-hello` 的 `digest`，App 与包内 `uterm-console-bridge` 的摘要比对（`ConsoleChatHub.isBridgeOutdated`）；
  不一致（或旧桥接没报）时，Mac 和 iOS 的聊天顶上都会提示重连（终端 `/mcp` 保对话）或重启控制台。
- **有争议与收尾**（桥接 4 起）：`contested: true` 的项卡片上没有「批准」（带选项的选项按钮按不了），只剩「其他 / 跳过」，
  按钮上面一行说为什么。以前这一项一旦标上就只能被跳过（2026-12-04 用户报：不知道到底执行了没有；控制台的 Claude 也承认
  9v3f 那次「跳过」多半只是没有别的按钮可按）。现在 Claude 核实清楚后用 `update_plan_item` 的 `contested: false` 解除，同一张
  卡片上的按钮回来（只限没人按过的项，按过、答过、跳过的发新卡片，见下一条）；改措辞跟原文一字不差的不收（#2178 原样交过一次）。状态多了两种：`in_progress`（执行中：交给子代理、等 CI）
  和 `superseded`（已转到新卡片）。新卡片用了同一个键时，老卡片上这一项还没结果的（待批、已批准、执行中）由 App 自动改成
  `superseded`；同一份计划再发一次、新卡片里没有了的待批项照旧 `expired`，批准过的不动（`ConsoleChatHub.supersedeOlderCards`）。
  `card_update` 的 plan_id、键、状态对不上时回失败、什么都不改，桥接把错误交给 Claude（以前一律回「updated」，2026-12-03 填错
  plan_id 的那一项一直挂着「已批准，待执行」）。说明里要求每个批准过的项都落到执行 / 失败 / 跳过之一。旧版手机不认新状态、
  会照出按钮，按了 Mac 回错误（`ConsoleRemote`）。
- **按过的项不在原卡片上重开**（2026-12-16 用户报）：Claude 以前把改好的稿、执行完带出的新问题写回原卡片、状态改回 `pending`，
  卡片上「你的答复」「选了…」底下按钮又亮起来（旧选项里还有「直接批准并合并」，按下去就绕过了刚查出的问题），看着像没收下又让你选。
  现在 `card_update` 改回 `pending` 只认还在待批的项（含「改措辞」之后的，它本来就还是待批），别的一律回
  `ConsoleCardUpdateError.alreadyDecided`（说明里带它现在的状态、要它发新卡片），什么都不改。要再定一次的发新卡片：**新的 plan_id**
  （沿用旧的会把旧卡片上没动过的项改成 `expired`，之后旧卡片上的项也回报不了：`card_update` 按 plan_id 找最后一张）、同一个键，
  旧卡片上那一项由 `supersedeOlderCards` 改成「已转到新卡片」，你写的答复和选过的选项留着。规则在 App 里拦，旧桥接的说明还写着
  「改回 pending」也只是收到这条错误照着改；答复类消息的说明跟着消息走（`planAnswerText`）。
- **改 / 撤回消息**（桥接 5 起，事件 `message_revision`：`messageID`、`action` = `edit` / `recall`、改的时候 `text`）：用户自己的
  消息发出去以后能改、能撤回（Mac 悬停在时间旁出「编辑 / 撤回」，iOS 长按气泡）。分三种情况，**Claude 能不能看到原文只取决于
  它有没有交到 Claude 手上**：
  1. 还排在 App 里、桥接没拿到（`ConsoleInbox` 里、序号大于 poll 交出去过的 `servedThrough`）：App 当场改掉排队里的那条 / 拿掉，
     不发别的事件，Claude 永远看不到原文。旧桥接也行。
  2. 桥接拿到了、还攒着（Claude 正忙，回执 `queued`）：桥接的 `apply_revision` 当场改掉 / 丢掉攒着的那条，同样看不到原文。
  3. 已经交给 Claude（回执 `read`）：桥接攒一条通知，下一轮送去，meta `event_kind=message_edit` / `message_recall`、
     `message_id` = 原来那条；正文 `[message-edited] message_id=<id>` + 代码块里的新文字，或 `[message-recalled] message_id=<id>`。
     同一条还没送出去的通知被更新的一条顶掉。`instructions` 要求 Claude 以新的为准 / 不再管，撤不了的已做之事用一句 `reply` 说明。
     通知不打断 Claude 正在做的这一轮（同别的消息，见下一条），要马上停得在终端里按 Esc。
  App 一侧（`ConsoleChatHub.edit` / `recall`）：改过的记 `edited`、撤回的记 `recalled`（文字换成「（已撤回）」给不认这个字段的旧版
  设备看，附件文件删掉），第 3 种另记 `revisedAfterRead`，界面据此说 Claude 看没看过原文。桥接拿到了但版本 < 5（不认这个事件）时
  菜单不出、硬做报 `bridgeTooOld`。设备经远控请求 `edit` / `recall`（旧版 Mac 回「不认识这个操作」）。只改文字，附件不能单独增删。
- **排着的消息：插进这一轮 / 打断**（2026-12-15 用户要的；插进这一轮要桥接 7）：回执是 `queued` 的消息下面一直显示两个按钮
  （Mac 在时间那一行，iOS 在气泡下面；手机经远控请求的新动作 `steer` / `interrupt`，旧版 Mac 回「不认识这个操作」）。
  能不能按由 Mac 的 `ConsoleChatHub` 判断（`steerBlocker` / `interruptBlocker`），结果写在记录上（`steerable` / `interruptible`，
  不排着时为 nil），两端界面照着置灰，远控请求走同一套判断；旧版 Mac 不写这两个字段，设备上照旧都能按、做不成时 Mac 回原因。
  - **打断**：App 往控制台的终端里按一下 Esc（只按一下：连按两下是 Claude Code 的回退菜单），Claude Code 停下这一轮、状态回到
    `idle`，桥接照常把排着的交给它，一条一轮。哪一版桥接都行。
    - 等着答的确认还在时不按（`awaitingAnswer`）：这时的 Esc 等于拒绝。认法两样：聊天里有没答的权限卡片、且它之后 Claude 没接过
      用户的消息（接过就说明提示早过去了，只是终端那边答的、卡片没收起来——过时的卡片在上面答一下就放开，Claude Code 丢掉晚到的回答）；
      终端此刻停在提示上（`ConsoleRuntime.awaitsAnswer`：OSC 7501 报 `blocked`，或画面上有 `❯ 1.` 这样的选项菜单）。
    - 按过之后不再按（`justInterrupted`）：等到 Claude 接手排着的消息（回执 `read`）再缓 2 秒，一直没接手的话 10 秒后放开
      （2026-12-16 审查：以前连点几下就连发几个 Esc，第二下赶上 Claude 刚接手，打断的是处理这条消息的那一轮）。
  - **插进这一轮**：一轮进行中送到的 channel 消息会被标成不可信的外部数据（见上一条），所以不走 channel，由 App 敲进终端：
    Claude Code 把一轮里敲的话当成用户说的，在两次工具调用之间交给它。只有桥接知道 Claude 这时在干什么，所以 App 先发事件
    `message_steer`（`messageID`），桥接看会话状态：`busy`（主线那一轮在做）就把这条从攒着的里拿出来（另记在 `steering`）、回
    `console-post steer`（`replyTo` 那条、`status` = `steer`）；否则照旧攒着、回 `status` = `blocked` 和原因 `reason`（桥接 7 起）：
    `prompt`（`waiting` / `blocked`，停在等回答的提示上）、`attachments`（带附件，敲不进去）、`pickup`（刚交出上一条、Claude 还没接手，
    以前这种情况聊天里也说成「在等确认」）、`unknown`。已经空下来就照常交（App 收到已读回执就不再等）。桥接没把 `steer`
    发出去时这条留在攒着的里。App 只照办自己要过的那条，敲的是自己存的原文，不用桥接给的文字。
  - **绝不替用户答确认**（2026-12-16 审查：以前桥接说可以之后，App 粘贴、隔 0.5 秒照按回车；这期间弹出的权限确认会被回车选中默认的
    「Yes」）。App 粘贴之前、回车之前各核一次，核完紧接着按（`ConsoleRuntime.typeSteer`）：终端画面（同上「打断」的认法）、
    聊天里没答的权限卡片、Claude Code 自己记的会话状态必须还是 `busy`（App 按桥接 hello 报的 `claudePid` 直接读
    `~/.claude/sessions/<pid>.json`，`ConsoleChatHub.steerHold`）。有一样不对就不按，结果回给桥接（事件 `message_steer_result`，
    `action`）：
    - 粘贴之前就不对：什么都没敲（`kept`），桥接放回攒着的原处，这一轮做完照常交；聊天里说一声。
    - 粘贴之后、回车之前不对（`pasted`）：文字留在输入框里不动——清它要再按键，那些键这时同样会落进确认框——记录上记
      `leftInTerminal`（「已粘贴进控制台的终端，还没发出」），聊天里说清楚要用户在终端里发出或清掉。在那之前不再往终端里敲任何东西
      （另一条引导、`/compact`）：会和它拼成一段。桥接在会话记录里看到这条（用户消息的文字带 `[uterm-chat message_id=…]`，
      工具输出、Claude 自己的话、子代理的不算，`submitted_steers`）就回已读，App 放开；用户清掉了的话撤回那条消息即可放开。
    - 都对（`sent`）：这条记已读、`steered`（「已插进 Claude 正在做的这一轮」）。
    - 剩下的窗口：核完到 Claude Code 读到这一下之间（本机进程间转一手，毫秒级），以及 Claude Code 弹出确认到它写出 OSC 7501 /
      会话文件之间。这两段里弹出的确认，这一下仍会落进去；Claude Code 不提供原子的「只在没有对话框时提交」，消不掉。
  - 等桥接回话、正在往终端里敲的那条不能改、不能撤回（`ConsoleMessageRevisionError.steering`）：以前撤回后桥接回 `steer`，
    App 照样把「（已撤回）」敲进终端。
  - 敲进去的文字头上一行 `[uterm-chat message_id=<id>]`（`ConsoleWire.steerText`，去掉 ESC 等控制字符），桥接的 `instructions`
    要 Claude 把它当成维护者在聊天里说的、照样用 `reply` 回在聊天里。
  - 旧桥接（< 7，没报 `claudePid`）：Mac 不显示「插进这一轮」，手机按了 Mac 回错误让人重启控制台或者先打断。6 只在没发版的构建里有过。
- **控制台重启时排着的消息**（2026-12-16 审查）：攒着的消息只在桥接进程的内存里，shell 收掉（`bridgeEnded`）或换了桥接进程
  （hello 的 `pid` 变了：终端里 `/mcp` 重连）时跟着没了。记录上还「排着」的、留在旧终端输入框里的，改记 `dropped`
  （「控制台重启了，这条没交给 Claude，请重新发送」），两个按钮收掉。App 自己重启后第一次 hello 不算（接回的还是原来的桥接）。
- 权限：Claude Code 发 `notifications/claude/channel/permission_request` → `console-post permission_request` → 聊天里一张
  「允许 / 拒绝」卡片 → `permission_verdict` 事件 → `notifications/claude/channel/permission`。终端那边先答了的话 Claude Code
  丢掉晚到的回答（文档没写会不会通知 channel，所以卡片可能还留着，点了也无效）。
- 工具：`reply`、`notify`（都可带 `files` 绝对路径，≤10 个、每个 ≤50 MB）、`send_plan_card`、`update_plan_item`、
  `compact`、`download_attachment`。拒绝发出桥接自己的状态目录（MCP 配置）里的文件，`inbox/` 除外。
- **压缩上下文**（桥接 3 起，`compact` 工具 → `console-post compact`）：Claude Code 里模型自己敲不了 `/compact`，以前只能在
  聊天里请维护者去终端敲（2026-11-29 实测：分诊控制台一轮做完就这么问）。现在 Claude 调 `compact`（`keep` = 摘要要留下什么，
  一行，≤1000 字），桥接记下来，等这一轮结束、会话状态回到 `idle` / `shell`（状态的更新时刻要晚于请求，攒着的用户消息先送）
  才交给 App；App 往控制台的终端里敲 `/compact <keep>`，停 0.5 秒再敲回车（`ConsoleRuntime.typeCompact`；实测 Claude Code
  一次送和分开送都认，分开送不会被当成粘贴），聊天里记一条系统提示。读不到会话状态（老 Claude Code）时工具直接报错，让
  Claude 照旧请维护者敲。`keep` 两头都折成一行、去掉控制字符（`ConsoleWire.compactInstructions`）：它是敲进终端的按键。
  控制台没在跑时不敲，提示里照实说。

## 5. 在 Code 窗口里

控制台没有单独的窗口，在**本机**的 Code 窗口里（SSH 主机、配对的 Mac 的 Code 窗口没有：控制台跑在这台 Mac 的 holder 里）。
菜单「文件 › 打开控制台」⌥⌘K 打开（或带到前面）本机的 Code 窗口并选中第一个控制台（`CodeWindowRouter.showConsole`）。

- **侧栏**：搜索框下面、历史列表上面一组「控制台」（`ConsoleCodeSidebarSection`，经 `AgentHistorySessionList.topSection`
  挂进去，搜索时不显示），组名右边「＋」新建，一行一个控制台（状态点、名字、状态），右键编辑 / 删除。
- **右边**：`CodeTabModel.Detail.console(id)` → `ConsoleDetailView`：顶栏（状态、启动 / 重新启动 / 停止、终端开关、「⋯」），
  下面聊天，终端在右侧打开（`RemoteControlledTerminal`，就是 holder 里那个 shell）。右边摆不下聊天 + 终端（各 300pt）时只显示
  一个，不硬塞 `HSplitView`（两边最小宽度加起来比可用宽度大时整块比右边宽、两头被裁掉）。
- **选择**：选中控制台时列表的选中清掉、跑着的会话不受影响、⌘W 不去结束会话；点列表里一行、跑着的会话、「＋」、新开会话
  就回去。控制台被删了回到起始页。
- **历史列表不重复**：桥接从 `~/.claude/sessions/<父进程 pid>.json`（Claude Code 给每个活着的会话写的）读出所在会话的 ID，
  在 `hello` 里报（`ConsoleBridgeHello.session`，`/clear` 换了 ID 再报），聊天记录里记下（`ConsoleChatArchive.sessionIDs`，
  最近 200 个）。Code 窗口把这些会话从历史列表里藏掉（`AgentHistoryModel.hiddenSessionIDs`）。
- **聊天**：整段一个 Metal 文档（`ConsoleChatFeed` + `AgentTranscriptMetalMessages`，markdown-core 画；几条消息的字能一起选，
  卡片、附件、你的消息下面那一行是嵌在文档里的原生视图；一打开交最近 400 条，往上翻再往前接；`ConsoleChatDocumentTests`、
  `ConsoleChatScrollTests`），计划卡片里的字是按内容定高的 Metal 文档（`MarkdownDocument(fitsContent:)`），记录与输入框最宽 760pt 居中；附件图片直接画缩略图（不放大小图），其他文件
  一枚卡片，点开用默认 App；输入框能拖入、选附件。计划卡片标题旁是处理进度，每项一行「详情」在左、「其他 / 跳过 / 批准」
  在右，有争议的项不给批准（下面一行说明，Claude 解除后批准回来）；带选项的项在摘要下面竖排一个选项一个整宽按钮（标题 + 一行后果，建议的那个强调色带「建议」，按下即定，
  选过之后只留「选了「…」」一行），选项最后一行是「其他」（自己写怎么处理，写过之后只留「你的答复」），右边只剩「跳过」；
  同一项只能处理一次，同一份计划再发一次时老卡片作废。
- 界面画廊：`make gallery GALLERY_FILTER=控制台`（假聊天、不起 Claude；`CodeTabConsoles.catalog` 换掉真的列表：测试宿主和
  正式版共用偏好）。
- **只有一个「＋」**：列表顶上那个「＋」是新会话；新建控制台在「≡」菜单里（「新建控制台…」），起始页上也有一个链接。
  控制台那一组的组名右边不再放「＋」。

## 5a. 通知与手机

- **Mac 的系统通知**（`ConsoleNotifier`）：`ConsoleChatHub.attention` 是最近一件要你注意的事（`notify`、新的计划卡片、权限确认），
  `seq` 是那条记录创建时的版本号。比上次见过的大就发一条（标题 = 控制台名，副标题 = 哪一类事），你正看着那个控制台
  （App 在前台、Code 窗口右边是它）时不发；同一个控制台后来的顶掉先前的。点通知回到那个控制台。全 App 只有一个通知
  delegate（`TerminalAttentionCenter`），点击经 `consoleKey` 转回来。
- **远控链路**（能力 `consoles`，消息 66 / 67 / 68，`RemoteConsoles.swift`；发之前都看对方的能力，老版本不认会断开）：
  Mac 在会话列表之后推控制台列表（名字、状态、版本号、等你处理的个数、`attention`），一样的不重发；设备看到某个控制台的
  版本号变了就请求 `history since <版本号>`，回复里只有变了的记录（`ConsoleChatHub.remoteHistory`：每条记着自己最后一次变化时
  的版本，被清空过或 `since` 比这次启动还旧就整份重来，一次最多 300 条 / 1.5 MB，更早的标 `hasEarlier`）。版本号从这次启动的
  毫秒时间起算，Mac 重启后一定比以前大。发消息（可带附件，每个 ≤ 3 MB）、按卡片、答权限、起停都是请求，Mac 那边照本机界面的
  同一个入口办。门禁是「允许打开本机终端」，没打开时列表是空的、请求回错误。远控进程里只转发：列表经 XPC 的
  `RemoteHostAgentSessions.consoles` 交过去，请求经 `RemoteHostAppRequest.consoleRequest` 转回 App 办。
- **iOS**：Code 页上配对的 Mac 那台，列表最顶上一组「控制台」（列表读出来之前也在），点一个在详情里看聊天、批卡片、答权限、
  起停、发文字和照片 / 文件（照片转 JPEG、长边 2048）。顶栏的「终端」换掉聊天、接入 Mac 上那个 shell：列表里每个在跑的控制台带着
  它的会话 id（`RemoteConsoleInfo.terminal`），设备照接管普通终端的办法接（`ClaudeHistoryTab.openConsoleTerminal`，
  `TermTab(remote:)`），Mac 那边它不在 `TerminalSessionRegistry` 里（不进会话列表，接管全部终端时不带走），接入时由
  `RemoteRegistrySessions.consoleTerminal` 按 id 找（`ConsoleRemote.terminalSession`，同列表的门禁）。接着的时候 Mac 上那个终端
  钉成手机的尺寸，关掉「终端」、换控制台、回到列表就断开。Claude 还没连上聊天时（刚启动、重新启动——包括提示条上的「更新桥接」）自动打开终端，
  让你在终端里确认开发中的 channel，连上聊天后自动开的终端收掉、回到聊天（`ClaudeHistoryTab.followConsoleStartup`，
  规则 `RemoteConsoleInfo.terminalAwaitingClaude`；你自己开着的终端不收）。关掉之后提示条上还有「打开终端」。这之前的 Mac 不报 `terminal`，没有这个开关。看着的控制台算「在看」，别的来了要你处理的事发本地
  通知（`MobileConsoleNotifier`：同一条记录的版本号变大不算新的，第一次见到的从现在算起；点了切到 Code 页上那台 Mac、选中它）。
  iOS 的通知 delegate 仍只有 `TerminalNotificationRouter` 一个，控制台的通知在前台也出横幅。
- **离开 App 也要提醒**：uTerm 没有推送（要服务器上放团队的 APNs 钥匙，中继是用户自建的），iOS 被挂起后就收不到，回来连上时只补
  最近的一件。需要的话在控制台的编辑表单里打开「推送到手机」：启动命令带上 Claude Code 的 `--remote-control '<名字>'`，Claude
  会话里就有 PushNotification 工具（经 Claude 的 App 推送，要登录 claude.ai）。桥接的说明让 Claude 在要你决定的时候顺带调它一次。

## 6. 接公司 IM（预留）

`scripts/uterm-console-bridge` 里线路是可换的：`UTermTransport`（本机聊天，已实现）与 `IMTransport`（`UTERM_CONSOLE_TRANSPORT=im`，
现在只报「预留、未实现」，桥接照常起、工具调用报错）。接 IM 时实现同样四个方法（`hello` / `poll` / `post` / `fetch`），按
维护者私有的 IM 接入设计：bridge 主动连出去（不要公网入口）、按发送者 ID 白名单与配对、卡片回调映射成 `plan_action`、
离线排队放在 IM 服务端、文件走 IM 的上传下载接口。线格式（事件、投递的字段）两条线路一样，App 侧不用改。

## 7. 测试

- `ConsoleWireTests` / `ConsoleLaunchCommandTests` / `ConsoleInboxTests`：线格式的键名、门禁分组、命令拼法与注入、队列。
- `ConsoleChatHubTests`：状态机全路径（含改 / 撤回的三种情况），加经 `ConsoleChatService.handle` 的 fd 读写。
- `make check-cli` 里的 `scripts/uterm-console-bridge-selftest.py`：MCP 握手、工具、fd、入站图片与文件、计划动作、权限转发、
  拒发状态文件、IM 线路报错、`compact` 等到这一轮结束才交、改 / 撤回攒着的消息与已交出去的通知。
- 真桥接 × 真沙盒（默认跳过）：测试宿主起服务，沙盒外的驱动脚本扮演 Claude Code 拉起真桥接。两边同时跑：

  ```sh
  python3 scripts/tests/console-bridge-live-driver.py &
  TEST_RUNNER_UTERM_CONSOLE_LIVE=1 xcodebuild test-without-building -project uTerm.xcodeproj -scheme uTerm \
      -destination 'platform=macOS' -derivedDataPath build/DerivedData -only-testing:uTermTests/ConsoleLiveBridgeTests
  ```

- `ConsoleChatScrollTests`：往回翻时文档高度不变（滚动条不跳）。
- `ConsoleCodeTabTests`：Code 窗口里选中控制台、回到会话、删除后的去处、历史列表藏掉控制台的会话。
- `RemoteConsoleTests`：远控线格式、增量同步的版本号规则、列表的「等你处理」与 `attention`、真客户端对真服务端走一遍
  （含 `ConsoleRemoteChat`）；`ConsoleRemoteChatTests`：设备一侧的合并、同步、操作字段、附件缓存。
- iOS `MobileConsoleTests`：本地通知只发新的一件、看着时不发、点击打开；选控制台与选记录互斥；照片编码。
- 界面：`make gallery GALLERY_FILTER=控制台`（`uTermTests/Support/UICatalog/UICatalog+Console.swift`）。

## 8. 已知限制

- **channel 只在 `claude` 命令行里有**，自建的 channel 要 `--dangerously-load-development-channels`，每次启动都要在终端里确认；
  research preview，接口可能变。
- 权限确认在终端先答了，聊天里的卡片不会自动收起（见 §4）。
- 本地配置里留一份休眠桥接（见 §2「启动时登记休眠桥接」）：删除控制台不会去掉它（沙盒里的 App 改不了
  `~/.claude.json`），要清的话在那个目录里 `claude mcp remove --scope local uterm-console`。它在普通会话里只是一个没有工具的
  MCP 服务。
- 桥接只回老协议版本（见脚本里 `KNOWN_PROTOCOL_VERSIONS` 的注释）：协商成新版本时 Claude Code 不注册 channel。
- 真的 `claude` + 开发中 channel 的整条路需要人在终端里点确认，自动化测试只覆盖到桥接为止（§7 的端到端用驱动脚本扮演 Claude Code）。
- 手机上更早的记录（超过一页）在 Mac 上看。
- 手机的通知只在和 Mac 连着时有（见 §5a）；Mac 控制 Mac 的窗口里还没有控制台的界面（`ConsoleRemoteChat` 是共享的，加界面不用改协议）。
