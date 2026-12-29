# uTerm 项目开发规范

## 1. 原生多语言与文案目录（必读）

uTerm 是**原生多语言**项目：源语言简体中文（`zh-Hans`），App 界面完整支持 **18 种语言**（`zh-Hans` + 17 种目标语言，完整列表见 `scripts/translations.py` 的 `TARGET_LANGS`）。任何新增或修改面向用户的文字，必须在**同一次改动**里同步更新所有语言与所有位置，不能只改中文留待以后翻译：

| 位置 | 文件 | 核对命令 |
|---|---|---|
| App 界面（macOS + iOS 共用） | `uTerm/Localizable.xcstrings`（18 种语言） | `make sync-strings` → `make check-translations` |
| 共享包 uAppKit | `Sources/<target>/Localizable.xcstrings`（`bundle: .module`） | 改 uAppKit 时同步翻译，发 tag 后升级 |
| Info.plist 权限与名称 | `uTerm/InfoPlist.xcstrings`、`uTermMobile/InfoPlist.xcstrings`、`Config/uterm-holder/<lang>.lproj/`、`uTermRemoteHost/<lang>.lproj/` | 同步所有已支持语言 |
| 命令行客户端 | `scripts/utermctl_src/02_messages.py` 的 `TRANSLATIONS`（5 种：`zh-Hans/en/zh-Hant/ja/ko`，改完跑 `make build-utermctl` 生成 `scripts/utermctl`） | `make check-cli` |
| README | `README.md` + `README.{en,zh-Hant,ja,ko}.md`（5 份） | 改一份同步改全部 5 份 |
| 官网 / App Store（维护者私有） | `internal/website/`、App Store Connect | `internal/website/scripts/build-i18n.py --check` |

有意只用中文的：`CHANGELOG.md`、`docs/`、`skills/`、日志、断言消息、`#Preview`、测试、代码注释、提交说明。

- **写法规则**：
  - 接收 `String` 参数的位置（`SettingsRow` / `MInsetRow` / `UDButton` 标题、模型返回展示文案、`errorDescription`、`NSAlert`）必须包 `String(localized: "…")`；SwiftUI 直接接收字面量 / `LocalizedStringKey` 的无需再包。
  - 整句插值，禁止 `"…" + x`；并列分隔符用 `String(localized: "、", comment: "并列项之间的分隔符")`；数量 `Int` 直接插（走复数），**标识类整数**（端口、PID、版本、错误码、核对码）插 `String(x)` 避免千分位；歧义短词加 `comment:` 或显式 key。
  - **禁止拿显示文字做比较/前缀匹配**，一律用错误类型或 code；示例终端输出用 `Text(verbatim:)`；发给大模型的提示词用中文，要求回复跟随 `AgentReplyLanguage.displayName`。
  - 术语统一：主机 `host/主機/ホスト/호스트`、中继 `relay/中繼/リレー/릴레이`、远程控制 `Remote Control/遠端控制/リモート操作/원격 제어`、标签页 `tab/分頁/タブ/탭`、会话（终端）`session/工作階段/セッション/세션`、对话（AI）`conversation/對話/会話/대화`；句中「」引用的设置名须与该设置译名一致。
- **抽取与合并**：勿用 `xcstringstool sync`（会删光未翻译空壳）。一律跑 `make sync-strings`（双端编译出 `.stringsdata` → `scripts/sync-strings.swift` 逐字节对齐 Xcode 格式）；`make check-strings` 只核不写；缺失翻译走 `python3 scripts/translations.py missing --out todo.json` → 翻译 → `merge` → `make sync-strings` → `make check-translations`。
- **辅助进程文案子集**：`uTermRemoteHost` 与 `uTermShellAgent.xpc` 通过 `Subset Strings`（`scripts/subset-strings.py`）只打包本 target 用到的子集；两者的 `SWIFT_EMIT_LOC_STRINGS` 必须保持 `YES`，且代码里**禁止按变量取文案**（编译器抽不出 key）。裸可执行文件 `uterm-ssh` 经 `uTermSSH/SSHHelperBundle` 从外层 `uTerm.app` 取文案。

---

## 2. Vendored 依赖、Markdown 与 SSH 栈

