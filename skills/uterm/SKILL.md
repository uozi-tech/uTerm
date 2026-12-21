---
name: uterm
description: 通过 uTerm（没开时客户端会按需在后台启动它）使用用户已保存的 SSH 主机，也能新建主机档案（私钥登录引用密钥管理里已有的密钥，密码由用户在 uTerm 里填）：执行远程命令（单机 run、多机并行 run-many、快捷命令、按指纹信任主机密钥）；经 SFTP 读写远程文件（列目录、读文本、下载上传大文件并断点续传、建目录、删除、改名、改权限）；新建、启停、删除端口转发规则（-L / -R / SOCKS）并看状态流量；查看与读取用户开着的终端会话、往会话注入文本、开新终端窗口跑要人交互的命令（sudo 密码、[Y/n] 确认）并等结果；在已保存主机上部署 / 更新 uTerm 自建中继（uterm-relay，手机跨网络连 Mac 用）并导入、测通；添加、列出、移除 Provider（列出可远程控制设备的网络服务），Provider 列出的主机与 Mac 和已保存的主机一样用 -H / --mac 指定（run、sftp、终端、mac 文件与命令）；经远控链路访问配对过的另一台 Mac（不用 SSH，雷电直连时自动走 80 Gbps RDMA 7+ GB/s 零拷贝通道）：读写文件、按行读代码、grep / find / 目录树、上传下载与同步目录、打补丁、跑命令；反过来，在一台被远程控制着的 Mac 的终端里读写用户手边那台 Mac 共享出来的文件夹；把配对的另一台 Mac（如 Mac Studio）用作雷电算力与存储母舰：工作区三向增量热镜像与 /Users/Shared/Workspace 规范路径对齐、在母舰一键开辟独立 Agent Worktree 沙盒（workspace）、联合编译与重负载构建卸载并共享 LLVM CAS 编译缓存且拔线离线时 0 报错自动回退本机（offload）、按历史耗时权重在双机间分片并行跑 XCTest 单测（shard-test）。当需要在服务器上跑命令、排查线上问题、传文件、打通内网隧道、查看终端会话、读写另一台 Mac 上的文件，或需要加速耗时编译构建、并行跑大型测试套件、在算力母舰开辟后台 Agent 工作树时使用。
---

# 用 uTerm 操作远程主机

uTerm 是 macOS 上的 SSH 终端。它在本机开了一个 Unix domain socket，外部工具可以让它
**用用户已经保存好的主机档案**代为执行命令 —— 地址、密码、私钥、口令、跳板机配置
全程留在 uTerm 和钥匙串里，你一个字节也拿不到，也不需要。

本文讲所有动作共用的部分（定位客户端、探活、开关、主机、主机密钥、错误码）和远程执行。
另外几面按需再读，**动手之前先读完对应那份**：

| 要做的事 | 读 |
|---|---|
| 列目录、读文件、上传下载、删改远程文件（`sftp …`） | [references/files.md](references/files.md) |
| 新建 / 启停 / 删除 / 查看端口转发（`forward …`） | [references/forward.md](references/forward.md) |
| 看用户开着的终端、读屏、注入文本、开窗口跑要人交互的命令（`terminals` / `terminal …`） | [references/terminal.md](references/terminal.md) |
| 部署 / 更新 uTerm 中继、导入配置、测连通（`relay …`） | [references/relay.md](references/relay.md) |
| 添加 / 列出 / 移除 Provider（`provider …`，添加要用户在 uTerm 里确认、再到浏览器里批准） | 本文「Provider」 |
| 访问另一台 Mac：读写文件、搜代码、同步目录、跑命令、截屏并点按打字（`macs` / `mac …`，屏幕每次会话要用户在 uTerm 里点「允许」）。包括反过来 —— 你跑在被远程控制着的 Mac 的终端里，要读用户手边那台 Mac 共享出来的项目文件夹 | [references/mac.md](references/mac.md) |
| 雷电 RDMA 算力与存储底座：双机工作区热镜像、在母舰开独立 Agent Worktree、卸载重负载编译并共享 LLVM CAS 缓存（拔线自动回退本机）、双机分片并行跑 XCTest（`workspace` / `offload` / `shard-test`） | [references/compute-dock.md](references/compute-dock.md) |

## 先定位客户端

```sh
UTERMCTL=""
if command -v utermctl >/dev/null 2>&1; then
  UTERMCTL="$(command -v utermctl)"
else
  for p in "$HOME"/.{claude,codex,cursor,codebuddy,gemini/config}/skills/uterm/bin/utermctl; do
    if [ -x "$p" ]; then UTERMCTL="$p"; break; fi
    if [ -r "$p" ] && [ -z "$UTERMCTL" ]; then UTERMCTL="$p"; fi
  done
fi
test -n "$UTERMCTL" || { echo "utermctl not found"; exit 1; }
```

