# Code 里的会话（维护者说明）

这台 Mac 上的 bot 和 iPhone 在 Code 里开的 Claude Code、Codex 会话不经终端：由常驻的执行程序 `agentd` 跑着，uTerm 收结构化的消息，
用和历史记录同一套画法显示，审批用和 bot 同一张卡片。会话还能把活派给别的会话（另一种工具、另一个模型）。

Mac 上的 Code 窗口（会话列表、历史浏览、新会话页）已经换成 Tolo（[`tolo-embed.md`](tolo-embed.md)）。Mac 上留下的界面只有 bot 窗口
（[`bots.md`](bots.md)），在里面看得到 bot 派出的任务。不是 bot 的会话的通知，在 Mac 上点了只给说明（`OldSessionNotice`）。

包里一定带着 `agentd`：没有它构建失败，见「构建」。
SSH 主机的会话由主机上的 `agentd` 跑，见 [`agent-ssh.md`](agent-ssh.md)。
Antigravity 要 `agentd` 有 `antigravity` 这项能力（`AgentdHost.runs`），没有就跑不了，新会话页上说明；派任务、当 bot、接任务要 `antigravityTools`。它没有只读的审批方式。
iPhone 用的也是这台 Mac 上的 `agentd`，见「远程」。

Code 不再把会话跑在终端里，也没有退路和开关：跑不了的写明原因，给一个「打开终端」，开的是普通终端，不替用户打命令
（`ClaudeHistoryTab.openTerminal`）。终端里自己敲 `claude`、`codex` 照常。旧版留下的会话见「旧版留在终端里的会话」。

## 界面（iPhone 的 Code 页；bot 窗口只有任务和右侧面板这部分）

- 侧栏按 Project（工作目录，就是历史列表的默认分组）放会话和历史，不另起一组：跑着的会话在它那份记录的那一行上，
  新会话在那一组最上面。
- 派出的任务缩进在主会话下面，行尾写工具与状态。主会话没在 `agentd` 里的（它重启过），放在主会话的记录下面；
  记录也找不到的，自己占一行。任务自己的记录不在历史里重复出现。
- 打开一份记录，下面就是输入框，说一句就续接。说第一句话时才真的起，没说过话的新会话离开就不留。
- 右边：派活的地方是任务卡，等用户处理的审批与提问在最下面，任务的也在主会话里显示，写明是哪个任务。
  任务的结果送回来时只写一句「任务结果已送回」（`AgentdReport` 按 `agentd` 写的开头认）。
- 输入框里选模型、推理强度和审批方式（`AgentdTurnOptions`），从下一句起生效。审批方式见下面「先用哪种审批方式」。
  能选哪几档强度由模型定。按钮上总是写实际的模型和强度，见「实际用哪个模型」。
- 计划模式：只查看、写计划，用户同意了才动手，同意之后自动关掉，照原来的审批方式做。期间只能派只读的任务。Codex 写完计划就停下，
  下面给一个「照计划做」。旧的 `agentd`（没有 `turnOptions`）不给选；已经选了的不发出去，免得当成普通的一轮动手。
- 正忙时说的话排着，这一轮结束后一条一轮接着发，说法和按钮同 bot：「插进这一轮」（停在审批上时不能按）、「打断」（停下这一轮，马上发
  第一条）、「撤回」（放回输入框）。停止等于打断：有排着的会接着发。任务的队由 `agentd` 自己管，没有这几个按钮。

### 实际用哪个模型

按钮和菜单里不写「默认」「自动」这类占位（2026-12-27 用户定），写实际的（`AgentModelShown`，手机同一份）。都是问编码工具，不调用模型：

| | 没跑过时（`model.defaults`） | 跑起来之后（`turn.model`、`inUse`） |
|---|---|---|
| Claude Code | `get_settings` 里的 `applied`：托管、项目、用户设置和环境变量的先后由它自己算 | 每轮开始再问一次；回答里写的模型为准，中途自己换了也看得到 |
| Codex | `config/read`（带目录）、`model/list`；续接的用 `thread/read` | `thread/start`、`thread/resume` 的答复，`thread/settings/updated`、`model/rerouted` |
| Antigravity | 没有不开会话的问法：开一个空会话看一次，记到它更新为止。用 `--gemini-dir` 把这个会话放进临时目录，看完删掉，不进用户的历史。ACP 不看它的 `settings.json` | 会话的 `configOptions` |