### `vendor/`（二进制不进版本库，`make build` / `test*` 自动前置检查）
- **`vendor/libghostty-spm`**（终端引擎）：带本地补丁的 fork；`make engine` 按 `ENGINE.lock` 取 zip 或自动现编（约 15 分钟，`make clean` 不动 `vendor/`）。升级前必读 `vendor/libghostty-spm/UTERM-PATCHES.md` 与 `BUILD.md`。**升级算协议变更**：`ENGINE.lock` 的 `engine_version` 必须与 `TerminalEngineVersion.current` 一致（`TerminalEngineLockTests` 守门）。
- **`vendor/markdown-core`**（Metal Markdown 核心，Odin）：App 内全部 Markdown（Code 会话记录、文件预览、所有 Agent/控制台聊天、计划卡片）统一由它渲染，**已无旧 SwiftUI 渲染器与 `swift-markdown`**。`make mdcore` 按 `MDCORE.lock` 取 zip 或用 Odin 现编（`brew install odin`）。
  - **单宿主、单色红线**：通用宿主只有 `MarkdownDocumentView`（共享逻辑在 `MarkdownDocumentView+Shared.swift`，平台壳各留一份）；会话记录与聊天共用子类 `AgentTranscriptMetalView` + `AgentTranscriptMetalMessages` + `AgentTranscriptChatFeed`，**禁止再复制第二份宿主或协调器**；配色统一取 `MarkdownDocumentStyle.Colors.document(on:)`。
  - `Packages/MarkdownCore` **仅链进 `uTerm` 与 `uTermMobile`**，测试 target 不直接声明它。补丁见 `vendor/markdown-core/UTERM-PATCHES.md`。
- **`vendor/CodeEditTextView`** / **`vendor/tree-sitter-grammars`** / **`vendor/libjuice`** / **`vendor/kcp`** / **`vendor/uterm-zstd`**：各有 `UTERM-PATCHES.md` 或同步脚本（`scripts/sync-vendored-grammars.sh`）。`kcp` 升级算协议变更；`uterm-zstd` 目录名**不能改为 `zstd`**（会与 uTable 远程 `facebook/zstd` 冲突）。

### SSH 栈（`USSHKit` / `USSHCore` / `NIOSSH`，在 `uAppKit` 内）
- 本工程只通过 `uAppKit`（`upToNextMinor`）引入 SSH 栈，**禁止在本工程直接引用上游 `swift-nio-ssh`**；补丁与用法见 `uAppKit` 的 `ThirdParty/README.md` 与 `docs/ssh-stack-migration.md`。
- **macOS 动态框架约束（`Packages/USSHStack`）**：`uTerm` 与 `Helpers/uterm-ssh` 仅声明 `USSHStack` 动态 product，共享 `Contents/Frameworks/USSHStack.framework`。
  - `uTerm`、`uterm-ssh` 及各测试 target **禁止再直接声明** `USSHKit` / `USSHCore` / `USSHTestServer` / `SwiftASN1` / `_CryptoExtras` 等静态 product（源码照常 `import`），否则会生成重复动态库或双份类型元数据。
  - 禁止其他包引入 `swift-collections`（`CodeEditTextView` 补丁 #5 专门规避）。
  - `make archive` 需带 `ARCHS=arm64`；iOS 仍静态链；`uTermRemoteHost` **不可链包内动态库**。

---

## 3. 前置 IPSec VPN

详见 [`docs/ipsec-prehop.md`](docs/ipsec-prehop.md)。核心硬约束：
- 建连只经 `SSHClientFactory` → `VPNConnector.firstHop`，凭据不全一律报错，绝不回退直连；Mac 经 VPN 的终端不交给 `uterm-ssh`（避免网关踢旧隧道）。
- 表单改动涉及协商字段须同步 `VPNDraft.changesNegotiation`；iOS 侧 lwIP 与 `libjuice` 同链时函数撞名在 `vendor/libjuice` 侧处理。
- **刻意不往前摆（维护者定）**：`CHANGELOG.md`、发布日志、README、官网、App Store 介绍、命令行表格与技能文档**均不提 VPN**（`--json` 照常含 `vpn` 字段）。
- **持久化名永不改**：SwiftData 模型名为 `HostGateway`（`typealias VPNProfile`，CloudKit `CD_HostGateway`），外键字段 `gatewayID`（`#Predicate` 必须写 `gatewayID`），钥匙串后缀 `gateway…`。

---

## 4. iOS / macOS 共享代码与子系统约定