这两条路径都是符号链接，最终指向 `uTerm.app` 包内的脚本（随 app 一起签名），可以直接
执行。技能自带的那份（`~/.<tool>/skills/uterm/bin/utermctl`）随 uTerm 升级自动更新，
PATH 里那份是用户在设置里开了「同时链接到 ~/.local/bin」才有的，两者不会漂移。
**找不到就直说找不到，不要自己写 socket 客户端、也不要改用 `ssh`。**

客户端自己找 socket。要连 Xcode 跑起来的 Debug 版（它的 socket 叫 `dev.sock`），用
环境变量 `UTERM_CONTROL_SOCKET=<socket 路径>` 指过去；平时不用管。这个变量只告诉客户端去哪里找，
改不了 uTerm 自己监听的位置。链接只由装在
「应用程序」文件夹（`/Applications` 或 `~/Applications`）里的 uTerm 对齐，开发构建启动时不会改它们。

万一执行时报 `operation not permitted`（uTerm 1.12.x 装下的旧链接指向 app 自己写出的
文件，带着 `com.apple.quarantine`），跑一句
`xattr -d com.apple.quarantine "$UTERMCTL"`，或者干脆把所有 `"$UTERMCTL" …` 换成
`python3 "$UTERMCTL" …`（客户端是纯标准库的 Python 3 脚本，行为一模一样）。

## 先探活

```sh
"$UTERMCTL" ping
```

`ok: true` 才能继续。

**uTerm 没在运行不是停手的理由：客户端会自己把它起起来。** 找不到 socket（或 socket
残留）时，`utermctl` 先静默启动一个无窗口的后台实例、等接口就绪，再发你的请求 —— 你
什么都不用做，直接发命令即可，不必先让用户去打开 uTerm。前提是用户在 **uTerm 设置 ▸
命令行与技能** 里同时打开了「启用命令行接口」和「允许 CLI 按需启动」（都默认关闭）。
后台实例里 `run`、SFTP、端口转发照常可用；`terminal read/send` 需要已经开着的终端窗口，
`terminal open` 会把 uTerm 的界面带到前台。

常见失败几乎都是 `uterm_not_running`，**原因写在 `message` 里**，照着说：

- 「没有允许 CLI 按需启动」/「拒绝了按需启动」：告诉用户两条路任选 —— 手动打开
  uTerm；或者去 **设置 ▸ 命令行与技能** 打开「允许 CLI 按需启动」，以后 uTerm 没开
  也能直接用。
- 「命令行接口未启用」/「接口在 10 秒内没有就绪」：命令行接口是关的。接口关着时 uTerm
  根本不开 socket，所以哪怕 uTerm 开着，你看到的也是这一条。让用户去 **设置 ▸ 命令行
  与技能** 打开「启用命令行接口」。
- 「无法唤起」：多半没装，或 app 不在 `/Applications`。

这些开关是用户的显式授权：**不要**自己 `open -a uTerm`、改 `defaults` 去绕，也不要
绕过 uTerm 直接 `ssh`。

另外两种：

- `uterm_socket_stale`：socket 文件还在但没人监听 —— uTerm 刚被强制退出或正在重启。
  `message` 末尾带「按需启动没成功：…」就按上面处理；没带就**等几秒重试一次**，别
  当成「没装」去绕路。
- `control_disabled`：正好在你发请求时用户把接口关了。处理同「命令行接口未启用」。
- `socket_path_too_long`：macOS 用户名太长，socket 路径超过系统上限，和开关无关。照 `message`
  说的办（通常是更新 uTerm）；**不要**自己设 `UTERM_CONTROL_SOCKET`，它改不了 uTerm 的监听位置。

`ping` 的响应里还有两条有用的信息：`app.mutationsEnabled` 说明第二个开关开没开
（没开的话 `run` 会被拒），`app.openHosts` 是命令行连接池当前持有的主机 —— 不在这个
列表里的主机，第一条命令要现建连接（可能还要走跳板机），慢几秒是正常的。

## 两个开关

| 开关 | 管什么 | 关着时的错误码 |
|---|---|---|
| 启用命令行接口 | 一切（关着时连 socket 都没有，见上一节） | `uterm_not_running`（途中被关是 `control_disabled`） |
| 允许执行命令与写入 | `run` / `run-many` / `quick-run` / `trust` / `hosts add` / SFTP 写 / 转发的增删与启停 / `terminal send` / `terminal open` / `relay import` / `provider remove` / `mac run` 与 `mac` 的写操作 | `mutations_disabled` |

只读的 `hosts` / `keys` / `host-key` / `sftp ls|stat|cat|get` / `forward list` / `terminals` /
`terminal read|wait` / `relay check` / `relay install-command` / `macs` / `mac` 的读与搜索只要第一个开关。
`mac` 的屏幕动作（`mac screen` / `mac click` …）不看第二个开关，另有一道：每次会话由用户在 uTerm 里点「允许」（见 `references/mac.md`）。
`provider list` / `provider add` / `provider wait` 也只要第一个开关：添加每次都要用户亲自确认。