- 只取模型和强度两项。`agentd` 记着答案，设置文件变了、过了两分钟才再问，所以切换会话、回到 App、一轮结束都可以问一遍。
- 没选 = `options.model` 为 nil，显示不会把它变成固定的选择。设置改了，没选过的会话下一轮就跟着变（`followSettings`）；菜单第一项「跟随 CLI 设置（…）」取消选择。
- **从记录接着聊**：Claude Code、Codex 沿用那个会话自己的模型，不看现在的设置，菜单第一项写「沿用这个会话的模型（…）」。选过再取消就改成跟着设置。
- 实际用的和要的不一样（用量到了上限之类）：写实际的，前面一个橙点，悬停说明写本来该用哪个。
- 问不到写「未取得模型」，点开能自己选：`agentd` 是旧的、SSH 主机还没连上、编码工具没登录或太旧（Claude Code 没有 `get_settings`）、bot 还没选目录。
- 换模型、换强度不重开 Claude 的进程（`set_model`、`apply_flag_settings`）：重开会把后台的活一起停掉。
  「完全访问」可能被组织关掉，Claude Code 每次都拒绝；后台有活时照它原来的方式继续问，不为了换过去重开。
- 选了「完全访问」、Auto 而 Claude Code 没照做：按钮写实际的那种（`effectiveApproval`），菜单里说是它的设置或组织关掉的。用户选的照旧存着，不替他改设置。

### 先用哪种审批方式

`.ai` 在界面上叫 Auto，各语言不翻译，菜单里跟一句「由 AI 判断哪些可以直接执行」。Claude Code 是它的 auto 模式；Codex 是工作区沙盒加 `auto_review`：
沙盒里的直接做，要出沙盒的先由它的审核模型看；Antigravity 是它自己的 Auto。

`CodeTabChatHost.startingApproval`，新会话、从记录续接都走它：

1. 这个项目上次选的（`AgentApprovalChoices`，按机器、工具、目录记，只存本机）。「完全访问」不记，每次都要用户自己选。
2. 用户在终端里运行这个工具时的缺省：`approval.defaults`，先读用户自己的设置，没设过用工具的缺省。
3. 都不知道就「每次询问」。

只问连着的 `agentd`，不为了问这个去连：在 SSH 主机上连接意味着放一份执行程序上去。所以第一次在一台主机上聊天时是「每次询问」。
换好的显示在输入框里，用户看得到；任务沿用主会话的。

### 独立于 uTerm 运行

`agentd` 登记成系统的后台项目（`DetachedJob`、`AgentdLauncher`，在 `uTermShellAgent`），不算在 uTerm 名下。

- **为什么不能只 `setsid`**：那样仍和 App 同组（coalition）。App 退出后图标留在程序坞，在上面点「停止在后台运行」或「强制退出」，系统把整组一起结束。
  临时登记的 launchd 任务也不行：强制退出时，App 登记过、又不在「登录项与扩展」里的一并清掉。终端的 holder 目前还是 `setsid`，强制退出会一起结束。
- **登记**：`~/Library/LaunchAgents/<bundle id>.agentd.plist`，没有 `RunAtLoad`，登录时不运行。内容变了（换了路径）才重写，而且只在它没在跑时。
  不用 `SMAppService`：沙盒 App 登记不了不带沙盒的程序；同一个 bundle id 有两份 App 时会指错；更新要先注销，会打断正在跑的。
- **环境**：launchd 直接起 `agentd login <shell> …`，它自己从登录 shell 读环境再接着跑，登记文件里只有 `TERM`、`LANG` 这类不变的。
- **权限**：程序在 App 包里、同一个团队签名，系统按所在的包算在 uTerm 名下（桌面文件夹实测不再问）。所以不能拷到包外面去跑。
- **只有一个**：起之前看任务有没有在跑、`agentd.sock.lock` 有没有被占着；`agentd` 自己也凭这把锁拒绝第二个。
- **登记不成**（用户在「登录项与扩展」里关掉了）：退回 `setsid` 的方式，会话照常能用，设置里写明强制退出会连它一起结束。用户关掉时，系统可能马上结束正在跑的。
- **换新**：同「旧的先用着」，空下来才换。从旧版换过来的那一次，旧的一份仍是没有独立的。
- **停下**：「设置 › 终端 › 后台程序」，或退出时选「全部结束并退出」。先请它收尾，再结束名下还在的（`ProcessTree`）：独立的按组找，脱离了父进程的也找得到。
- **意外退出**：App 开着就重新拉起，bot 的聊天里说一声；十分钟里三次就不再自己拉（`AgentdHost.exitLimit`），等用户点。App 没开着时不拉：会话在它内存里，要 App 才接得回来。
- **没人连着**：空闲 10 分钟自己退出；开了自动运行、排着定时的会话不算空闲。App 删掉后做完手上的就退，不等定时。登记文件会留下，不会自己运行；设置里能「从登录项中移除」。
- 注销、关机、重启时系统结束它。不会开机自启：打开 uTerm 后 bot 的定时才继续，错过的在聊天里说一声。