- **单份逻辑原则**：两端的模型、状态机、协议、数据操作放 `uTerm/` 共享，`uTermMobile/` 仅留 UIKit/iOS 视图与平台桥接。`uTerm/` 为 Xcode 16 同步组，默认同时编入 `uTerm` 与 `uTermMobile`；mac-only 文件须加入 `project.pbxproj` 中 `10C0DE0000000000000000C0`（`Exceptions for "uTerm" folder in "uTermMobile" target`）的 `membershipExceptions`；被控端 `uTermRemoteHost` 使用显式包含列表。共享文件禁裸 `import AppKit`/`UIKit`（需 `#if canImport`），iOS 未链 `UPaneGroups`；模块默认 `@MainActor`，纯值类型/纯函数/`static let` 表标 `nonisolated`（`uTermFiles/` 下 `RemoteFileService*` 在 `46494C455300000000000002` 对 iOS 排除）；共享类型勿与 SwiftUI/系统类型同名（如 `PreferenceKey`）。
- **全局底座不变式**：
  - 偏好键全在 `Core/Preferences/DefaultsKey.swift`，**已有键字符串值永不改**（`DefaultsKeyTests` / `DefaultsKeyLintTests` 拦截裸 key）。
  - 启动引导 `App/AppBootstrap`（`startCore` → 平台步骤 → `finishCore`）顺序勿动；数据写操作走 `ServerProfileStore` / `GroupStore` / `SSHKeyLibrary`；建连凭据**只走** `SSHAuthResolver.resolveForConnect`（缺跳板机凭据直接报错，绝不直连）。
- **终端**：画面归 GhosttyKit，读状态归 `ShadowTerminal`（libghostty-vt），分流/应答/回放统一由 `TerminalOutputPump` 管理（**禁止第二份分流或回放**；`ShadowTerminal` 回调内禁止再调 `feed`/`resize`/`restore`）。输入与 resize 统一走 `TerminalInputChannel`（不阻塞主线程）。
- **SFTP 与配对 Mac 文件/命令**：共享 `FileBrowserModel` + `SFTPSession.make`。配对 Mac 走远控消息 48/49 与 `uTermFiles`（详见 [`docs/cli-and-skills.md`](docs/cli-and-skills.md)）；辅助进程忽略 `SIGCHLD`，子进程退出用 `ExitWatch` 勿用 `waitpid`；**反向文件共享**仅放行 `RemoteFileSharingStore` 中逐台授权目录（默认只读、禁整台开放、`UTERM_SESSION_ID` 只放终端号不放设备名）。
- **远控设备组（「我的设备」）**：全 App 唯一 `RemoteDeviceGroupService` 单例；移除/加组/离开必须走 `RemoteGroupOwnerCheck` 验证入口（`RemoteGroupOwnerCheckLintTests` 拦截）；被控端从不读名册；核对码永远在「做信任决定」的一端输入。完整规范见 [`docs/remote-device-group.md`](docs/remote-device-group.md)。
- **Provider**：协议见 [`docs/provider-protocol-v1.md`](docs/provider-protocol-v1.md)（非端到端加密，密钥由 Provider 下发）。账户/密钥/令牌**只存本机钥匙串，不进 SwiftData、不同步**；通道唯一入口 `ProviderChannelOpener.open(_:)`；屏幕复用 `RemoteDesktopExternalSource` + `RemoteDesktopSession`（视图不得直接判 Provider 类型）；命令行经 `ControlHost` 与 SSH 主机共用 `resolveHost`；入口按 `ProviderTarget.entryPoints`（`features`）判定；**公开仓库不写任何具体 Provider 名称或域名**；改协议需同步 `docs/provider-protocol-v1.md`、`skills/uterm-provider/references/protocol.md`（有测试核字节一致）与 `provider-testserver/`（`make test-provider-server` / `make test-provider-e2e`）。
- **远控进程 `uTermRemoteHost/` 与中继 `relay/`**：被控端只能经 `RemoteHostSessions` 读终端；XPC 协议只加不改且所有回调闭包标 `@Sendable`；辅助功能权限只经 `RemoteHostPermissionSource` 查询申请；进程身份走 `AppIdentity`（派生自 `UTERM_BUNDLE_ID`）；`relay/` 为独立 Go 模块（测试带 `GOWORK=off`，端到端 `make test-relay-e2e`，私钥严禁入日志）。完整约束、系统验证框 `kCGSSessionSecureInputPID` 教训与实测清单见 [`docs/remote-control-notes.md`](docs/remote-control-notes.md) 与 `relay/PROTOCOL.md`。
- **雷电 RDMA**：现状、驱动硬约束与实测清单见 [`docs/remote-thunderbolt-rdma-plan.md`](docs/remote-thunderbolt-rdma-plan.md)，C 核心离线测试 `make test-rdma-core`。
- **主机会话保持进程 `holder/`、远程写入门禁与 iOS 实时活动**：
  - 改 `holder/` Go 源码后发版必升版本（`holder/cmd/uterm-holder/main.go` 与 `HostHolder.version` 一致，`HostHolderTests` 守门）；帧协议 `uTermHolder/HolderWire.swift` 只加不改。
  - **往主机放东西一律先问用户（维护者定）**：任何自动往 SSH 主机写文件的行为必须走 `RemoteInstallConsentCenter`（拒绝 = 停用并清理已装组件，只读探测不用问）。
  - `uTermLiveActivity` 扩展不编 `uTerm/` 共享源码，文案由主 App 写入 `ContentState`，扩展内仅 `Text(verbatim:)`。
  - 完整机制与测试见 [`docs/host-holder.md`](docs/host-holder.md)。
