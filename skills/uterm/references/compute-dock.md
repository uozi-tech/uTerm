# 雷电 RDMA 算力与存储底座（`workspace` / `offload` / `shard-test`）

客户端定位、探活、门禁开关见 `SKILL.md`。当用户手边的 Mac 与另一台配对过的 Mac 通过雷电线直连（RDMA 零拷贝文件直传）或局域网连接时，这组命令把那台 Mac 当作外挂的算力与存储母舰用；**那台 Mac 不在线时，`offload` 与 `shard-test` 在本机执行同一条命令**（`offload --require-remote` 关掉这个回退）。

也可以从终端环境变量识别：在 uTerm 打开的本机终端里默认带有 `UTERM_COMPUTE_DOCK=1`，本机存在活跃雷电 RDMA 端口时额外带有 `UTERM_RDMA_DEVICE`（如 `rdma_en2`）与 `UTERM_RDMA_GBPS`（如 `80`）。

## 全局规则文件的自动维护

一条远控连接确实走通雷电 RDMA 之后，`uTerm.app` 与 `utermctl` 会在用户**已经在用、且装了 uTerm 技能**的工具的全局规则文件（`~/.claude/CLAUDE.md`、`~/.gemini/GEMINI.md`、`~/.codex/AGENTS.md`）里维护一段 `<!-- uterm-compute-dock -->` … `<!-- /uterm-compute-dock -->` 受管段落：

- 只改标记之间的内容，用户的其它规则与换行原样保留；内容没变不重写。
- 工具目录不存在就不写，也不建目录；规则文件是符号链接时写到它指向的文件，链接保留。
- 读不了、不是 UTF-8、或标记不成对（缺一个、重复）的文件一律不动，`--status` 里报 `blockMalformed`。
- 只是两台 Mac 都有 RDMA 端口、从没连通过的用户不写。
- 给另一台 Mac 写规则只发生在用户显式运行 `workspace init` 时，输出里会列出写了哪些文件、怎么退订。
- **Claude Code 自动卸载 Hook**：若已安装 Claude Code 的 uTerm 技能，同步在 `~/.claude/settings.json` 的 `hooks.PreToolUse` 里维护一条受管 Hook（`~/.local/bin/utermctl workspace claude-hook`）。算力 Mac 在线时，自动将 `~/Workspace` 下的单条编译/测试命令透明包装为 `utermctl offload`，对带管道/本机日志重定向的复合命令给出改写提示；本机签名/真机/Simulator 命令自动放行，拔线或 uTerm 未运行时零延迟放行。临时强制本机执行可在命令前加 `LOCAL_BUILD=1`，或在环境变量设 `UTERM_COMPUTE_DOCK_HOOK_DISABLE=1`；`workspace agent-rules --disable` 与卸载技能时会连同该 Hook 一起摘除（母舰 Mac 不会写入该 Hook）。

```sh
"$UTERMCTL" workspace agent-rules --status
"$UTERMCTL" workspace agent-rules --enable
"$UTERMCTL" workspace agent-rules --disable   # 摘掉段落并记下退订：~/.local/bin/.uterm-no-agent-rules
```

## 1. 先查看在线的算力 Mac

```sh
"$UTERMCTL" macs --format json
"$UTERMCTL" workspace status
```

- 不传 `-M/--mac` 时自动挑最合适的那台（优先级：`rdmaActive == true` 且 `rdmaLinkGbps` 最高 → 已连接 → 局域网可达）。
- 有多台配对 Mac 且要固定某一台，传 `-M <名字或 UUID>`。

## 2. 双机工作区镜像与规范路径（`workspace`）

两台 Mac 的用户名往往不同（例如 `/Users/alice` 与 `/Users/Alice`），直接同步会让 Xcode / Swift / Clang 按绝对路径记的编译缓存全部失效。`workspace init` 把 `~/Workspace/<org>/<repo>` 对应到两台 Mac 上同一个规范路径 `/Users/Shared/Workspace/<org>/<repo>`（本机建一个指向原仓库的符号链接，**不移动原目录**），并在那台 Mac 上建共享编译缓存 `/Users/Shared/Workspace/.uterm/cas-cache` 与 `.worktrees`。