改了这一块跑 `scripts/agentd-detached-check.sh`（加 `--launchd` 会临时登记一个任务，不进「登录项与扩展」）。

### 自己接着做

Claude Code 在后台任务做完、定好的时间到了时会自己开始一轮（`AgentdAuto`，能力名 `autoRun`）。Codex、Antigravity 没有。

- 后台任务：所有 Claude 会话都等，输入框上面写着在等几个。它在跑时结束会话要先问。
- 定时、循环：只有开了自动运行的 bot 有，见 [`bots.md`](bots.md)。普通会话里没有这些工具，不会答应了却不做。
- 自己开始的一轮前面有一句说明（`AgentSessionText.notice`）。审批照常等用户。

### 本会话都允许

审批卡上多一个按钮，写着会放行什么。只有 `agentd` 说了（`request.session` 不空）才有：Claude Code 是它自己建议的规则（`Bash(npm run *)`，
可能比眼前这一条宽，所以要写出来；长得写不全的不给选），Codex 是同一目录下一模一样的命令，或者同几个文件。

记在 `agentd` 的内存里，会话关掉就没了，不写进用户的设置文件。它自己的子代理也算在内，派出的任务不算。用户规则写明要问的、安全检查拦下的，`agentd` 不给这个选项，照样每次问。答 `acceptForSession`；没说会放行什么时只答 `accept`。
bot 的聊天里同一张卡（`AgentApprovalCard`、`MobilePermissionCard`），手机上经 `RemoteConsoleRequest.option` 交给 Mac；旧版 Mac 不给 `sessionScope`，就没有按钮。

### 退回计划

Claude Code 的计划卡下面能写要改哪里，随拒绝一起交过去（`feedback`）。Codex 写完计划就停下，直接接着说就行。

### 自动重试

编码工具连不上模型时会自己再试，期间没有内容。`turn.retrying` 到了就把「思考」那一行换成「正在重试 2/10 · 原因」，有了新内容或者这一轮结束就收掉。
原因是编码工具的原话。

### Codex 的命令

`/review`（后面可以写要看什么）、`/compact` 由 `agentd` 认，当成一轮；不能带附件，正忙时排着、不能插进这一轮。打了 `/` 时输入框上面列出来（`AgentdCommand`）。Claude Code 的命令它自己认，照原样发。

### 上下文

侧栏底部的上下文，正在 Code 里跑的会话用 `agentd` 报的（`transcript.tokenUsage.contextWindow` → `AgentdSession.contextUsage`），其余从记录里读。
记录还没列出来时也有，Claude Code 的记录不写窗口多大时借它的来算百分比。Claude Code 做完一轮才说窗口多大，做到一半时数取记录里的（`AgentLiveContext`）。

### 过程收起来

一轮的思考、工具调用不逐行摊开（2026-12-27 用户定「收起式」）。会话、bot 右边的过程、派出的任务、历史记录同一套；侧栏的 Agent、控制台的聊天不收（`AgentTranscriptFeed.foldsProcess`）。

- **一轮结束**：整个过程连同中间说的话收成一行「处理了 1 分 42 秒 ›」，有出错的在同一行接红字，最后的回答留在外面。排法在 `AgentTranscriptLayout.buildFolded`。
- **进行中**：话照常显示，做完的几步并成一句；正在跑的命令、子代理、思考各占一行，在最后那个槽里（`AgentLiveWork` / `AgentLiveRows`）。
- 历史记录没有「一轮」的记号，按提问分，用时按记录里的时间算；最后停在一步上的不说「处理了」。
- 收着的一行是文档里的行内图，几千轮也便宜；展开的内容是嵌进来的一个槽（`AgentProcessSteps`），先给最后 80 步。展开了哪些存在 `AgentProcessState` 和文档里，不在视图里：滚远了、刷新了都不收回去。
- 行首只有状态图标，用时靠右。工具名经 `AgentToolPresentation` 换成动作词，新工具要加进对照表，不然露英文。MCP 工具按 `presentation` 写成「服务 · 工具」，不按名字猜它是搜索还是读取。

**子代理**（`AgentRun`）：Claude Code 的由 `agentd` 的 `background.updated` 报，一轮结束后也收得到；Antigravity 的从这一轮的内容里认；Codex 只有状态，没有内部步骤；派给别的会话的任务也画成同一个样子。
五种状态：运行、等审批、完成、失败、中断。等审批的点一下跳到那张卡（审批只在卡上答）。没有的数据不显示，不猜。