- **Code 里的会话（`agentd`）**：协议、常驻进程、派出的任务、「同一个会话只有一边在写」（`AgentSessionWriters`）见 [`docs/agent-session.md`](docs/agent-session.md)，放到 SSH 主机上的那一份见 [`docs/agent-ssh.md`](docs/agent-ssh.md)；包里必须带着执行程序，缺了构建就停下；它给的每一项能力接没接都登记在 `scripts/agentd/coverage.json`，新增、接上或去掉一项时同一个提交里改（`make check-agentd` 核对，见该文档「能力登记」）；某台主机上跑不了时说明原因、给「打开终端」，**不得再加终端里的退路**（旧版留在终端里的会话接回成普通终端标签页）。
- **内嵌的 Tolo**（可选，包里没带就没有入口）：起停、数据、快捷键归属见 [`docs/tolo-embed.md`](docs/tolo-embed.md)；改 `ToloLauncher` 后跑 `scripts/tolo-detached-check.sh`。
- **Bot**（长期驻留的会话，取代旧版控制台；聊天与远控那一层沿用 `Console…` 的名字）：见 [`docs/bots.md`](docs/bots.md)，旧控制台的数据只读不改；终端文件预览（OSC 6975 / `uterm-open`）见 [`docs/terminal-file-preview.md`](docs/terminal-file-preview.md)。

---

## 5. CloudKit Schema

两端 entitlements 将 `iCloud.com.uozi.uTerm` 固定在 **Production**（禁止给 Debug 单独切 Development，否则同一本地库来回切换会重置镜像并整库重传）。Production 不支持自动建字段，**任何新增/改名 `@Model` 属性后及发版前必须运行 `make check-cloudkit-schema`**（新增 `@Model` 唯一注册点：`uTerm/Core/Persistence/ModelRegistry.swift`；`ChatSession` / `ChatMessageRecord` 在 `uAppKit/Sources/AgentKit` 中，找不到 checkout 会报错退出不降级）。

Mac 主程序必须**直接链接 CloudKit**（uTerm target 的 `OTHER_LDFLAGS`，构建时 `scripts/check-cloudkit-link.sh` 会查）。沙盒只给链接了它的 App 放行 `com.apple.cloudd`；我们只经 SwiftData 用它，不写明就不会链接，签名和权限都对，同步却一直连不上（`CKErrorDomain` 6，launchd 日志里 `denied lookup: name = com.apple.cloudd … Sandbox restriction`）。

运行中同步靠推送：两端 entitlements 都要有推送权限（Mac 是 `com.apple.developer.aps-environment`，iOS 是 `aps-environment`），启动时调 `registerForRemoteNotifications()`。缺了只在启动和切回前台时拉一次，看上去就是「重启才同步」。导入写库不经 `ModelContext`，没有 `didSave`，也不发属性变化的观察通知：AppKit 界面取数一律走 `ModelQuery`（它经 `StoreImports` 听导入）；另存属性值、或只拿着一个模型对象的视图要读 `importRevision`；正在填的表单不能因为导入重建（`ImportedHostRefreshTests`）。

报漂移时修复流程（需先 `xcrun cktool save-token --type management`）：
```sh
python3 scripts/check-cloudkit-schema.py --emit-schema /tmp/uTerm.ckdb
xcrun cktool import-schema --team-id <TEAM> --container-id iCloud.com.uozi.uTerm --environment development --file /tmp/uTerm.ckdb
# CloudKit Console → Development → Schema → Deploy Schema Changes… → Deploy to Production
make check-cloudkit-schema
```