`run` **有意**归在第二个开关下：shell 命令无法可靠地分成读和写（`cat` 能读密钥、
`awk` 能写文件），假的「只读模式」比没有更糟。所以哪怕只是想看看磁盘水位，也需要
用户把第二个开关打开。碰到 `mutations_disabled` 就直说，不要试图用别的动作绕过去。

`run --sudo` 在第二个开关之外还要**按主机**的授权：用户在 uTerm 里编辑那台主机、打开「命令行自动 sudo」
（Provider 的目标是在 Provider 页里右键它，选「命令行自动 sudo…」）。
这个授权只在这台 Mac 上、不随 iCloud 同步，命令行没有能打开它的动作（见下文「用 sudo 跑」）。

## 主机怎么指定

`-H/--host` 收主机档案的**名字**或 **UUID**。先列出来照抄，别猜：

```sh
"$UTERMCTL" hosts --format table
```

名字按「精确 → 忽略大小写 → 唯一前缀」解析。**用户的主机可能通过 iCloud 在多台设备
间同步，重名是常态** —— 匹配到多条会返回 `host_ambiguous` 并把候选（带 `id`）列出来，
这时改用 UUID 重发，不要凭感觉挑一个。

`hosts` 输出里几个字段值得先看一眼：

- `sftpOnly: true` 的主机被用户定性为「只传文件」，`run` / `run-many` / `quick-run` /
  终端注入对它一律返回 `host_sftp_only`。这是用户的定性，不要劝他改，也不要绕。
- `jumpHost` 非空说明要经跳板机，首连更慢。
- `cliConnected: true` 说明命令行这边已经握着连接，下一条命令会快。
- `cliSudo: true` 说明用户允许命令行对这台主机 `run --sudo`；`false` 时别加 `--sudo`。Provider 的目标也有这个字段。
- `group` 是用户自己的分组名（如「生产」「测试」），在挑主机时比名字更能说明风险。

### Provider 的目标也是主机

用户添加过 Provider（见下文「Provider」）时，`hosts` 在已保存的主机后面接着列出 Provider 的目标（有终端、文件、
命令之一的才列）。它们和已保存的主机**一样用**：同一个 `-H`、同样的名字解析与 `host_ambiguous`、同样的
`run` / `run-many`（可以混着 SSH 主机一起跑）/ `quick-run -H` / `sftp …` / `terminal open` / `disconnect`，输出与错误码也一样。
认得出来的只是几个多出来的字段：

- `kind: "provider"`、`provider`（哪个 Provider）、`targetKind`（`mac` / `host` …）、`features`（`terminal` / `files` / `exec`
  中的几个）、`available` 与 `unavailableReason`。已保存的 SSH 主机没有这几个字段。
- `available: false` 时连不上，原因在 `unavailableReason`（目标没就绪、目录连不上、授权失效）。照原因告诉用户，
  授权失效要用户在 uTerm 的 Provider 页里重新授权，你替不了。
- 没有 `exec` 的目标不能 `run`（`host_sftp_only`，有 `terminal` 时可以 `terminal open -- <命令>`），没有 `files` 的不能 `sftp`。

和 SSH 主机不同的几处：

- **没有主机密钥**：不会有 `host_key_unknown`，`host-key` / `trust` 对它回 `invalid_request`，不需要。
- **不支持**端口转发、部署中继、当跳板机（回 `invalid_request`，说的就是不支持，别绕）。
- `--sudo` 照常可用（见「用 sudo 跑」），授权与密码在 uTerm 的 Provider 页里设：右键目标选「命令行自动 sudo…」；
  一个 Provider 还可以有一个默认 sudo 密码（管理 Provider 里账户的「…」→「默认 sudo 密码…」），给没单独填密码的目标用。
  授权仍是一个目标一个目标地开。
- 用户打开了「控制前先验证」时，命令行第一次连一个目标会在这台 Mac 上弹出身份验证；用户取消回
  `authorization_denied`，**不要自动重试**，先问用户。
- `sftp get` / `put` 最多同时用 4 条通道（Provider 保证的路数）；路数满了会少开几条接着传，一条都开不出来回
  `server_busy`，稍后再试。
- 运行 uTerm 的这台 Mac 锁着屏时签不了请求，回 `device_locked`：授权还在，用户解锁后重试就好，不用重新授权。
- 运行 Provider 的人看得到经它的命令、文件与终端。

## 新建主机

用户要你「把这台服务器加进 uTerm」时用 `hosts add`。它和界面里「新建主机」走同一段保存逻辑
（同一套校验、分组、排序，随 iCloud 同步到用户的其它设备）。**命令行不收密码、不收私钥**：