**常驻条**（`AgentBackgroundBar`、`AgentdSession.backgroundRuns`）：后台还有活时贴在输入框上面，点批准、答问题、发消息开始了新的一轮也一直在。之前留下的在条里，
这一轮新开的（含放到后台的命令）在过程里，结束后归进条里；同一个只出现在一处。做完的拿掉，停了、失败的留到用户再说话。独立的一块，不要它时去掉用它的那一行。手机上看 bot 时，内容由 Mac 随 bot 列表发来（`RemoteConsoleInfo.runs`），旧版 Mac 不发就没有。

`AgentProcessCostTests` 量它有多贵：长会话里多做一步的开销不跟着整篇走。

### 右侧面板与会话总览

会话、bot、记录的顶栏右上角有个开关，打开右侧面板（2026-12-27 用户选的样式，同日改成标签页）。最前面固定是「会话」；bot 先带着「过程」；打开的任务、子代理、别的会话、文件各占一个标签。
标签怎么开关在 `CodePanelTabs.swift`，存取和宽度在 `CodePanelModel`，怎么认、怎么打开在 `CodeTabModel+Panel.swift`，界面在 `CodePanel*.swift`：

- **在旁边打开**：点过程里、任务条里的子代理和任务，点「会话」里的任务，都开在右边，中间不动（`openBeside`）。左侧栏里点任务，中间切到派它的会话或 bot（`showTask`）。点别的主会话是换正在做的事，换中间；右键能开在右边。右边能「在中间打开」。
- 右边的会话和中间的是同一个 `AgentdSession`：草稿、审批是一份，两边各点一下只交一次。没跑着的看记录，说一句就接上。
- 子代理没有输入框，等它批准的卡在下面。Claude Code 的看完整记录；Codex 的子代理拿不到内部步骤，只写已有的状态。
- 后台命令、工作流的标签（`AgentRunOutputView`）写命令、什么时候开始、跑了多久、输出的末尾一段。`agentd` 只报名称和状态，命令和输出文件从 Claude Code 自己的会话记录里找
  （`AgentRunLaunch`，只读它给这个任务写的 `tasks/<编号>.output`）；看着的时候两秒读一次末尾 32 KB，变了只重画输出那一块。没有输出、文件清理掉了、Codex 不提供的都写明。
  命令和输出里像密钥、令牌、密码的显示时遮住（`AgentSecretMask`）。
- 顶栏只有一个开关（`CodePanelToggle`）；「过程」从面板的标签或「＋」打开。
- 在跑的转圈是灰的（`UD.text2`），只有等用户处理的用强调色。
- 对话至少留 380；放不下最窄的面板（280）时浮在对话上面，Esc、点外面收起，对话和输入框不动。浮层的开关不记，窗口一窄不会自己盖上来。
- 标签按机器加项目（或 bot）分开存在本机（`CodePanelArchive`），换过去、重开都还在。会话按「工具:会话 ID」、任务按任务编号认；连上了、列表读完了还找不到的安静去掉。文件重开后用到才读，关标签时先存。
- **没选中的不画**，只留 `CodePanelItemState`：滚到哪、展开了哪些、读着的记录。新加一种标签时也要这样，`CodePanelTests` 量着开 10 个和开 1 个的开销。
- ⌃Tab、⌃⇧Tab 切换；焦点在面板里时 ⌘W 只关标签，「会话」关不掉，也不关窗口。

「会话」列同一个项目的，或者这个 bot 的（`AgentOverviewScope`），列什么、怎么分组见下面「列什么」。手机上是同一份列表（`MobileAgentOverviewButton`）。

- **等你处理**：等批准、等回答、计划写好了、会话出错。出错的也能标已解决，不然会一直占着。
- **一句话进展、改了几个文件**只有 `agentd` 里的会话有；历史记录没有就不写，行高不变。不为它读完整的记录。
- **未读**：`agentd` 里的会话有新结果、还没打开看过。起点是第一次用到这个功能的时候，之前的都算看过。
- **已解决**：标的时候记下时间，之后又有动静就不算了。两样都按「工具:会话 ID」存在这台设备（`AgentOverviewMarks`），不同步，不动会话本身。
- **不跟着出字重算**：列表只看 `AgentSessionDigest.status`，换了状态才变；进展至多每秒换一次，只有那一行在看。分组变了等 0.4 秒再挪，鼠标停在列表上时不挪。

面板和对话并排时宽度要写死（`CodePanelContainer`）：交给 `HStack` 分的话，每次布局要把整个对话多量几遍，切换会话慢约 20 毫秒。

**列什么**（`AgentOverview`）：一个项目的会话，或者一个 bot 派出的任务；连同它们的子代理、工作流、后台命令（`AgentdSession.listedRuns`），各占一行。

- 分组：等你处理、运行中、最近结束、空闲、已解决。「最近结束」是自己归进去的：做完、失败、停止、中断的任务和子代理都在，先出 6 条。
  「已解决」是用户收起来的，只有会话和任务能标；子代理、后台命令不用标，旧的自己让位。
