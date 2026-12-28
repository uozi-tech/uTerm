# SSH 主机上的 Code 会话（维护者说明）

iPhone 上 SSH 主机的 Code 里，Claude Code、Codex、Antigravity 的会话由**那台主机上**的 `agentd` 跑，不再开终端。手机可以直连主机，也可以
经配对的 Mac（`AgentdRelay.Server`）。Mac 自己的界面里没有 SSH 主机的 Code 了，换成 Tolo（[`tolo-embed.md`](tolo-embed.md)）。会话本身、协议、界面和
本机一样，见 [`agent-session.md`](agent-session.md)；这里只写放到主机上、连上、更新这一层。

## 1. 取舍

- **只走 SSH**：exec 通道里跑 `uterm-agentd attach`，它接到主机上常驻进程的 Unix socket。不开端口、不做转发，跳板机、前置 VPN、
  主机密钥都沿用已有的连接（`SFTPSession.connect`，和终端共用一条）。
- **会话在主机上**：线断了、关了窗口、退出 uTerm，正在跑的一轮照旧；停在审批上的也留着。没有连接、也没有在跑的活 10 分钟后退出，
  下次按会话 ID 续接。
- **往主机上放东西先问用户**（维护者定）：走 `RemoteInstallConsentCenter`，项目是 `agentRunner`，一台主机问一次，在主机设置里能改。
  打开 Code 只做只读检查；用户点了「继续」或「开始」、而主机上没有时才问。手机经 Mac 用时在 **Mac 上**弹出来问
 （`AgentdSSHHost.offerInstallInBackground`，`RemoteInstallConsentAlert`）：手机那边马上得到一句说明，Mac 上同意并装好后再试一次；
  也可以先在主机设置里选「允许」。
- **没有它只能看记录**：没同意、用不了、包里没带，新会话页上写明原因，给一个「打开终端」（普通终端，不替用户打命令）。

## 2. 组成

| 文件 | 职责 |
|---|---|
| `uTerm/Features/AgentSession/SSH/AgentdHostPackage.swift` | 包里带着哪几份、主机上的路径、几条命令、核对 |
| `AgentdSSHHost.swift` | 一台主机一份：检查、问、装、连；为什么用不了。exec 通道和 `AgentdHost` 的 socket 对接 |
| `uTerm/Services/SSH/RemoteInstallConsent.swift` | 问和记（各种「往主机上放东西」共用） |
| `scripts/build-agentd.sh --source` | 连同 Linux、macOS 的 amd64 / arm64 各编一份，写 `agentd.json`（版本号、大小、SHA-256） |

主机上：

```
~/.local/share/uterm/agentd/          0700
├── bin/uterm-agentd-<版本号>          0700
├── run/agentd.sock、.lock、.log       目录 0700，文件 0600
└── data/                              派出的任务的记录与 worktree，收到的附件（30 天后删）
```

## 3. 第一次用

1. **检查**（只读，`inspectCommand`）：`uname -sm`、装着的最新一份、它的 `probe`。
2. **判断**：不是 Linux / macOS 的 amd64 / arm64 就到此为止，不问。
3. **问用户**，同意了才传。没地方问（窗口没了）不算拒绝，也不装。
4. **装**（`installCommand`）：先写到旁边的临时文件，核对 SHA-256、跑一次 `probe`，都对才换上；不对就删掉。
5. **能不能留下**：`probe` 的 `survivesLogout` 为 `no`（`KillUserProcesses=yes` 且没开 linger）时不用，提示管理员怎么开。
6. **接上**（`attachCommand`）：没有常驻进程就经登录 shell 起一个，工具的 `PATH` 在 profile 里。开了 linger 时放进用户级 scope。

拒绝时，主机上已有的程序下次连接时删掉；`data/` 是用户的任务记录，不动。

## 4. 更新

- 版本号是 agent-core 里的 `build`（整数，只增不减），文件名带着它。包里的更新、用户同意过，就传新的；没在这台设备上问过的，照用
  已经装着的（多半是另一台设备装的）。
