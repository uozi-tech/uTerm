# Code 里的聊天（维护者说明）

在 Code 里新建或继续这台 Mac 上的 Claude Code、Codex 会话时，可以不进终端：Agent 由一个叫 `agentd` 的执行程序跑着，
uTerm 收结构化的消息，用和历史记录同一套画法显示，审批用和控制台同一张卡片。

实验功能，默认关（设置 › 终端 › Code，`DefaultsKey.codeChatEnabled`）。只有本机的 Code 有；SSH 主机、镜像别的 Mac、iOS 都没有。
历史侧栏、终端里继续、控制台都照旧。

## 组成

| 文件 | 职责 | 平台 |
|---|---|---|
| `uTerm/Features/AgentSession/AgentdWire.swift` | 线格式：请求、事件、审批的答复；核对协议版本与序号 | 共享 |
| `AgentdTranscript.swift` | 一轮的快照 → `AgentTranscriptItem` | 共享 |
| `AgentdConnection.swift` | socket 读写、切行、请求与答复配对（`AgentdClient`） | 共享 |
| `AgentdSession.swift` | 一个聊天的状态机：连接、说话、审批、停止、断开、重连 | 共享 |
| `AgentdSessionFeed.swift` | 聊天文档的数据源（`AgentTranscriptChatFeed`） | 共享 |
| `AgentSessionWriters.swift` | 同一个会话只有一边在写；聊过的会话 ID（`AgentChatLedger`） | 共享 |
| `uTerm/Features/ClaudeHistory/Views/CodeTabModel+Chat.swift` | Code 标签页里开、续接、结束聊天 | mac |
| `uTerm/Features/AgentSession/Views/AgentdSessionView.swift` | 界面 | mac |
| `uTermShellAgent/ShellAgentServer.swift`（`openAgentd`） | 在沙盒外拉起 `agentd` | mac |
| `scripts/build-agentd.sh` | 准备要嵌进包里的 `agentd` | — |

## 构建

`agentd` 的源码不在本仓库，二进制也不进版本库。要带上它：

```sh
scripts/build-agentd.sh --source <agent-core 源码目录>   # 或 --binary <编好的 agentd>
make build
```

「Embed Shell Agent」构建阶段把 `build/agentd/uterm-agentd`（或构建设置 `UTERM_AGENTD` 指的文件）放进 `Contents/Helpers/`，
用和 App 同一个身份签名。没有这个文件时照常构建，设置项和入口都不出现（`AgentdHelper.isBundled`）。`make clean` 会清掉它。

## 进程

- 一个聊天一个 `agentd` 进程。主程序在沙盒里，由 `uTermShellAgent` 拉起，只有主程序能要（核对调用方签名）。
- 经登录 shell 起，要的是用户的 `PATH` 和环境。shell 的启动文件可能往标准输出写东西，会混进协议里，所以 shell 自己的
  标准流都接 `/dev/null`，socket 放在 3 号，换成 `agentd` 时才接到标准输入输出上。
- 没有单独的「关闭」请求：关掉 socket，它就取消手上的活、退出。uTerm 退出或崩溃也一样，所以聊天不像终端那样留着；
  之后从历史里续接。

## 协议

标准输入输出，每行一个 JSON。请求 `{protocolVersion, id, method, params}`，消息
`{protocolVersion, seq, type, requestId?, sessionId?, turnId?, data?}`。当前版本 1。

| 请求 | 参数 |
|---|---|
| `session.new` / `session.resume` | `provider`、`directory`、`model?`、`approvalMode`（一律 `ask`）；续接另带 `nativeSessionId` |
| `turn.send` | `sessionId`、`prompt` |
| `turn.cancel` | `sessionId` |
| `approval.respond` | `sessionId`、`approvalId`、`response` |

消息：`ready`、`response`、`error`、`session.opened`、`turn.updated`、`approval.requested`、`approval.expired`、`turn.finished`。

- 版本不是 1、`seq` 不连续、不是合法 JSON：断开。少了一行，后面的状态就不可信。不认识的 `type` 跳过。
- `turn.updated` 是这一轮的完整快照，`parts` 按执行顺序，`id` 在各次快照里不变；对面每 50 毫秒最多发一份。
  一条处理完才读下一条，来得太快由 socket 挡住对面。
- 审批没点允许的一律答拒绝。临时权限（Codex）只给这一轮。Agent 提的问题还不能在卡片上选答案，只能跳过。

## 同一个会话只有一边在写

终端和聊天各写各的会把同一份记录写岔。

- **用聊天继续之前**：先占住（`AgentSessionWriters.claim`），再查：这个 Code 里跑着的终端、从 Code 挪去终端窗口的、
  Claude Code 自己登记着在跑的（`~/.claude/sessions`，控制台和别的终端 App 里的都在）、命令行里带着这个会话 ID 的
  `claude` / `codex` 进程。有一处就不开，给一句说明。
- **在终端里继续之前**（Code 里点继续、重新开始，手机请 Mac 继续）：有聊天开着它就切到那个聊天，或者给一句说明。
- **认不出的**：在别的终端 App 里直接敲 `codex` 新开、还没退出的会话（Codex 不登记在跑的会话，命令行里也没有 ID）；
  反过来，用户在别的终端 App 里自己敲命令续接正在聊的会话，uTerm 也拦不住。

## 历史列表

编码工具把经 `agentd` 起的会话记成「程序调用的」（Claude Code 的 `entrypoint` 是 `sdk-cli`，Codex 的 `originator` 不是
命令行），历史列表本来不列；原来在命令行里开的 Claude Code 会话用聊天续接之后也会变成这样。所以聊过的会话 ID 记在
`DefaultsKey.codeChatSessions`（只存本机，最多 1000 个），列表照样列出来（`AgentHistoryModel.listedSessionIDs`）。
跨会话搜索还搜不到只在聊天里开过的会话。

## 测试

- `AgentdWireTests`、`AgentdSessionTests`、`CodeTabChatTests`：真 socket 接假的 `agentd`（`FakeAgentd`），不花额度。
- `AgentdLiveTests`：经辅助程序拉起包里的 `agentd`，跑真的 Claude Code / Codex。默认跳过，
  `TEST_RUNNER_UTERM_AGENTD_LIVE=claude`（或 `codex`）打开，会花少量额度。