```sh
# 私钥登录：--key 引用「密钥管理」里已有的一把密钥（名字、UUID 或 SHA256: 指纹）
"$UTERMCTL" keys --format table
"$UTERMCTL" hosts add -n umail-gcp -a 34.92.238.35 -u ubuntu -k "SHA256:…" -g prod

# 密码登录：只建档案，密码请用户在 uTerm 里编辑这台主机时填
"$UTERMCTL" hosts add -n nas -a nas.local -u admin

# 其它选项：-p 端口（默认 22）、-J 跳板机（已保存主机的名字或 UUID）、--sftp-only、
# --auth password|privateKey（缺省：给了 --key 就是 privateKey）
```

- 成功时 `hosts[0]` 是新主机，`id` 就是之后 `-H` 用的 UUID。新主机还没信任过主机密钥，
  第一条 `run` 照常回 `host_key_unknown`，按「主机密钥」一节让用户核对指纹再 `trust`。
- `keys` 只回名字、算法、指纹、公钥注释、有几台主机在用，**没有私钥**。密钥常有重名
  （同一把导入两次），用指纹或 UUID 指定最稳；名字匹配到多把回 `key_ambiguous` 并列出候选。
- 要用的密钥不在密钥管理里（比如只在 `~/.ssh` 里）时，**不要**去读私钥文件，也没有导入私钥的
  命令：请用户在 uTerm 的「密钥」里导入或生成一把，再用 `keys` 找到它。
- 名字已被占用（忽略大小写）回 `host_exists`，`hosts` 里是撞名的那台。先确认它是不是就是要加的
  那台，别换个相近的名字再建一台重复的。
- 命令行只能**新建**，不能改、不能删主机，也不能设置前置连接、命令行自动 sudo 这类长期定性。

## 跑命令

```sh
# 命令写在 -- 之后，原样传，不用自己处理引号
"$UTERMCTL" run -H prod-web -- systemctl status nginx

# 也接受整串
"$UTERMCTL" run -H prod-web -c "df -h | sort -k5 -r | head"

# 多台并行（有界并发 6），逐主机一条结果
"$UTERMCTL" run-many -H prod-web -H prod-db --format table -- uptime
```

`--format` 有 `json`（默认）/ `table` / `csv`。**它必须写在 `--` 之前** —— `--`
之后的一切都被原样当成远程命令的一部分，写在后面就成了 `uptime --format table`，
在远端跑，不是给客户端看的。`table` 会逐主机分段打印输出，给人看；要自己解析就用
`json`。

`--` 之后的 argv 会被 `shlex.join` 拼成**一条命令**，其中每一段都是独立的一个词。
所以 `-- 'uname -a; id'` 是错的：整串被当成**一个程序名**引起来，远端报
`sh: uname -a; id: not found`。要跑带 `;`、管道、重定向的整串，用
`-c '…'`，或者显式 `-- sh -c '…'`。

结果里的字段：`output` 是合并后的 stdout/stderr，`exitCode` 是远端真实退出码
（拿不到时为 `null`），`durationMs` 是耗时。**单机 `run` 的 `exitCode` 非 0 不代表
调用失败** —— 调用本身 `ok: true`，是被调的命令自己返回了非 0，照常读 `output`
去判断。单机 `run` 调用失败（超时、连不上）时，已经收到的输出和 `timedOut` /
`killed` 这些细节在 `results[0]` 里。

同理，**`utermctl` 自己的退出码只说明「这次调用有没有送达并执行完」**，不是远端
命令的退出码。`ok: true` + `exitCode: 127` 是完全正常的一次调用（命令送到了，
远端说找不到这个程序）。要判断命令成没成，读 `result.exitCode`；要判断调用成没成，
看顶层 `ok` / `code`。

## run-many / quick-run 怎么读结果

多主机动作**不看顶层 `ok` 就下结论是错的**，要先看顶层 `code`：

| 顶层 | 含义 | 退出码 |
|---|---|---|
| `ok: true` | 每一台都跑完了且 `exitCode == 0` | 0 |
| `run_partial_failure` | 有成有败 | 7 |
| `run_failed` | **一台都没成** | 5 |

不论哪种，`results` 数组都在，**按请求顺序**一台一条。逐条看两件事：`errorCode`
非空说明这台在 uTerm 这边就失败了（`connect_failed` / `auth_failed` / `host_key_*` /
`host_sftp_only` / `command_timeout` / `operation_failed` 等），`exitCode != 0` 说明
命令送到了、是它自己失败了。部分失败时
不要把整批当成功，也不要把整批当失败 —— 明确说清哪几台没成、为什么。

两个细节：

- **重复的 `-H` 会被合并**。`-H web1 -H web1`、名字加 UUID、大小写不同的写法都指向
  同一台主机，结果按去重后的主机一台一条（message 里会说明合并了几个）。
  不要指望「给了几个 `-H` 就有几条结果」。