- 归属：谁派出的在同一组里就缩进跟在它下面（`parentId`）。Claude Code 不单独报工作流里的子代理，只在工作流那一行写当前步骤。
- 数量同一份：bot 的任务条、标题「在等 N 个」、列表的「运行中」、手机上的都数 `AgentdSession.chatRuns`。普通会话的任务条不含这一轮里新开的，它们在过程里。
- 重开还在：结束了的按会话记在 `agent-runs.json`（`AgentRunLedger`，每个会话 40 条、60 个会话），只记它们自己报过的结果。在跑时丢了的不补。

**点卡片之后的那句话**（`AgentSentText`）：交给会话的是给模型看的格式（`[plan-action] …`），界面上换成「已批准：…」。原文不变，右键能拷，Mac 上悬停能看；
找得到卡片的点了跳过去，找不到的展开看原文。只认和 `BotPrompt`、`ConsoleWire.planAnswerText` 写的完全一样的，改那边的格式要同时改这里（测试用真正写它的代码造原文）。

## 附件

拖入、粘贴、选文件（手机上是照片、文件、剪贴板），规则在 `AgentdAttachments.swift`。

- 内容经协议传（`attachment.add`，一次 512 KB），所以本机、SSH 主机、经远控链路都是同一条路。存在 `agentd` 的 `attachments/` 里，
  只有当前用户能进，30 天后删。
- 一条最多 10 个，单个上限 50 MB；从手机发是 3 MB（同 bot）。文件夹、太大、读不出的不收，说明原因，整条不发。
- PNG、JPEG、GIF、WebP 直接给工具看；HEIC、TIFF、BMP、AVIF 先换成 JPEG；别的给文件的路径。音频、视频能发，但输入框上面会说明
  工具只收得到位置。
- 会话读自己收到的附件不来问（由 `agentd` 放行，只认完全相同的路径）。
- 插话时附件只能给路径。任务也是。

## 通知

等批准、提问、一轮做完（或出错）时发系统通知，权限和 bot 用同一份，没有另外的开关。

- 有没有要说的由 `AgentdHost.attentions` 算：审批、提问每张一件，做完了一件；自己停下的、还有排着的不算做完；任务要批准的算在主会话上；
  bot 的在它自己的聊天里报。同一件只说一次，第一次连上时已经在的不说，断开期间错过的连上时补。
- Mac：`AgentChatNotifier`，本机和连着的 SSH 主机的都有。App 在前台、右边正是它时不发。点通知打开那台主机的 Code，切到它。
- iPhone：随 66 号消息（`RemoteConsolesUpdate.chats`）推来，和 bot 一样由 `MobileConsoleNotifier` 发本地通知。只在和 Mac 连着时
  收得到，没有推送；不用先打开 Code 页。Mac 上的 SSH 主机的不推；手机直连的主机由手机自己发（`AgentdSSHHost.didMake`），同样只在连着时有。
- uTerm 退出后会话照跑，但没有谁发通知。

## 组成

| 文件 | 职责 | 平台 |
|---|---|---|
| `uTerm/Features/AgentSession/AgentdWire.swift` | 线格式：请求、事件、会话与任务的样子、审批的答复；核对协议版本与序号 | 共享 |
| `AgentdAuto.swift` | 自己接着做的样子与说法；每个项目上次选的审批方式 | 共享 |
| `AgentdTranscript.swift` | 一轮的快照 → `AgentTranscriptItem` | 共享 |
| `AgentdConnection.swift` | socket 读写、切行、请求与答复配对（`AgentdClient`） | 共享 |
| `AgentdHost.swift` | 整个 App 一份：一条连接、全部会话、断线重连、模型列表 | 共享 |
| `AgentdSession.swift` | 一个会话在界面上的样子：说话、审批、停止、之前的记录 | 共享 |
| `AgentdSessionFeed.swift` | 会话文档的数据源（`AgentTranscriptChatFeed`） | 共享 |
| `AgentdAttachments.swift` | 附件的规则、换格式、分块上传 | 共享 |
| `AgentChatNotifier.swift` | 系统通知 | mac |
| `AgentdReport.swift` | 认出送回来的任务结果、一次调用派出了哪个任务 | 共享 |
| `AgentSessionWriters.swift` | 同一个会话只有一边在写；跑过的会话 ID（`AgentChatLedger`） | 共享 |
| `uTerm/Features/ClaudeHistory/Views/CodeTabModel+Chat.swift` | bot 窗口里的会话和任务：续接、结束、任务放在哪 | mac |
| `uTerm/Features/AgentSession/Views/AgentdSessionView.swift` | 界面 | mac |
| `uTermShellAgent/ShellAgentServer.swift`（`openAgentd`） | 在沙盒外连上或拉起 `agentd` | mac |
| `Remote/AgentdRelay.swift` / `Remote/AgentdRemoteLink.swift` / `Remote/AgentdRelayCodec.swift` | 远程：Mac 这头 / 设备这头 / 流的格式 | mac / 共享 / 共享 |
| `Overview/` | 会话总览：每个会话的摘要、分组、看过和已解决、列表 | 共享 |
| `AgentChatPlacement.swift` | 会话与任务在列表里放哪、提问选了什么 | 共享 |
| `uTermMobile/Screens/Workspace/MobileAgentSessionView.swift`、`ClaudeHistoryTab+Chats.swift` | 手机上的界面 | iOS |
| `scripts/build-agentd.sh` | 准备要嵌进包里的 `agentd` | — |
| `scripts/agentd/contract.json`、`coverage.json`，`scripts/check-agentd-coverage.py` | `agentd` 的协议清单、每一项接没接的登记表、核对 | — |