**不在 `~/Workspace` 下的目录不会自动对应**（只拿目录名拼会让两个同名仓库撞进同一个远端目录、互相覆盖），要显式登记一次；登记过的工作区之后一直用登记的路径，两个工作区不能登记到同一个远端目录：

```sh
"$UTERMCTL" workspace init                                   # ~/Workspace 下的仓库
"$UTERMCTL" workspace init --remote-path /Users/Shared/Workspace/acme/app   # 其它位置的仓库

"$UTERMCTL" workspace status          # 连接状态与待同步的变更预览
"$UTERMCTL" workspace sync            # 一轮三向增量同步
"$UTERMCTL" workspace sync --direction up|down
"$UTERMCTL" workspace sync --dry-run
"$UTERMCTL" workspace sync --watch    # 常驻：本地有变化就同步，拔线时等着
```

同步规则（数据安全）：

- **不同步的**：`.git`（目录和 worktree 里的 `.git` 文件都不同步）、`build`、`DerivedData`、`.build`、`node_modules`、`.claude/worktrees` 等产物目录；`.env` 与 `.env.*`（`.env.example` 照常同步）；常见私钥与证书包（`id_rsa` / `id_ed25519` 等、`*.p12`、`*.pfx`、`*.p8`、`*.key`）—— `/Users/Shared` 对那台 Mac 上的其他账号可读。`--exclude <glob>` 追加。
- **两边都改过的文件**按 `--prefer local|remote`（默认 `local`）保留一边，**另一边先完整备份到 `.uterm/conflicts/<时间>/`，备份没落盘就整轮停下**。`--direction up|down` 覆盖目标那边「上次同步之后改过」的文件前同样先备份。一边是目录、另一边是文件或链接的冲突直接停下，要手动处理。
- **清单不完整就不同步**：那台 Mac 的清单被截断、或有目录读不了（`manifest_incomplete`），本机有目录读不了（`local_read_failed`），都整轮停下、两边不动；可以用 `--exclude` 排除读不了的目录。那台 Mac 上的 uTerm 版本太旧、不报告读失败时，不删本机文件（`manifest_unverified`）。
- **一次删一大批默认拒绝**（`mass_delete_blocked`）：一边整个空了、或一次删掉的文件超过 20 个且超过三成。确认是有意的再加 `--allow-mass-delete`。
- 删目录只删空目录，目录里没同步的内容（构建产物、嵌套仓库、`.env`）不跟着删。
- 同步途中被改过的本地文件这一轮跳过（JSON 的 `workspace.skipped`），下一轮再对账，不会被那边的旧版盖掉。

## 3. 在算力 Mac 上开独立的 Agent Worktree（`workspace spawn-agent`）

```sh
"$UTERMCTL" workspace spawn-agent --branch feat/bg-task
"$UTERMCTL" workspace spawn-agent --branch feat/bg-task --command "xcodebuild test -scheme uTerm"
```

先三向同步工作区（**有冲突就停下**，返回 `sync_conflict` 与冲突列表，先用 `workspace sync` 决定保留哪边），再把 Git 对象打包过去，用 `git worktree add -B <branch>` 在 `/Users/Shared/Workspace/.worktrees/<repo>-<branch>` 建工作树并可选执行命令，JSON 返回 `worktree.worktreePath`。命令的退出码非 0 时整条命令失败。

## 4. 算力卸载与共享编译缓存（`offload`）

```sh
# 先三向同步，再在那台 Mac 上执行；没有在线的算力 Mac 时在本机执行
"$UTERMCTL" offload -- xcodebuild -project uTerm.xcodeproj -scheme uTerm -configuration Debug build

# 成功后把那边的产物拉回本机同一个相对路径（可重复；只能是工作区里的相对路径，不能是 .、.. 或绝对路径）
"$UTERMCTL" offload --pull build/Release/MyTool -- swift build -c release

"$UTERMCTL" offload --no-sync -- make check-cli      # 已由 --watch 常驻同步时跳过前置同步
"$UTERMCTL" offload --require-remote -- make build   # 没有在线的算力 Mac 时报错，不在本机执行
"$UTERMCTL" offload --require-rdma -- make build     # 只有雷电 RDMA 连通时才卸载，否则在本机执行
```

