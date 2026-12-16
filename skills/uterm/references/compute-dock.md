# 雷电 RDMA 算力与存储底座（`workspace` / `offload` / `shard-test`）

客户端定位、探活、门禁开关见 `SKILL.md`。当用户手边的 Mac（如 MacBook Pro）与另一台配对过的 Mac（如 Mac Studio）通过雷电线直连（80 Gbps RDMA，`7+ GB/s` 零拷贝文件直传）或局域网连接时，这组命令把那台 Mac 变成**即插即用的外挂算力与存储母舰**；**拔线下班离线时，`offload` 与 `shard-test` 均会 0 报错自动退回本机执行**，同一套指令在工位和外出时无缝通用。

也可以从终端环境变量快速识别：在 uTerm 打开的本机终端里默认带有 `UTERM_COMPUTE_DOCK=1`，本机存在活跃雷电 RDMA 端口时额外带有 `UTERM_RDMA_DEVICE`（如 `rdma_en2`）与 `UTERM_RDMA_GBPS`（如 `80`）。

对于检测到雷电 RDMA 激活的用户，`uTerm.app` 与 `utermctl` 会自动在已安装工具的全局规则文件（`~/.claude/CLAUDE.md`、`~/.gemini/GEMINI.md`、`~/.codex/AGENTS.md`）中幂等维护 `<!-- uterm-compute-dock -->` 受管段落（未启用过 RDMA 的普通 SSH 用户零写入）。用户也可随时手动查看、开启或退订自动维护：

```sh
"$UTERMCTL" workspace agent-rules --status
"$UTERMCTL" workspace agent-rules --enable
"$UTERMCTL" workspace agent-rules --disable
```

## 1. 先查看在线算力母舰状态

```sh
"$UTERMCTL" macs --format json
"$UTERMCTL" workspace status
```

- 不传 `-M/--mac` 时，所有算力底座命令都会**自动挑选最优在线母舰**（优先级：`rdmaActive == true` 且 `rdmaLinkGbps` 最高 → 已连接 → 局域网可达）。
- 如果有多台配对 Mac 且要固定某一台，传 `-M <名字或 UUID>`。

## 2. 双机工作区热镜像与规范路径对齐（`workspace`）

两台 Mac 的用户名大小写或家目录往往不同（例如 `/Users/Jacky` 与 `/Users/jacky`），直接同步会导致 Xcode / Swift / Clang 的绝对路径编译缓存全部失效。`workspace init` 会非破坏性地用 `/Users/Shared/Workspace/<org>/<repo>` 统一双机规范路径（本机建符号链接指向原仓库，**绝不移动原目录、不破坏现有 IDE 与 Git Worktrees**），并在母舰初始化共享缓存池 `/Users/Shared/Workspace/.uterm/cas-cache` 与 `.worktrees`。

```sh
# 首次纳管当前仓库（建立 /Users/Shared/Workspace/... 规范软链 + 母舰目录 + 首次增量对齐）
"$UTERMCTL" workspace init

# 毫秒级查看双机连接状态与待同步差异预览（4600+ 文件约 230 ms）
"$UTERMCTL" workspace status

# 执行一次三向增量热镜像（小文件合并走单次 UTB1 二进制批流，>= 1 MiB 大文件自动走 7+ GB/s RDMA QP2）
"$UTERMCTL" workspace sync

# 单向推送 / 单向拉取 / 仅预览
"$UTERMCTL" workspace sync --direction up
"$UTERMCTL" workspace sync --direction down
"$UTERMCTL" workspace sync --dry-run

# 常驻后台监听热镜像（拔线离线自动休眠等待，插线重连自动三向追平）
"$UTERMCTL" workspace sync --watch
```