## 构建

`agentd` 的源码不在本仓库，二进制也不进版本库，构建前要先放好（`build/agentd/`）。三种办法：

```sh
scripts/build-agentd.sh --source <agent-core 源码目录>   # 有源码：现编，需要 Go
scripts/build-agentd.sh --from <目录>                    # 没有源码：用别人编好的一整套（对方的 build/agentd）
make build UTERM_AGENTD_SOURCE=<agent-core 源码目录>     # 每次构建前自己核对，源码变了才重编
```

自己写一个也行：说同一套协议（标准输入输出上逐行 JSON，版本 1，能力见 `AgentdWire`），按同样的文件名放成一套，用 `--from`。
脚本会核对它起得来、协议和版本对得上；它报得出协议清单（`agentd contract`）的，还要和登记的一致，见「能力登记」。

「Embed Shell Agent」构建阶段把 `build/agentd/uterm-agentd`（或构建设置 `UTERM_AGENTD` 指的文件）放进 `Contents/Helpers/`，
用和 App 同一个身份签名，SSH 主机用的几份放进资源目录；iPhone 包只带后者。缺了任何一样都在这里报错停下，不出没有它的包。
`make clean` 会清掉它，要重新放。

## 进程

- 整台 Mac 一个 `agentd`，在 `~/Library/Application Support/uTerm/agentd`：`agentd.sock`（协议）、`agentd.sock.tools`（派活工具）、
  `tasks/`（任务记录）、`worktrees/`（任务的 worktree）、`agentd.log`。目录只有当前用户能进。
- 主程序在沙盒里，由 `uTermShellAgent` 连上；没在跑就拉起来，只有主程序能要（核对调用方签名）。经登录 shell 起，要的是用户的
  `PATH` 和环境；路径走环境变量，不拼进命令。
- 会话属于 `agentd`，不属于标签页或 App：关标签页、退出 uTerm 都不打断，下次打开再接回来（`AgentdHost.reconcile`）。
  没有连接、也没有在跑的活 10 分钟后它自己退出（等审批的算在跑）；App 更新之后，下次拉起的就是新包里的那一份。
- App 更新后连上的可能还是旧的一份，它不认识的参数会被悄悄忽略。`ready` 的 `capabilities` 说它有哪些后加的能力；bot 开会话前核对
  `hostTools`（`AgentdClient.requireHostTools`），没有就说明原因，不开。普通会话照常，只是少 `queue` 时正忙不能说话，少 `attachments` 时
  不能带附件（加的时候说明原因）。
- `agentd` 重启过：正跑着的那一轮标成没完成，下次说话时按会话 ID 续接；没做完的任务标成「已中断」。
- 测试不碰用户的 `agentd`：测试宿主里不连（`CodeTabChatHost.live`），跑真工具的用例自己起一份（`IsolatedAgentd`）。

## 能力登记

`agentd` 多给一个事件或字段，App 不认识也不会出错，只是用户看不到。所以它给的每一项都登记在 `scripts/agentd/coverage.json`，归一类：

- `wired`：已接。源码里要找得到。
- `todo`：还没接，写明用户因此少了什么。`scripts/check-agentd-coverage.py --list` 列出全部。
- `skip`：不接，写明原因。

`make check-agentd` 核对，`make build` 和各个测试目标先跑它。没登记的、登记为已接却没用到的、清单里已经没有的都报错。
远控设备另经 `AgentdRelay.methods` 放行：Mac 上接了而那里没放行的，也要放行或写明原因。

换上协议有变化的 `agentd` 时，`scripts/build-agentd.sh` 会停下并列出差别。照着做：

```sh
scripts/check-agentd-coverage.py --update build/agentd-contract.json   # 换清单，再报出要登记的每一项
```