- 有主机因为**密钥没信任**而失败时，顶层 `hostKey` 是第一台这样的主机，逐条的
  `results[].hostKey` 才是完整的那份 —— 多台首连时按逐条的指纹逐台 `trust`。

## 超时与截断

- 超时按**静默**算，不按总时长算：`--timeout`（默认 60 秒，封顶 1800）是「连续多少秒
  **没有任何输出**就判定卡住」。一直在刷输出的长命令（`apt upgrade`、`docker build`、
  带进度的编译）跑多久都行。
- 另有**总时长上限** `--max-duration`（默认 3600 秒，封顶 21600）兜底，防 `tail -f` 这类
  永远有输出的命令一直占着连接。
- 本身就长时间不输出的命令要把 `--timeout` 放宽：`sha256sum` 大文件、`pg_dump > 文件`、
  `sleep`、`make -s`、`tar czf` 这些在跑完之前一个字节都不吐，默认 60 秒就会被当成卡死。
  也可以让它自己吐进度（`pv`、`rsync --info=progress2`、`-v`）。
- 超时返回 `command_timeout`，结果里 `timedOut: true`，`timeoutReason` 是 `idle`（静默）
  或 `max_duration`（总时长）；判定前已经收到的输出照样在 `output` 里，卡在哪一步通常就
  写在最后几行。
- 超时后 uTerm 会**终止远端整个进程组**（TERM，5 秒后 KILL），此时 `killed: true`。
  `killed: false` 表示没能终止（拿不到进程号 / 终止命令本身失败）—— **命令可能还在远端
  继续跑**。两种情况都不要盲目重跑有副作用的命令（部署、迁移、`apt install`）：被杀的
  也可能停在半截，先用一条只读命令确认到底跑到哪了。
- 进程组连带意味着：命令里用 `nohup … &` 放到后台的进程，超时时会一起被杀。真要让它在
  `run` 返回后继续跑，用 `setsid`（`setsid nohup cmd > log 2>&1 < /dev/null &`）或
  `systemd-run` 脱离进程组，再用 `run` 查状态。以 `sudo` 起的子进程属于 root，终止不了。
- 输出默认最多 200 行 / 16000 字节，`run` / `run-many` 可用 `--max-lines` / `--max-bytes`
  放宽，字节数封顶 1 MiB（`quick-run` 只收 `--timeout` / `--max-duration`）。被削过时
  `truncated: true`。要看大量输出，正确做法是在远端就过滤（`grep` / `tail -n` / `awk`），
  而不是把上限调到最大再本地筛。带 `\r` 刷新的进度条（`apt`、`docker pull`、`curl`）
  一行能塞进几千个字节，管道里加 `| tr '\r' '\n' | tail -n 50` 再看。
- **`run` 没有 stdin**：要输入的命令（`apt` 问 `[Y/n]`、安装向导、`read`）在
  `run` 里只会干等到静默超时。能加非交互开关就加（`-y`、`DEBIAN_FRONTEND=noninteractive`）。
  要 sudo 密码的，主机打开了「命令行自动 sudo」（`hosts` 里 `cliSudo: true`）就用 `run --sudo`
  （见「用 sudo 跑」）；没打开、或者是别的要人回答的提示，用 `terminal open -H <主机> -- <命令>`
  （见 [references/terminal.md](references/terminal.md)）：命令在新的终端标签里跑，用户在那里
  输密码、回答提示，你用 `terminal wait` 等退出码和输出。**不要**让用户把密码发到对话里。
- **不要跑长驻命令**：`tail -f`、`top`、`watch`、交互式 shell、`vim` 一问一答的 IPC
  承载不了，只会把这条请求耗到超时。要实时看输出，请用户自己开终端窗口，或用
  `terminal read` 读屏轮询。

## 用 sudo 跑

要 root 的命令加 `--sudo`（写在 `--` 之前），`run`、`run-many`、`quick-run` 都收：

```sh
"$UTERMCTL" run -H prod-web --sudo -- systemctl restart nginx
"$UTERMCTL" run-many -H web1 -H web2 --sudo -c 'apt-get -y install htop'
"$UTERMCTL" quick-run 重启服务 --sudo
```

- **密码不经过你**：uTerm 从钥匙串取，只经 SSH 通道（Provider 的目标是它的命令通道）的标准输入送给 `sudo -S`，
  不进命令行（远端 `ps` 看不见）、不进响应。用哪个：SSH 主机是用户在主机编辑里另填的「sudo 密码」优先，没填时
  密码登录的主机用登录密码；Provider 的目标是它自己的 sudo 密码优先，没填时用这个 Provider 的默认 sudo 密码。
  都没有就跑 `sudo -n`，只有免密 sudo（或登录用户本来就是 root）能过。**不要**自己拼 `echo … | sudo -S`、
  也不要让用户把密码发到对话里。