- 接上之后，正在跑的比包里的旧：请它让位（`daemon.retire`）。有轮次在跑它会拒绝，那就先用着，下次连接再说，**不打断任务**。
- `attach` 总是用装着的最新一份，两台设备版本不同也不会来回降级。新的一份起来后删掉更旧的文件。
- 本机的 `agentd` 用同一套让位办法（`AgentdHost.bundledBuild`）。

## 5. 断线与接回

`AgentdHost` 自己重连：1、3、10、30 秒，之后 1、2、5 分钟各一次；用户再说话、再打开 Code 时也会连。接回后先对一遍会话，停着的
审批还在。没有人用着它时断开 SSH 通道。

## 6. 安全

- 目录只有当前用户能进，`agentd` 启动时也会核对 socket 目录是 0700。不监听网络，不需要 root。
- 命令里不拼用户输入；路径由主机上的 sh 展开。命令对 bash、zsh、fish、csh 登录 shell 都成立：整条是 `sh -c '…'`，里面没有单引号和 `!`。
- 登录 shell 的启动文件可能打印欢迎语：输出从 `agentd` 的第一行开始要（`AgentdPreamble`），版本信息按行认。
- 用的是主机上各工具自己的登录状态，uTerm 不传凭据。

## 7. 手机

两条路，会话都在主机上，两边看到的是同一个：

- **直连**：和 Mac 同一套代码（`AgentdSSHHost`），四份程序也在 iPhone 包里（多约 13 MB，构建阶段「Embed Agent Runner for Hosts」）。
  一样先问再装、核对 SHA-256。App 开着、连着时有通知。
- **经 Mac**：手机连不上主机时，出错页上可以选一台在线的 Mac 转（`ClaudeHistoryTab.connect(through:)`）。请求带上主机
  （`AgentdRelay.Server`，能力 `agent-servers`），Mac 用自己存着的同一台主机去连；会话记录经 `AgentdServerFiles` 只读地取。
  手机上没有的主机不列；主机上还没装的，要先在 Mac 上同意安装，手机不能替它同意。Mac 没有这台主机、连不上、版本旧，都说明原因。

## 8. macOS 主机

装法、命令、更新都一样，差别在登录状态：桌面上登录的多半在钥匙串里，SSH 会话可能读不到。

- 三个工具自己都管这件事：Claude Code 在 SSH 里登录、钥匙串写不进去时改存 `~/.claude/.credentials.json`；Codex 默认就存
  `~/.codex/auth.json`；Antigravity 钥匙串开着就用，锁着就存文件。所以在 SSH 终端里登录一次就行。
- `agentd` 发现没有登录（`run.provider_not_signed_in`）时，聊天里写明运行哪条命令（`AgentSessionText.signedOut`），macOS 上多说一句
  钥匙串。**不读凭据、不解锁钥匙串、不借桌面会话去读**，也不替用户登录。
- 「桌面」「文稿」等受系统保护的文件夹，SSH 里能不能进由那台 Mac 的「远程登录」设置决定。

## 9. 测试

- `AgentdSSHHostTests`：假连接，什么时候问、装、说用不了、让位。
- `AgentdSSHLiveTests`：真的 SSH 主机（容器，只听 127.0.0.1），编码工具是假的：

  ```sh
  scripts/agentd-ssh-host.sh start <agent-core 源码目录>   # 打印端口
  TEST_RUNNER_UTERM_AGENTD_SSH_PORT=<端口> xcodebuild test-without-building … -only-testing:uTermTests/AgentdSSHLiveTests
  scripts/agentd-ssh-host.sh stop
  ```

- `MobileSSHSessionTests`：手机直连，同一个容器，端口同样用 `TEST_RUNNER_UTERM_AGENTD_SSH_PORT` 传。经 Mac 的在 `RemoteAgentSessionTests`。

- `scripts/agentd-mac-host-check.sh`：同样的命令在这台 Mac 上用临时主目录跑一遍（zsh、bash、tcsh），不经 SSH。

## 10. 还没做

- macOS 主机没有经真的 SSH 试过：桌面上登录过、钥匙串开着时各工具读不读得到，以它们自己为准。
- 手机经 Mac 用的 SSH 主机没有通知。
- BusyBox 的 `ps` 不支持 `-o command=`：那样的主机上查不出别的终端里正开着同一个 Codex 会话。