接上一项 `todo` 时，把它移到 `wired`，同一个提交里改。运行中收到不认识的事件，日志里留一条（分类 `agentd`）。

清单管不到的：工具名称、审批内容（`request.params`）由各个编码工具自己定；「已接」只说明用到了这个字段，画得对不对靠测试。

## 协议

每行一个 JSON。请求 `{protocolVersion, id, method, params}`，消息
`{protocolVersion, seq, type, requestId?, sessionId?, turnId?, taskId?, parentSessionId?, data?}`。当前版本 1。

| 请求 | 参数 |
|---|---|
| `session.new` / `session.resume` | `provider`、`directory`、`model?`、`approvalMode`、`dispatch`；续接另带 `nativeSessionId`；bot 另带 `tag`、`instructions`、`hostTools`、`onlyHostMcpServers`（见 [`bots.md`](bots.md)） |
| `session.list` / `session.get` / `session.close` | 后两个带 `sessionId` |
| `approval.defaults` | `provider`、`directory` |
| `session.auto` | `sessionId`、`autoRun`、`approvalMode` |
| `models.list` | `provider` |
| `turn.send` | `sessionId`、`prompt`、`model`、`approvalMode`（任务不带）、`attachments?`（编号）、`queue?`（正忙就排着，不带则拒绝） |
| `turn.cancel` | `sessionId`、`clearQueue?`（结束会话时带，不然接着发排着的） |
| `queue.remove` | `sessionId`、`messageId` |
| `attachment.add` | `name`、`size`、`offset`、`data`（base64）；第一块之后带 `attachmentId` |
| `turn.steer` | `sessionId`、`prompt` 或排着的 `messageId`：加进正在做的这一轮，收下了才答复 |
| `hostTool.respond` | `sessionId`、`callId`、`content`、`isError` |
| `approval.respond` | `sessionId`、`approvalId`、`response` |

消息：`ready`、`response`、`error`、`session.added`、`session.opened`、`session.closed`、`task.updated`、`turn.started`、`turn.updated`、`turn.retrying`、
`turn.finished`、`queue.updated`（总是完整的队）、`turn.steered`、`approval.requested`、`approval.expired`、`approval.resolved`、`hostTool.requested`、`hostTool.expired`。

- 版本不是 1、`seq` 不连续、不是合法 JSON：断开重连。少了一行，后面的状态就不可信。不认识的 `type` 跳过，留一条日志。
- `turn.updated` 是这一轮的完整快照，`parts` 按执行顺序，`id` 在各次快照里不变；对面每 50 毫秒最多发一份，来不及收的只留最新的。
- 重连：先 `session.list`，有过一轮的再 `session.get`；这期间到的事件攒着，接上之后再补。
- 接回来的那一轮，历史记录里多半已经有一部分：从用户说那句话的地方截掉记录，不显示两遍（`AgentdSession.readRecord`）。
- 审批没点允许的一律答拒绝。临时权限（Codex）只给这一轮。提问的答案是 `{问题 ID: {"answers": [选的或写的]}}`，跳过是空的。
- 任务的审批只能由用户答；任务的审批方式在派活时定下，不能改。

## 同一个会话只有一边在写

终端和 `agentd` 各写各的会把同一份记录写岔。

- **从记录续接之前**：先占住（`AgentSessionWriters.claim`），再查：旧版留在终端里还没退出的、Claude Code 自己登记着在跑的
  （`~/.claude/sessions`，旧版控制台和别的终端 App 里的都在），再看进程（`AgentSessionUseProbe`）。只在说第一句话时查，打开记录不查。
- **看进程**：一条只读的命令，本机、SSH 主机（Linux 看 `/proc`，macOS 用 `lsof`）是同一条，只看当前用户的 `codex`、`agy`、`claude`。
  带出来的只有进程号、终端、哪个 App、工作目录和会话文件的名字，不带命令行和内容。`agentd` 起的不算。
  - **确定**：进程正打开着这份记录写（Codex 从写第一句起一直开着，桌面版的后台服务也是），或者命令行里带着这个会话 ID、又没有
    开着别的会话。拦住，说明在哪里运行，字留在输入框里。
  - **可能**：有终端的同一种工具在同一个目录里跑着，看不出开着哪一份，而这份记录在它起来之后写过，或者它是用「接着旧会话」起的。
    先问用户（`AgentSessionUsePrompt`）。没有终端的 `agy` 打开着的也只算可能。bot 自己续接时不问，只认确定的。
- **经 Mac 续接**：由那台 Mac 查。看不准时回 `suspected`，设备问过用户再发一次，带上 `ignoreSuspectedUse`（不转给 `agentd`）。
- **认不出的**：看不出开着哪一份、又在别的目录里跑着的；没有权限看、没有 `ps` 的主机。反过来，用户在别的终端里自己续接 Code 里
  正在跑的会话，uTerm 也拦不住。