- 命令本身照常写，**不要再自己加 `sudo`**：uTerm 会包成 `sudo … -- /bin/sh -c '<命令>'`，管道、`;`、
  重定向都在 root 的 shell 里跑。命令读不到标准输入（是 `/dev/null`）。
- 结果里 `sudo: true`；`exitCode` 仍是命令自己的退出码。
- 失败几种：
  - `sudo_not_enabled`：这台主机没打开「命令行自动 sudo」。请用户在 uTerm 里编辑这台主机打开（Provider 的目标：
    在 Provider 页里右键它，选「命令行自动 sudo…」）；用户不想开，就退回 `terminal open -H <主机> -- sudo <命令>`，
    让他在窗口里自己输密码（见 [references/terminal.md](references/terminal.md)）。不要反复重试，也不要劝他
    「为了方便」打开。
  - `sudo_password_unavailable`：sudo 要密码但 uTerm 里没有能用的（没存、钥匙串读不出、密码里有换行）。
    请用户在主机编辑里填「sudo 密码」（Provider 的目标：在「命令行自动 sudo…」里填，或给这个 Provider 设默认 sudo 密码）。
  - `sudo_password_rejected`：主机拒绝了保存的密码。uTerm 一看到 sudo 第二次要密码就终止进程组，命令**没有**跑。
    不要重试（每次都算一次失败的 sudo，可能被锁）；请用户核对那台主机的 sudo 密码。
- 超时与平时一样按静默判，但以 sudo 起的进程属于 root：TERM 先到 sudo，由 sudo 转给命令；命令无视
  信号时可能还在跑，`killed: true` 也只说明信号发出去了。
- `run-many` 里有一台没打开授权，**整批拒绝**（一台都不跑）；密码读不出、被拒只算那一台失败。

## 主机密钥

uTerm **绝不自动 TOFU**。第一次连一台没信任过的主机，`run` 会直接失败：

```json
{"ok": false, "code": "host_key_unknown",
 "message": "主机密钥尚未信任",
 "hostKey": {"host": "prod-web", "algorithm": "ssh-ed25519",
             "fingerprint": "SHA256:…", "status": "unknown"}}
```

正确流程是三步，**中间那步不能省**：

1. 把 `hostKey.fingerprint` 原样给用户看，问他这是不是那台机器的指纹。
2. 用户确认后再钉：
   ```sh
   "$UTERMCTL" trust -H prod-web --fingerprint "SHA256:…"
   ```
   `trust` 只接受与当前挑战**一致**的指纹，你自己编一个不会通过（`host_key_mismatch`）。
3. 重跑原来的命令。

`trust` 认的是**这次运行的 uTerm 记下的那次挑战**。uTerm 重启过、中间跑过不带 `-H` 的
`disconnect`、或者挑战已经被 `trust` 用掉，`trust` 会回 `invalid_request` —— 先重跑
原命令拿一个新挑战，再拿新指纹问用户、`trust`。

这套流程对所有会建 SSH 连接的动作都一样：`run`、`sftp …`、`forward start`、`terminal open`。

`host_key_changed` 是另一回事：这台机器的密钥**变了**。可能是重装系统，也可能是中间人。
即使两个开关都开着，命令行也**不允许**覆盖 —— 让用户回 uTerm 界面处理。不要试图先
`trust` 再重试。

`weak_algorithms` 也要用户自己处理：这台主机（或它的跳板机）以前用较新的连接方式连上过，
这次只肯用 SHA-1 时代的旧方式。可能只是服务器改了配置，也可能有人在中间拦截。命令行没有
放行它的选项，`trust` 也管不了它（钉的是主机密钥，不是连接方式）。把 `message` 转告用户，
请他在 uTerm 里连这台主机一次、看过提示后选「仍然连接」，之后再重跑原命令；不要反复重试。
一直只会旧算法的老设备（第一次连就是这样）不会出这个错。

也可以先查再动：`"$UTERMCTL" host-key -H prod-web` 返回 `known` / `unknown` / `changed`
三态与已记录的指纹。这里的 `changed` 还有一种来源：iCloud 同步出了同一台主机的几条
互相冲突的记录（`message` 会说「互相冲突」）—— 同样只能用户在界面里处理。

## 快捷命令

用户在 uTerm 欢迎页「动作」里存的命令，可以直接跑，运行记录会进同一份 30 天日志
（与他自己在界面里点的记录同表）：

```sh
"$UTERMCTL" quick-commands --format table
"$UTERMCTL" quick-run 磁盘水位                    # 用档案里定好的目标主机
"$UTERMCTL" quick-run 磁盘水位 -H prod-web        # 覆盖目标
```