---

## 6. 版本号、Build 号与发版

- **`MARKETING_VERSION` 双真值源**：macOS 在 `Config/Version.xcconfig`（project 级），iOS 在 `Config/VersionMobile.xcconfig`（target 级覆盖），`main.feat` 前两段必须对齐，勿在 pbxproj 手写。统一用 `make print-version[-mobile]` / `set-version[-mobile]` / `bump-{patch,minor,major}[-mobile]`（底层 `scripts/bump-version.sh`）。
- **`CFBundleVersion`（build 号）**：由 `Set Build Number` Run Script 在构建期计算 `git rev-list --count HEAD + Config/BuildNumberOffset`（偏移量只增不减）。5 个 target（`uTerm`、`uTermMobile`、`uTermRemoteHost`、`uTermLiveActivity`、`uTermWindowProxy`）各有一份副本，改脚本须 5 处同步；App target 须保持 `ENABLE_USER_SCRIPT_SANDBOXING = NO`。
- **一次构建只用一个号**：所有 `xcodebuild` 调用须带 `$(BUILD_NUMBER_ARG)`（`UTERM_BUILD_NUMBER=$(BUILD_NUMBER)`），防止构建途中提交导致主程序与 `uTermRemoteHost` build 号不一致而拒服。
- 发版目标与私有脚本在 gitignored 的 `internal/release.mk`。

---

## 7. 构建加速、测试、性能探针与画廊

- **Xcode 27 CAS + Prefix Mapping**：`Makefile`（`XCODE_CACHE_ARGS`）与 `scripts/utermctl`（`offload` / `shard-test` / `spawn-agent`）已默认开启全局共享 CAS、`/^dd` + `/^wt` Prefix Mapping 与关闭 CLI Index Store；测试通过 `testRepoRoot()` + `TEST_RUNNER_UTERM_REPO_ROOT` 定位仓库根。直接手敲 `xcodebuild test-without-building` 时务必带上 `TEST_RUNNER_UTERM_REPO_ROOT="$PWD"`，且**不要加 `CODE_SIGNING_ALLOWED=NO`**（Keychain 用例会失败）。
- **常用测试与校验命令**：
  - `make test-fast` / `make test-mobile-fast`：并行全跑 + 失败串行复核（钥匙串用例锁屏必败 `-25308`）。
  - `make offload-build` / `make shard-test` / `make test-dock`：雷电/局域网算力 Mac 卸载构建与并行测试（离线自动回退本机）。
  - `make check-cli` / `make check-scripts` / `make check-skills` / `make check-translations` / `make check-strings` / `make test-rdma-core` / `make test-holder` / `make test-provider-server` / `make test-provider-e2e`。
- **性能探针与测试宿主纪律**：
  - **测试宿主隔离红线**：测试宿主与正式版共用沙盒容器、偏好与钥匙串——测试内 `ModelConfiguration`（含内存库）必须显式传 `cloudKitDatabase: .none`（否则假数据会推上线上 CloudKit），禁止写 `UserDefaults.standard` / `AccentState.shared`，远控存储只走 `RemoteLocalState`（`TestModelConfigurationLintTests` / `RemoteLocalStateLintTests` 守门）。
  - 列表/滚动探针跑法、P1–P12 纪律与未决账见 [`docs/scroll-perf-findings.md`](docs/scroll-perf-findings.md)；iOS 测试配置与坑见 `uTermMobileTests/README.md`。
  - 测试宿主默认关闭窗口进出场动画（`TestHostWindowAnimations.swift`），禁止在用例中重新打开 `NSAutomaticWindowAnimationsEnabled`（防 GCD 线程耗尽）。
  - Ghostty 测量用例默认跳过（`TEST_RUNNER_GHOSTTY_MEASURE=1` / `UTERM_MEASURE=1`）；真机测试勿碰非指定设备，设备锁屏时 xcodebuild 会直接退出。
- **界面画廊（`make gallery` / `make gallery-diff`）**：macOS 快照目录在 `uTermTests/Support/UICatalog/`（全假夹具不连真机，终端/Metal 记录标 `live: true`），iOS 对应 `StyleGalleryTests` / `PromoGalleryTests`（`UTERM_STYLE_SHOTS_DIR`）。