- 改了那条命令要跑 `scripts/agent-session-use-check.sh`（假的编码工具，在这台 Mac 和 Debian、Alpine 容器里跑）。

## 旧版留在终端里的会话

旧版的 Code 把会话跑在它自己的终端里，由保持进程留着，归属和布局里记着哪些终端是哪个会话（`HeldSessionLayout.codeTabs`、
iPhone 归档的 `codeTabs`）。升级后：

- 每个都接回成**普通终端标签页**，接的是同一个 shell，一个不丢。程序退出之后关掉即可。
- 那份归属只读、不再写。哪个终端是哪个会话另记在终端自己身上（`agentRun: CodeRunRecord`，Mac 在保持进程的归属里，iPhone 在归档的
  `Tab` 里），再重启几次也还记得。
- 它没退出，Code 里就不能接着那份记录写（`AgentSessionWriters.noteTerminal`，一台主机一份）。退出靠结束标记认；连上之后还会问一次
  前台进程，停在提示符上就算退出了；问不出来的当它还在跑。

## 远程

iPhone（配对的 Mac 的 Code 页）：看项目、会话和派出的任务，新开、续接、说话、停止、审批、回答提问。

- **设备上跑的是同一套** `AgentdHost` / `AgentdSession` / `AgentdSessionFeed`：远控链路上转的就是 `agentd` 自己的协议。
  `AgentdRemoteLink` 给 `AgentdHost` 一对本机 socket 的一头，另一头在链路上搬。
- **101 / 102 号消息**（`RemoteAgentLink.swift`，能力 `agent-sessions-3`）：`open` 开一条线，`send` 交几行，`poll` 等消息（最多挂 10 秒），
  `close`。只有请求和回复：App 与远控进程之间照原样转（`RemoteHostAppRequest.agentRequest`），设备收得慢时 Mac 自然攒着。
- **流量**（`AgentdRelayCodec.swift`）：同一轮的快照只留最新的，最快 200 毫秒一份，只发和上一份不同的那一段，再压缩。
- **Mac 这头**（`AgentdRelay`）一台设备一条线、一个 `agentd` 连接。门禁同本机终端（「允许打开本机终端」）。只放行会话用得到的方法和
  参数（`mcpServers` 之类能起任意程序的不放），bot 的会话不给也不许动。续接之前由 Mac 查有没有别处正写着，占住之后才转。
  设备 60 秒没来就收掉那条线，会话照旧跑。
- **新旧混用**：设备先看能力再发。旧的 Mac、没带执行程序的 Mac：只能看记录，新会话页上写明原因，能开终端的给「打开终端」；它的 Code
  里还在终端里跑着的，接管时就是普通终端。旧的设备：给它空的 63 号消息（它把会话都当普通终端），请 Mac 继续、新开（64）一律回绝，
  说明要更新这台设备。63–65 只留线格式（`RemoteCodeTabs.swift`）。
- 手机上 SSH 主机的 Code（直连或经 Mac）见 [`agent-ssh.md`](agent-ssh.md) 的「手机」。App 不在时没有推送；手机不在 Code 页时不连。

## 历史列表

编码工具把经 `agentd` 起的会话记成「程序调用的」（Claude Code 的 `entrypoint` 是 `sdk-cli`，Codex 的 `originator` 不是
命令行），历史列表本来不列；原来在命令行里开的 Claude Code 会话续接之后也会变成这样。所以跑过的会话 ID 记在
`DefaultsKey.codeChatSessions`（只存本机，最多 1000 个），列表照样列出来（`AgentHistoryModel.listedSessionIDs`）。
跨会话搜索还搜不到只在这里开过的会话。

## 测试

- `AgentdWireTests`、`AgentdSessionTests`、`CodeTabChatTests`：真 socket 接假的 `agentd`（`FakeAgentd`），不花额度。
- `AgentdRelayCodecTests`、`RemoteAgentSessionTests`（真客户端对真服务端）、`MobileAgentSessionTests`（手机，`FakeRemoteAgentd`）。
  `RemoteAgentLiveTests` 跑真的 Claude Code，默认跳过，`TEST_RUNNER_UTERM_AGENT_LINK_LIVE=1` 打开。
- `AgentdLiveTests`：经辅助程序拉起包里的 `agentd`，跑真的 Claude Code / Codex。默认跳过，
  `TEST_RUNNER_UTERM_AGENTD_LIVE=claude`（或 `codex`）打开，会花少量额度。
- `AgentdParityTests`：排队、插话、附件、通知。`RemoteAgentLiveTests` 也走真的看图、读文件、排队、插话。
- 画廊「Bot 窗口/本机_…」：主会话与任务、提问、排队与附件、断开。