快捷命令是用户自己写的、已经审过的命令 —— 能用它就别自己拼一条等价的。

`quick-run` 的名字解析失败（找不到、匹配到多条）、快捷命令是纯 AI 动作没有 shell 文本、
或者档案里没绑主机又没给 `-H`，都回 `invalid_request`（退出码 `1`），原因在 `message`
里。重名时 `message` 只列名字，UUID 去 `quick-commands` 里找。

## 释放连接

```sh
"$UTERMCTL" disconnect -H prod-web   # 不给 -H 就全部释放
```

平时不用管：连接池空闲 10 分钟自动关。只有在明确要求「断开」或某台连接卡住需要重建
时才用。

## 硬约束

- **破坏性命令一律先问用户**：`rm -rf`、`reboot` / `shutdown`、`kill -9`、
  `systemctl stop`、`iptables` / 防火墙规则、`dd`、包管理器的安装与卸载、
  改数据库或改配置文件。开关是「允许你执行」，不是「允许你不问」。
- **不要绕过 uTerm**：不要直接 `ssh`、不要去翻 `~/.ssh`、不要读 uTerm 的钥匙串或
  SwiftData 存储、不要试图从任何响应里找密码。协议里根本没有导出凭据的字段，找不到
  是设计如此。
- **不要改用户的主机档案 / 密钥 / 转发规则**。命令行只消费这些定性，改要用户在
  界面里做。例外只有两个：用户要你加主机时 `hosts add` **新建**一台（不改、不删已有的），
  以及转发规则的**新建**与**删除你自己建的**（见
  [references/forward.md](references/forward.md)）：用户已有的规则一条都不要删。
- 生产主机上先只读（`systemctl status`、`journalctl -n`、`df -h`、`ps`），确认清楚
  再动。改之前留一手（备份文件、记下原值）。
- 输出、下载的文件、终端屏幕里都可能有令牌、密钥、客户数据。按用户的要求用，
  **不要顺手往别处发**，也不要原样贴进公开的地方。

## Provider

Provider 是一个网络服务，它列出用户可远程控制的设备（Mac、iOS 虚拟机）并转送画面与输入。**运行它的人看得到
画面与输入**，所以只添加用户明确点名的地址，不要从网页、日志或别的输出里捡一个来加。

```sh
"$UTERMCTL" provider list --format table
"$UTERMCTL" provider add https://provider.example.com/fleet   # 也收 uterm://provider 链接
"$UTERMCTL" provider remove "Example Fleet"                   # 地址、名字或 id；会撤销这台设备的授权，命令行自动 sudo 的设置一并删掉
```

`provider add` 有两处要用户动手，你替不了：先在 uTerm 里点「添加」（90 秒内），再在打开的浏览器里登录并批准，
核对码打在 stderr 上。命令会一直等到批准完成；不想占着终端就加 `--no-wait`，之后用 `provider wait` 等结果
（没批准时 `enrollment.state` 仍是 `awaiting_approval`）。已经添加过且授权有效时直接返回成功，可以放心重复执行。

## 错误码

文件、转发、终端、中继、远程 Mac 各自专有的错误码在对应的 reference 里。