**不让某些 Mac 参与自动选择**：在 `~/.uterm/compute-macs.json` 里列出来，比如跑着线上服务的机器。

```json
{"autoSelectExclude": [{"id": "<macs 里的 id>", "name": "prod-01"}], "whenOffline": "error"}
```

- 名单里的 Mac 再优先也不会被自动选中，工作区登记钉着它时也改走自动选择；用 `-M` 指定时照旧可用，登录与传文件不受影响。
- `whenOffline` 为 `error` 时，没有可用的算力 Mac 就直接报错（`offload`、`shard-test`），不在本机执行；不写或 `local` 时照旧退回本机。
- 文件在但读不懂时报错，不会当成没有名单。

- **前置同步有冲突就停下**（`sync_conflict`），命令不会交给那台 Mac，两边文件都不动。
- **退出码**：那台 Mac 上的命令退出码非 0、被信号终止（`result.exitCode` 为空）或超时，`offload` 都以非 0 退出（`code` 为 `nonzero_exit` / `command_timeout`）。**命令一旦交给那台 Mac，不论成败都不会再在本机重跑**；只有一开始就找不到在线的算力 Mac 时才在本机执行，JSON 里 `offload.mode` 为 `"local"`（在那台 Mac 上执行时为 `"remote"`）。
- **共享编译缓存**：执行时默认注入 `UTERM_CAS_PATH`、`COMPILATION_CACHE_ENABLE_CACHING=YES`、`COMPILATION_CACHE_CAS_PATH=/Users/Shared/Workspace/.uterm/cas-cache`、`LLVM_CAS_PATH`、`SCCACHE_DIR=…/cas-cache-sccache`（在本机回退执行时默认复用 `~/Library/Developer/Xcode/DerivedData/CompilationCache.noindex`）；对 `xcodebuild` 构建/测试命令还会自动把 CAS、Xcode 27 Prefix Mapping（`/^dd` 与 `/^wt`）和关闭 Index Store 以命令行参数注入；不想注入加 `--no-cas`。
- **Xcode `DEVELOPER_DIR` 兜底**：命令含 `xcodebuild` / `xcrun` / `swift` / `make` 且未显式传 `DEVELOPER_DIR=` 时，若远端 `xcode-select -p` 仍指着 `/Library/Developer/CommandLineTools` 而 `/Applications/Xcode.app` 已安装，会自动补上 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`（`shard-test` 同理）。
- `--pull` 的目录产物先解到旁边的临时目录、再整个换上去，失败时本机原来的那份还在。

## 5. 双机分片并行跑单测（`shard-test`）

扫描测试目录中的 `XCTestCase` 子类（类名以 `Tests` 结尾），按 `~/.uterm/test-timings.json` 里的历史耗时贪心装箱，按比例（默认远端 `--remote-ratio 0.65`）切成两个不重叠的分片，两台 Mac 同时跑：

```sh
"$UTERMCTL" shard-test --scheme uTerm --dry-run
"$UTERMCTL" shard-test --project uTerm.xcodeproj --scheme uTerm --test-target uTermTests --configuration Debug
"$UTERMCTL" shard-test --scheme uTerm --remote-ratio 0.75
```

- `--test-target` 与 `--target` 同义；`--configuration` 原样交给 `xcodebuild -configuration`；不想注入 CAS / Prefix Mapping 可加 `--no-cas`。
- 任一分片退出码非 0、超时，或**分到了测试类却一个用例都没跑**（`error: no_tests_executed`），整条命令以非 0 退出；`shards.remote` / `shards.local` 里各有退出码与日志尾部。
- 前置同步有冲突就停下（`sync_conflict`）。那台 Mac 不在线时整套在本机运行。
