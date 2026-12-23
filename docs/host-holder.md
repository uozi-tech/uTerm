# 主机会话保持进程（`holder/`）与 iOS 后台保活 / 实时活动说明

> 拆自 `CLAUDE.md` 的子系统深度说明；全局硬约束仍保留在 `CLAUDE.md`。

## 1. 主机会话保持进程（`holder/`，Go）

`holder/` 是独立 Go 模块，交叉编译静态无依赖 Linux 二进制 `uterm-holder`（`amd64` / `arm64`），随 App 打包（`make holder` → `uTerm/Services/SSH/HostHolder/Binaries/`，gitignored）。首次连接时经用户同意（`RemoteInstallConsentCenter`）上传至 `~/.local/share/uterm/bin/uterm-holder-<版本>`（免 root），由其持有远程 PTY；与 Mac 本机 `uTermHolder/`（`Helpers/uterm-holder.app`）共享帧协议 `uTermHolder/HolderWire.swift`（**只加帧、不改已有帧**）。

### 架构与关键规则
- **App 侧共享实现**（`uTerm/Services/SSH/HostHolder/`）：`HostHolder`、`HostHolderInstaller`、`HostHolderLink`、`PersistentSSHConnection`（不可用时退回 `SSHConnection`）。目前仅 iOS 终端启用（`MobileTerminalTransportFactory.makeLive`）。
- **版本铁律**：发版后只要改动 `holder/` Go 源码，必须同步递增 `holder/cmd/uterm-holder/main.go` 的 `version` 与 `HostHolder.version`（`HostHolderTests` 强制一致）。
- **会话生命周期**：shell 退出、关标签发 `terminate`、或无客户端连接超过 24 小时（`HostHolder.detachedTimeoutSeconds`）时结束。
- **两种接回机制（`PersistentSSHConnection`）**：
  1. 断线重连（后端对象仍在）：按已收偏移 `HostHolderAttach.fromOffset` 补齐断开期间字节。
  2. App 被系统杀死重启（新建后端）：从主机检查点 `fromStoredCheckpoint` 恢复（`TerminalCheckpointBlob`：影子快照 + 程序状态与程序设的标题（和引擎版本无关，快照解不开时照用）+ 最近 `HostHolder.checkpointScrollbackLines` 行 + 跨引擎回放流，由 `CheckpointingTerminalBackend.saveCheckpoint` 在进后台及每 8 MiB 输出时保存；无检查点则回放主机 16 MiB 缓冲）。
  3. 补发字节以 `TerminalOutputItem.history` 进输出泵（不答查询、不发通知、照收程序状态；新建会话除外）。检查点偏移通过 `TerminalOutputItem.afterFed` + `HostHolderStreamPosition.mark` 在泵锁内对齐，禁止按 tap 字节数推算。
- **不可用主机处理**：非 Linux / 非 amd64|arm64 只读判定不写盘；`KillUserProcesses=yes` 且未开 linger（见 `holder/cmd/uterm-holder/systemd.go`）在 `probe` 失败后留 `.unsupported` 并删二进制，后续直走普通 PTY。
- **iOS 标签归档与重连**：
  - 归档在 `uTermMobile/Screens/Workspace/MobileTerminalTabArchive.swift`（`mobile.restorableTerminalTabs`，仅本机，测试宿主不读写）；Code 页（`MTab.code` / `MobileWorkspace.codes`）归档格式只加不改（`codeTabs` + `activeCodeTab`）。
  - 进后台申请约 30s 宽限（`MobileBackgroundGrace`）发检查点；回前台或 Wi-Fi ↔ 蜂窝切换由 `ConnectionWatchdog` 触发 `ReconnectingTerminalBackend.recheckAfterDisruption`（无感重连，普通 `SSHConnection` 仍走 3s 稳定期）。
- **测试与真机验证**：
  - `make test-holder`（Go 单元 + 真 PTY，带 `GOWORK=off`）；`make test-holder-e2e`（Docker sshd）。
  - App 真连用例 `PersistentSSHConnectionLiveTests`（`TEST_RUNNER_UTERM_LIVE_SSH_PORT`）。
  - 真机/模拟器全链路：`holder/scripts/device-verify.sh --device <udid>`（或 `--simulator <名>`）驱动 `MobileTerminalDeviceVerifyTests`（模拟挂起用 `devicectl device process suspend`）。

## 2. iOS 灵动岛 / 锁屏实时活动与后台继续运行

- **扩展结构**：`uTermLiveActivity`（`com.uozi.uTerm.LiveActivity`，`uTermLiveActivity-Info.plist`），与主 App 仅共享 `uTermActivityShared/TerminalActivityAttributes.swift`。**扩展不编 `uTerm/` 共享源码**，所有文案由 App 算好写入 `ContentState`，扩展内仅用 `Text(verbatim:)`（`SWIFT_EMIT_LOC_STRINGS = NO`）。扩展的 `Set Build Number` 必须与主 App 一致（`verify-mobile-signing` 校验）。
- **App 侧**：`uTermMobile/Screens/LiveActivity/` 下 `TerminalActivityCenter`（实时活动生命周期、本地通知、`uterm://terminal/<id>` 深链接）、`TerminalActivityContent`、`TerminalKeepAlive`（iOS 26 `BGContinuedProcessingTask`，共享租约 `uTermMobile/Shell/ContinuedProcessingLease.swift`）。`UNUserNotificationCenter` delegate 唯一为 `TerminalNotificationRouter`。
- **无 APNs 推送约束**：挂起前推送一次「已暂停」并附 `staleDate` 兜底，ActivityKit 仅在前台创建。普通后台约 25s（提前 5s 推已暂停）；开启后台继续运行时灵动岛由系统「后台继续处理」占位，状态写入其副标题；横屏紧凑态用 `ViewThatFits` 切图标。
- **测试**：`TerminalActivityTests`、`TerminalActivityCenterTests`；真机灵动岛用 `TEST_RUNNER_UTERM_LIVE_ACTIVITY_DEVICE=plain|keep` 跑 `TerminalActivityDeviceTests`，或 Debug 启动参数 `-LiveActivityDebugDemo YES|keep` 配合 `devicectl` 观察 stderr `[live-activity]`。