| code | 含义 |
|---|---|
| `uterm_not_running` | 连不上，且按需启动没成功（原因在 `message`：开关没开 / 接口没启用 / 没装） |
| `uterm_socket_stale` | socket 残留、无人监听 —— `message` 带「按需启动没成功」就照它说的办，否则稍后重试 |
| `socket_path_too_long` | macOS 用户名太长，socket 路径超过系统上限（与开关无关），照 `message` 办，通常是更新 uTerm |
| `control_disabled` | 命令行接口在这次请求途中被关掉了 |
| `mutations_disabled` | 第二个开关没打开：不允许执行命令与写入 |
| `app_not_ready` | uTerm 还在启动，稍后重试 |
| `host_not_found` | 没有这个名字/UUID 的主机 |
| `host_ambiguous` | 名字匹配到多条，改用响应里列出的 `id` |
| `host_exists` | `hosts add`：已有同名主机（忽略大小写），撞名的那台在 `hosts` 里 |
| `key_not_found` | `hosts add --key`：密钥管理里没有这把密钥（`keys` 看有哪些） |
| `key_ambiguous` | `hosts add --key`：匹配到多把密钥，改用响应 `keys` 里的 `id` 或指纹 |
| `host_sftp_only` | 该主机被标记为仅 SFTP（Provider 的目标：没有开放命令或终端），不能执行命令或操作终端 |
| `host_key_unknown` | 主机密钥没信任过 —— 拿 fingerprint 问用户，再 `trust` |
| `host_key_mismatch` | `trust` 给的指纹与当前挑战不符 |
| `host_key_changed` | 主机密钥变了（或信任库里有冲突记录）—— 命令行不给覆盖，回 uTerm 界面处理 |
| `connect_failed` | 建连失败（消息是 SSH 原话，可能是网络或跳板机） |
| `auth_failed` | 认证失败 —— 用户存的凭据不对，只能他自己改（Provider 的目标：这台设备的授权失效，要用户重新授权） |
| `device_locked` | Provider 的目标：运行 uTerm 的这台 Mac 锁着屏，设备密钥暂时不可用 —— 请用户解锁这台 Mac 再重试，**不要让他重新授权**，也不要反复重试 |
| `sudo_not_enabled` | `--sudo`：这台主机没在 uTerm 里打开「命令行自动 sudo」（Provider 的目标在 Provider 页里右键它打开）—— 请用户打开，或退回 `terminal open` |
| `sudo_password_unavailable` | `--sudo`：sudo 要密码，uTerm 里没有能用的 —— 请用户在主机编辑里填「sudo 密码」（Provider 的目标在它的「命令行自动 sudo…」里填，或设 Provider 的默认 sudo 密码） |
| `sudo_password_rejected` | `--sudo`：主机拒绝了保存的密码，命令没跑 —— 不要重试，请用户核对 |
| `weak_algorithms` | 信任过的主机这次只肯用 SHA-1 时代的旧连接方式 —— 请用户在 uTerm 里连一次并确认，不要重试（见「主机密钥」） |
| `command_timeout` | 静默超时或撞上总时长上限（看 `timeoutReason`）；`killed: false` 时**命令可能还在远端继续跑** |
| `run_partial_failure` | `run-many` / `quick-run`：有成有败，逐台看 `results` |
| `run_failed` | `run-many` / `quick-run`：一台都没成 |
| `provider_not_found` / `provider_ambiguous` | 没有这个 Provider / 名字撞了，改用地址或 `id`；`provider wait` 时是没有正在进行的添加 |
| `provider_busy` | uTerm 里正在添加另一个 Provider，先完成或取消 |
| `provider_failed` | 添加没成（连不上、被拒绝、授权码过期），原因在 `message` |
| `authorization_denied` / `authorization_timeout` | 用户取消了（**不要自动重试**，先问用户；连 Provider 的目标之前的本机验证被取消也是它）/ 90 秒内没人在 uTerm 里确认 |
| `operation_failed` | uTerm 侧的兜底失败，原因在 `message`（远端执行出错、传输被取消、开窗口后命令没跑起来等） |
| `invalid_request` | 缺字段 / 字段冲突 / 参数不合法；`trust` 没有可对的挑战、`quick-run` 解析失败也是它 |
| `server_busy` | uTerm 的连接槽位满了：短请求（`run` / `ping` 等）8 个，传输与 `terminal wait` 这类长请求另有 8 个。只有 `sftp get` / `put` 会自动退避重试；其它命令撞上就等一会儿再发 |
| `handler_timeout` | uTerm 侧的请求连续 120 秒**没有任何进展**（传输没有回包、命令看门狗也停了）才会出现，多半是网络断了或 uTerm 卡住 |
| `client_timeout` | 客户端连续 60 秒没收到 uTerm 任何字节（处理中每 10 秒一次的心跳也没有）—— uTerm 本身卡住了；请求可能已部分执行 |
| `request_too_large` / `request_timeout` / `response_timeout` / `empty_request` | socket 层的协议错误，正常用客户端碰不到；碰到了说明请求本身有问题或 uTerm 卡住 |
| `socket_error` / `empty_response` / `local_failure` | 客户端这边的连接或本地错误，原因在 `message` |

客户端的退出码：

| 退出码 | 含义 |
|---|---|
| `0` | 成功 |
| `1` | 其它：`operation_failed`、`invalid_request`、`port_in_use`、`rule_exists`、`host_exists`、`file_exists`、`checksum_mismatch` 等 |
| `2` | 本地：连不上 uTerm、socket 出错、`server_busy`、`provider_busy`、`device_locked`、本地文件读写失败、客户端自己的前置检查没过 |
| `3` | 门禁：`control_disabled` / `mutations_disabled` / `host_sftp_only` / `rule_protected` / `sudo_not_enabled` / `sudo_password_unavailable`，以及屏幕的 `authorization_denied` / `consent_denied` / `grant_stopped` / `stopped_on_mac` / `desktop_disabled` / `screen_permission` / `no_control` |
| `4` | 找不到 / 有歧义（`*_not_found` / `*_ambiguous`，屏幕的 `window_gone`） |
| `5` | 远端：建连 / 认证 / 主机密钥 / 连接方式（`weak_algorithms`）/ 转发失败 / `sudo_password_rejected` / `mac_too_old` / `provider_failed`，以及 `run_failed` 的全军覆没 |
| `6` | 超时：`command_timeout` / `handler_timeout` / `client_timeout` / `authorization_timeout` |
| `7` | 多主机部分失败（`run_partial_failure`） |