- **默认跳过构建垃圾**：自动跳过 `.git`、`build`、`DerivedData`、`.build`、`node_modules`、`.claude/worktrees` 等产物目录，可用 `--exclude <glob>` 追加。
- **零数据丢失冲突保护**：若双机离线期间同时修改了同一文件，胜出侧由 `--prefer local|remote`（默认 `local`）决定，**被覆盖侧的原始文件在覆盖前会自动完整归档到 `.uterm/conflicts/<timestamp>/`**。

## 3. 在算力母舰开辟独立 Agent Worktree 沙盒（`workspace spawn-agent`）

需要让后台 Agent 在母舰上独立跑长任务、多分支探索或全量回归测试，同时不污染你当前正在改的工作树时：

```sh
"$UTERMCTL" workspace spawn-agent --branch feat/bg-task
"$UTERMCTL" workspace spawn-agent --branch feat/bg-task --command "xcodebuild test -scheme uTerm"
```

它会自动先把当前工作区与 Git 对象同步到母舰规范仓库，再用 APFS 写时复制（`git worktree add -B <branch>`）在母舰 `/Users/Shared/Workspace/.worktrees/<repo>-<branch>` 秒级拉起独立工作树并可选执行命令，JSON 返回 `worktree.worktreePath`。

## 4. 算力卸载与共享 LLVM CAS 编译缓存（`offload`）

遇到重负载编译、归档或代码生成任务时，优先用 `offload` 把任务卸载到母舰执行：

```sh
# 自动增量同步当前仓库 -> 在母舰执行构建（自动注入 Xcode 27+ LLVM CAS 共享缓存环境变量）
"$UTERMCTL" offload -- xcodebuild -project uTerm.xcodeproj -scheme uTerm -configuration Debug build

# 构建完成后把指定远端产物经 7+ GB/s RDMA QP2 拉回本机对应相对路径（可重复传 --pull）
"$UTERMCTL" offload --pull build/Release/MyTool -- swift build -c release

# 已由 --watch 常驻同步时跳过前置同步 / 强制要求远端在线（禁止回退本机）
"$UTERMCTL" offload --no-sync -- make check-cli
"$UTERMCTL" offload --require-remote -- make build
```

- **共享编译缓存**：远端执行时默认自动注入 `COMPILATION_CACHE_ENABLE_CACHING=YES`、`COMPILATION_CACHE_CAS_PATH=/Users/Shared/Workspace/.uterm/cas-cache` 以及 `SWIFT_ENABLE_PREFIX_MAPPING=YES` / `CLANG_ENABLE_PREFIX_MAPPING=YES`（不想注入可加 `--no-cas`）。
- **无缝离线回退**：拔线或母舰离线时（未传 `--require-remote`），自动退回本机直接执行同一条命令，JSON 响应中 `offload.mode` 为 `"local"`（在线卸载时为 `"remote"`）。

## 5. 双机算力叠加分片并行跑单测（`shard-test`）

跑大型 XCTest 测试套件时，`shard-test` 会扫描测试目录中的 `XCTestCase` 子类，结合 `~/.uterm/test-timings.json` 记录的历史真实耗时，用 LPT 贪心装箱按算力权重（默认母舰 `--remote-ratio 0.65` : 本机 `0.35`）切分为两个互不重叠的分片，**母舰与本机同时开跑**，跑完自动更新历史耗时表：

```sh
# 先预览分片计划（不实际执行测试）
"$UTERMCTL" shard-test --scheme uTerm --dry-run

# 双机并发执行全量 XCTest（默认按 65% 母舰 + 35% 本机切分）
"$UTERMCTL" shard-test --project uTerm.xcodeproj --scheme uTerm --test-target uTermTests

# 自定义算力比例（例如母舰承担 75%）
"$UTERMCTL" shard-test --scheme uTerm --remote-ratio 0.75
```

- 若任一分片存在失败用例，命令返回非 0 退出码并在 JSON 的 `shards.remoteExitCode` / `shards.localExitCode` 及输出摘要中分别给出两边日志尾部，方便直接定位失败测试类。
- 母舰离线时同样自动退回本机单机跑完整测试套件。
