## 原生多语言项目（必读）

uTerm 是**原生多语言**项目：源语言简体中文，同时完整支持 **English、繁體中文（台湾）、日本語、한국어**。任何新增或修改面向用户的文字
（界面、报错、通知、权限说明、命令行输出、README、官网、商店介绍），都要**同一次改动里把所有语言、所有位置一起更新**，
不能只改中文、留着「以后再翻」。具体写法与流程见下面「文案目录」一节的「多语言」。要同步的位置：

| 位置 | 文件 | 核对 |
|---|---|---|
| App 界面（两端） | `uTerm/Localizable.xcstrings` | `make sync-strings` 后 `make check-translations` |
| 共享包 | uAppKit 各 target 的 `Sources/<target>/Localizable.xcstrings`（`bundle: .module`） | 改 uAppKit 时一起翻，发新 tag 后升级引用 |
| 权限说明等 Info.plist 文字 | `uTerm/InfoPlist.xcstrings`、`uTermMobile/InfoPlist.xcstrings`、`Config/uterm-holder/<语言>.lproj/`、`uTermRemoteHost/<语言>.lproj/` | 新增 `NS…UsageDescription` 时四种语言都要写 |
| 命令行客户端 | `scripts/utermctl` 的 `TRANSLATIONS` 表 | `make check-cli` |
| README | `README.md` + `README.en.md` / `README.zh-Hant.md` / `README.ja.md` / `README.ko.md` | 改一份就改全部五份 |
| 官网（维护者私有） | `internal/website/index.html` + `locales/<语言>.json` | `internal/website/scripts/build-i18n.py --check` |
| App Store 介绍（维护者） | App Store Connect 里各语言的描述、关键词、截图 | 发版 skill 里核 |

有意只用中文的：`CHANGELOG.md`、`docs/` 设计文档、`skills/` 技能文档（给 AI 读的）、日志、代码注释、提交说明。
新加一种语言要改：上表全部位置 + pbxproj 的 `knownRegions` + `AppLanguage` + holder 的拷贝脚本 + `scripts/translations.py`
与 `build-i18n.py` 的语言表。

## Vendored 依赖

- `vendor/libghostty-spm`：终端引擎。上游 `Lakr233/libghostty-spm` 的 fork（基线 tag `2.2.2026113001` / `258187b3`，Ghostty `4344d66f`；我们提的回放入口、滚动小修、逐像素平滑滚动、松手续速与同拍上屏、触控屏 Mac 的滚动五个 PR 都已在这一版里），pbxproj 以 `XCLocalSwiftPackageReference` 引用，两个 App target 依赖它的 `GhosttyTerminal` / `GhosttyKit` / `GhosttyVt` 三个 product。fork 的原因：引擎要带我们的补丁（`Patches/ghostty/` 的 0024 保色相最低对比度，改 Ghostty 的 shader；0025 空闲后的第一帧当场画、0026 按键的回显那一帧也当场画，Mac 上打字回显和拖选不等 vsync；0027 已有下划线的链接悬停时不改画成双线；逐像素平滑滚动现在是上游的 0022，「带着这一步滚动的那一帧交到图层了」的信号是上游的 0023，iOS 系统滚动靠它和 UIKit 同一拍提交）；Swift 层要改 internal 的东西（surface 生灭回调、wakeup 重画、自写惯性、按键过滤）；libghostty-vt 要和 GhosttyKit 在同一棵打过补丁的源码树上编，影子终端和画面才逐格一致。**二进制不进版本库**：`make engine`（`scripts/fetch-ghostty-engine.sh`，自测 `scripts/fetch-ghostty-engine.test.sh`）按 `vendor/libghostty-spm/ENGINE.lock` 取 zip、校验 sha256、解到 `BinaryTarget/`，已是那一份就不动；`make build` / `archive` / `test*` / `archive-mobile` 等都先依赖它，`make clean` 不动 `vendor/`。zip 从 `UTERM_GHOSTTY_ARTIFACTS` 指向的目录取（维护者的目录在 `internal/config.mk`；不发布二进制，别人本地现编），取 zip 不联网；**取不到 zip（新克隆、换机器）时 `make engine` 自动退到从上游源码现编**（`make engine-build` = `scripts/build-ghostty-engine.sh`，自测 `scripts/build-ghostty-engine.test.sh`；按 `ENGINE.lock` 的来源几行取 tag / Ghostty 提交 / Zig，只编 macOS + iOS，约 15 分钟、要联网，stamp 记 `local-build <engine_version>`，不核 sha256；`UTERM_GHOSTTY_NO_BUILD=1` 关掉；发版用测过的 zip，不用现编的）。新克隆的仓库没跑 `make engine` 之前 Xcode 会报 binaryTarget 路径不存在。补丁清单与升级步骤见 `vendor/libghostty-spm/UTERM-PATCHES.md`（升级前必读，不要整目录覆盖 `Sources/`），从上游 tag 编出两个二进制的步骤见 `vendor/libghostty-spm/BUILD.md`。**升级算协议变更**：`ENGINE.lock` 的 `engine_version` 与 `TerminalEngineVersion.current` 必须一字不差（两端的 `TerminalEngineLockTests` 拦着），两端快照格式不同时远控镜像改发回放流（两端都声明 `terminal-replay` 才行，`RemoteTerminalReplay`；有一端是这之前的版本就照旧拒绝镜像），holder 检查点的二进制快照解不开、改用退出时另存的回放流接回画面（只改渲染的补丁记进 `TerminalEngineVersion.sameSnapshotFormat`，两样都照常）。
- `vendor/CodeEditTextView`：上游 `CodeEditApp/CodeEditTextView` 的 vendored 副本（基线 `0.12.1`）。vendor 的原因：上游 `TextLayoutManager+Layout.swift` 的 `layoutLine` 把 `inout maxFoundLineWidth` 遮蔽成局部变量，量到的行宽写进副本后丢弃 → `maxLineWidth` 恒为 0 → 不折行时文档视图宽度永远等于视口宽，**横向滚动完全不可能**。涉及 private 方法与 internal 属性，包外改不了也 override 不了（`updateFrameIfNeeded()` 是 public 非 open）。补丁清单与升级重放见 `vendor/CodeEditTextView/UTERM-PATCHES.md`。
- `vendor/tree-sitter-grammars`：python / javascript / yaml / toml / ini 五套 grammar 打成一个包（各自 pin 的上游 commit 写在它 `Package.swift` 的头注释里）。vendor 的原因：上游每套 grammar 自己的 `Package.swift` 用 `FileManager.fileExists("src/scanner.c")` 条件加 scanner，而 SwiftPM 求值 manifest 时 cwd 不是包根、这个判断恒为 false → scanner 漏链。这里改成 vendor 一份 C 源 + 手写硬编码 sources 的 manifest 一次绕开。另带一个本地补丁 `patches/scanner-serialization.patch`（python / yaml 的 external scanner 序列化越界）。升级跑 `scripts/sync-vendored-grammars.sh`——pin 的 commit 在脚本里，它会在同步后重放 `patches/` 下的补丁。

- `vendor/libjuice`：上游 `paullouisageneau/libjuice` v1.7.4，纯 C 的 ICE（打洞），MPL-2.0，带一处本地补丁（触发检查立即发，`src/agent.c` 里标着 `uTerm patch #1`）。vendor 的原因：上游只有 CMake，这里手写 `Package.swift` 接进两个 App。升级步骤与合规说明见 `vendor/libjuice/UTERM-PATCHES.md`。
- `vendor/kcp`：上游 `skywind3000/kcp` 2.1.1，纯 C 的可靠重传（公网直连上跑控制消息和终端，视频不走它），MIT，代码未改。vendor 的原因同上。两端版本不同可能不兼容，升级算协议变更，见 `vendor/kcp/UTERM-PATCHES.md`。
- `vendor/uterm-zstd`：上游 `facebook/zstd` v1.5.7，**只有解压部分**（`lib/common` + `lib/decompress` 里解压用的 9 个 `.c` 与头文件，arm64 代码段约 63 KB），BSD，代码未改（`MANIFEST.sha256` 逐个核对）。vendor 的原因：Codex CLI 把 7 天没动过的会话记录压成 `.jsonl.zst`，「历史会话」要在 App 里解开，Apple 的 Compression 框架没有 zstd，依赖闭包里也没有。手写 `Package.swift`（product `CZstd`）接进两个 App。升级见 `vendor/uterm-zstd/UTERM-PATCHES.md`。目录不能叫 `zstd`（与 uTable 的远程 `facebook/zstd` 包身份冲突，`uozi.xcworkspace` 解析失败）。
- `vendor/markdown-core`：上游 `pluk-inc/markdown-preview`（MIT）的 `markdown-core/` 子目录，钉在 `137c73c7`（2026-12-11）：Odin 写的
  Markdown 核心（md4c 解析 + CoreText 排版 + Metal 画字，C 接口 `include/mdcore.h`，模块 `MDCore`）。App 里所有的 Markdown 都是它画的（2026-12-19 起旧的 SwiftUI 渲染器
  已删）：两端 Code 的会话记录（Mac 是 Code 窗口，iOS 是底部标签栏的 Code 页）、Markdown 文件预览、聊天（Mac 侧栏 Agent、终端 Agent、iOS Agent、两端控制台；整段对话一个
  文档，一打开交最近 400 条、往上翻再往前接，`ChatTailWindow`）、控制台计划卡片里的字（按内容定高，`MarkdownDocument(fitsContent:)`）。
  通用的宿主视图只有一个名字 `MarkdownDocumentView`，两端接口相同：换文档、排版、滚到某处、摆槽、可点的框、量高这些一样的写在共享的
  `MarkdownDocumentView+Shared.swift`，各端的文件（Mac `uTerm/Features/Markdown/MarkdownDocumentView.swift`，mac-only；iOS
  `uTermMobile/Screens/Markdown/MarkdownDocumentView+iOS.swift`）只留滚动视图、鼠标 / 触摸、菜单、滚动时跟不跟末尾。画帧循环、样式（`MarkdownDocumentStyle`，含代码高亮）、
  图片（`MarkdownDocumentImages`）、核心调用（`MarkdownCoreHandle`）、大纲（`MarkdownOutline`）两端共用，都在 `uTerm/Features/Markdown/`；
  **别再复制一份宿主**，用处不同的东西（行内图、读屏分项、跟着末尾）经它的配置接。会话记录与聊天是它的一层子类 `AgentTranscriptMetalView`
  （两端共用）加 SwiftUI 那一层 `AgentTranscriptMetalMessages`（喂它的是 `AgentTranscriptFeed`：记录、`AgentChatFeed`、`ConsoleChatFeed`；
  **一份协调器、一份宿主，别为某个聊天再复制一份**）。两个聊天数据源共用 `AgentTranscriptChatFeed`（槽的内容由数据源自己给，`slotView`）；
  是记录还是聊天、空着时说什么、垫不垫底这些界面配置由外壳经 `AgentTranscriptBehavior` 传，别塞回数据源。颜色只有
  `MarkdownDocumentStyle.Colors.document(on:)` 一份，所有界面一样（气泡浅灰、代码块不垫底只有描边、行内代码与表头 3% 的底），
  **别再按界面分**，换底色要整份重取；文件预览与卡片里的一段字是 `MarkdownDocument`（SwiftUI 那一层，两端共用）。只取编译要的部分（测试、对照工具、跑分不取，`scripts/sync-markdown-core.sh` 同步）；公式排版的预编 Rust 库
  `pkg/ratex/lib/libmdcore_math.a` 照上游原样带着（双架构，编时只取 arm64）。**二进制不进版本库**：`make mdcore`（`scripts/fetch-mdcore.sh`，
  自测 `scripts/fetch-mdcore.test.sh`）按 `vendor/markdown-core/MDCORE.lock` 从 `UTERM_MDCORE_ARTIFACTS` 取 zip、核 sha256、解到
  `Packages/MarkdownCore/BinaryTarget/MDCore.xcframework`；取不到 zip、或源码和出 zip 时的不一样（清单的 `source_sha256`）就用 Odin 现编
  （`make mdcore-build` = `scripts/build-mdcore.sh`，约 3 分钟，要 `brew install odin`，`UTERM_MDCORE_NO_BUILD=1` 关掉）；只编 arm64，
  macOS 26.0 + iOS 18.0（真机、模拟器；上游只编 macOS，iOS 的步骤在我们的脚本里，公式库没有 iOS 版、换成 `scripts/mdcore/math_stub.c`，公式画成源码）。
  `make build` / `archive` / `test*` / `archive-mobile` / `gallery` 都先依赖它。Swift 侧是本地包 `Packages/MarkdownCore`（`import MarkdownCore`
  转出 `MDCore`），**只链进两个 App（`uTerm`、`uTermMobile`）**，测试 target 不声明它（同 USSHStack 的理由），用宿主 App 里的那份。
  它带的 Rust `compiler_builtins` 和 GhosttyKit 里 Zig 的 compiler-rt 有 177 个同名内建函数，都是 weak / private extern，链接不冲突；
  md4c 的公开符号由上游 `build.sh` 改名成 `mdcore_*`（工程里已不再有 swift-markdown，改名也免得和别的包里的 cmark 撞）。补丁清单、升级步骤、合规见
  `vendor/markdown-core/UTERM-PATCHES.md`，编法见同目录的 `BUILD.md`。

### SSH 栈（USSHKit / USSHCore / NIOSSH）在 uAppKit 里

三层都在 uAppKit（`github.com/uozi-tech/uAppKit`，按版本引用，当前 `upToNextMinor` 2.3.0；工程与 `Packages/USSHStack` 的版本要求要一致）里，本工程只引用 uAppKit 这一个包：`USSHKit`（产品层：主机密钥库与策略、
凭据与私钥导入、`-L` 隧道、文件传输、错误文案）→ `USSHCore`（我们自己写的客户端层：连接、认证、exec / PTY 句柄、
direct-tcpip、远程转发、SFTP、RSA / DH / AES-CTR 等算法，没有面向用户的文字）→ `NIOSSH`（Apple swift-nio-ssh 0.15.2
的源码作为 uAppKit 的 target 编进去，带 15 个补丁，上游自己的测试一起编成 `NIOSSHTests`）。`USSHKit` 用
`@_exported import USSHCore` 转出客户端层，App 里 `import USSHKit` 就够。补丁存成 `.patch` 放在 uAppKit 的
`ThirdParty/swift-nio-ssh/patches/`，由 `Tools/ssh-stack/sync.sh` 在上游基线上重放（`check` 核对、`apply` 升级）；
**补丁清单与升级步骤见 uAppKit 的 `ThirdParty/README.md`，升级上游前必读。** App 侧怎么用这些接口（窗口 = 包长 × 64、
错误怎么判断要不要重连、`SFTPPath`）见 uAppKit 的 `docs/ssh-stack-migration.md`。
- 测试要 SSH 服务端时用 uAppKit 的 `USSHTestServer`（进程内，带 SFTP、故障注入）；它编在 `USSHStack.framework` 里
  （见下），所以随 macOS 的 App 发布，iOS 不链它。
- **别再在本工程（或任何依赖 uAppKit 的 App）里引用上游的 swift-nio-ssh 包**：模块会和 uAppKit 里的同名 target 重名。

来历：2026-06 起 Citadel 与 Wellz26 的 swift-nio-ssh fork 在本仓库 `vendor/`，2026-09 拆成 fork 仓库，2026-11 并进
uAppKit；2026-11 底 uAppKit 2.0.0 换成跟 Apple 上游的 NIOSSH 加自写的 USSHCore，Citadel、它的补丁与 `Citadel` product
删除（不兼容升级，所以版本要求是 `upToNextMinor` 而不是 `from`）。

**macOS 上 SSH 栈是一个动态 framework**：本地包 `Packages/USSHStack`（只有一个空 target，`type: .dynamic` 的 product，依赖 uAppKit 的
USSHKit 与 USSHTestServer，整个闭包——USSHKit / USSHCore / NIOSSH / USSHTestServer / swift-nio / swift-crypto 含 BoringSSL /
swift-asn1 / BigInt / swift-log / swift-collections 的 DequeModule——链进 `Contents/Frameworks/USSHStack.framework`）。主程序 `uTerm` 与 `Helpers/uterm-ssh` 都只声明
这一个 product、都从那里加载（uterm-ssh 的 rpath 是 `@executable_path/../Frameworks`，`Embed Frameworks` 阶段只在 uTerm target 上）。
之前 uterm-ssh 静态链着和主程序一模一样的一整份（7.4 MB）。规矩：
- 这两个 target 与测试 target **不要再直接声明** USSHKit / USSHCore / USSHTestServer / SwiftASN1 / _CryptoExtras 这些静态 product，源码照常 `import NIOCore` 之类
  （都在 USSHStack 的依赖闭包里）。同一个静态 target 既进 framework 又进 App，Xcode 会把它悄悄改成动态 framework 塞进
  `Contents/Frameworks/`（每个带一份 swiftmodule），或者链出两份类型元数据。`make verify-distribution-signing` 核两边都链着它。
- 别的包也别再用 swift-collections：CodeEditTextView 为此打了补丁 #5（见它的 `UTERM-PATCHES.md`），否则 DequeModule 两头都要，
  Xcode 就把它拆成三个动态 framework。
- `make archive` 带 `ARCHS=arm64`：工程里的 `ARCHS[sdk=macosx*]` 管不到包的 target，包自己链接成的 framework 会是双架构。
- iOS 不用它，照旧静态链；远控进程 `uTermRemoteHost` 不能链它（不能链包内动态库），它也不用 SSH 栈。

## 前置 IPSec VPN

主机可选一个前置 VPN（`ServerProfile.vpnID` → `VPNProfile`）：连第一跳之前 uTerm 自己在用户态建 IPsec 隧道
（uAppKit 的 `UIPSecKit`：IKEv2 / IKEv1、ESP、lwIP），只走 uTerm 的连接，不用系统 VPN。设计、协议覆盖、测试与合规见
`docs/ipsec-prehop.md`。规矩：
- 建连只经 `SSHClientFactory` 给第一跳挂 `VPNConnector.firstHop`，**别另写一条经隧道的建连**；凭据不全一律报错，绝不直连。
- 一个进程一条隧道：Mac 上经 VPN 的终端不交给 `uterm-ssh`（`PaneModel`），别为了「活过重启」改回去，网关会按同一身份踢掉先建的那条。
- 表单逻辑两端共用 `Features/VPN/VPNDraft`，视图各写；改协商相关的字段要让 `VPNDraft.changesNegotiation` 照顾到（它决定换不换隧道）。
- iOS 的 lwIP 与 libjuice 同在一个静态链接里：lwIP 的函数名没有前缀，撞名时在 vendor 那边改名（见 `vendor/libjuice/UTERM-PATCHES.md`）。
- **这个功能刻意不往前摆**（维护者定）：Mac 侧栏的「VPN」要有了 VPN 才出现，主机表单里「前置 VPN」排最后、默认收起成开关；
  iOS 主机表单里也排最后，加过 VPN 才出现，入口只在「设置 › 连接 › VPN」。**`CHANGELOG.md`、发布日志、README、官网、
  App Store 介绍、命令行表格与技能文档都不提它**（`--json` 里照样有 `vpn` 字段）。上面「原生多语言」那张同步表对它只管界面文案。
- **持久化的名字也中性**：模型类叫 `HostGateway`（`typealias VPNProfile`，CloudKit 里是 `CD_HostGateway`），主机上的外键存成
  `gatewayID`（代码里用计算属性 `vpnID`，`#Predicate` 里要写 `gatewayID`），钥匙串条目后缀 `gateway…`。上了 CloudKit 就永远不改。

## iOS / macOS 共享代码

两端的逻辑**只写一份**：凡是 iOS 与 macOS 都要的状态、算法、数据操作、文案，放 `uTerm/` 下两端共享，
`uTermMobile/` 只留 iOS 的视图与平台桥接（UIKit、手势、抽屉、分享面板）。动手写 iOS 功能前先找 mac 侧有没有同名逻辑。

- **机制**：`uTerm/` 是同步组，默认同时编进 `uTerm` 与 `uTermMobile`；pbxproj 里
  `10C0DE0000000000000000C0 /* Exceptions for "uTerm" folder in "uTermMobile" target */` 的 `membershipExceptions`
  列的是**不编进 iOS** 的 mac-only 文件。新文件放 `uTerm/` 下即两端共享；把 mac-only 文件改成共享 = 从该列表删一行。
  一个文件里混着 AppKit 视图时，把纯逻辑剪到单独的文件再共享（例：`Features/Welcome/QuickCommandLogic.swift`），
  别给整份文件套 `#if`。
- **写法**：共享文件不裸用 AppKit / UIKit（需要时 `#if canImport(AppKit)`，如 `TerminalPlatformColor`）；
  模块默认 `@MainActor`，纯值类型、纯函数、`static let` 表标 `nonisolated`。iOS 没链 UPaneGroups。
- **有意差异做成参数**，不要按平台复制一份：如 `ParallelRunModel` 的 `approval` / `hostLabel`、`HostAvatar` 的
  `defaultSize` / `monogramScale`（按 `#if os(macOS)` 取默认值）、
  `AppLockPreference.defaultValue`（mac 开 / iOS 关）。iOS 侧残留的旧名（`ParallelRunController`、`PLine` 等）
  只是 typealias / 转发壳，新代码直接用共享名，别往壳里加实现。
- **各模块的共享落点**（新增同类逻辑往这里放）：
  - 主机 / 密钥 / 分组：写操作走 `ServerProfileStore`（含 `delete` 的级联清理）/ `GroupStore` / `SSHKeyLibrary`
    （`KeyStore` 只管钥匙串）；生成与导入密钥 `KeyGeneration` / `KeyImport`；主机表单 `Features/Hosts/HostDraft`；
    展示文案在 `ServerProfile` 扩展；组色 `ServerGroupTint`；头像 `Shared/Views/HostAvatar`。
  - 终端：引擎只有 Ghostty 一套。**画面归 GhosttyKit**（surface 自己解析、自己在渲染线程上画），**读状态归影子终端**
    `Features/Terminal/Shadow/ShadowTerminal`（libghostty-vt 的一个终端，吃同一份字节）：标题、OSC 7501 程序状态、
    OSC 133、通知、光标与备用屏、读屏、命令标记、二进制快照都读它，不读 surface。**应答只有一个来源**：surface 在吃字节时
    由它答，不吃的时候（后台、标签没露出、surface 放掉）由影子答；回放不产生应答（OSC 7501 查询 surface 不答，一律由宿主照影子的事件答）。**surface 挂上 / 回前台靠回放**：
    影子的快照转成 VT 流灌进 surface，不重放原始字节。这些都由共享的输出泵 `TerminalOutputPump` 管
    （`start(outputItems)` → 每片先喂影子、再 tap、再给 surface；`setSurfaceFeeding` / `markSurfaceStale` / `applySnapshot`；
    背压 1 MiB 停取、256 KiB 再取）——**别再写第二份分流或回放**；平台只负责告诉它 surface 什么时候能吃字节。
    同目录的 `Shadow/TerminalCheckpoint.swift`：检查点的数据格式和后端拍检查点的接口
    （Mac 本机 holder 与主机上的保持进程共用，见「主机上的会话保持进程」）。同目录的 `Shadow/TerminalEngineVersion.swift`：`TerminalEngineVersion`（见「Vendored 依赖」；单独成文件是因为远控进程不链接引擎）；`Shadow/TerminalEngine.swift`：`TerminalScrollbackLimits`
    （影子和 surface 的回滚上限必须用它算成同一个值）。其余共享件：`TerminalColorScheme`（`ansiColors` 是 `[TerminalRGB]`）/
    `TerminalPaste` / `TerminalTitle` / `TerminalCloseProbe` / `TerminalConnectionState` / `TerminalResizeSettler`
    （两端的容器都等尺寸停稳才提交）/ `TerminalCursorPreference`；程序状态 `ProgramStatusTracker` 与它的记账副本
    `ProgramStatusJournal`（在影子的事件回调里同步更新，和检查点存在一起）；输入与尺寸 `TerminalInputChannel`
    （写入和 resize 同一条 FIFO，同轮合并、相同尺寸不重发；surface 写出的击键在 IO 线程上经 `TerminalSurfaceLink.directInput`
    直接进这条 FIFO、消费任务也不在主线程，打字回显不等主线程——iOS 上按键之后主线程还要忙几 ms 系统键盘）。远控的整屏快照是引擎的二进制格式（消息 47），经
    `TerminalBackend.outputItems` 的 `.snapshot` 进泵。影子的回调在喂字节的线程上、拿着锁同步调用，回调里不能再
    `feed` / `resize` / `restore`。平台各自的一层：Mac 是 `Features/Terminal/Ghostty/`（`GhosttyTerminalBridge` /
    `GhosttyHostView` / `GhosttyTerminalConfig`，mac-only），iOS 是 `uTermMobile/Screens/Terminal/Ghostty/`——两边各有一个
    叫 `GhosttyTerminalBridge` 的类，不是同一个。由主机组装 SSH 连接用
    `SSHConnection.make(profile:container:approver:)`（`Services/SSH/SSHConnection+Profile.swift`）。
  - 建连凭据：由已保存主机解析凭据**只走** `SSHAuthResolver.resolveForConnect`（目标与跳板机都必须解析成功，
    缺跳板机凭据报错、绝不直连）。同步版给本身同步的调用点（端口转发的会话屏障、CLI 控制通道、Agent 执行器），
    异步版在并发线程池读钥匙串；目标凭据另有来源（表单「测试连接」）时只用 `resolveJump`。held 终端用
    `HeldSSHBackend.Target.make`。（吞掉跳板机错误的旧 `resolveOffMain` 已删除，别再加回来。）
  - SFTP：`FileBrowserModel` 两端共享（目录加载后发者胜、浏览中失败只提示不进失败页、`dispose` 丢弃在途结果）；
    mac 专属的拖放与外部打开在 `FileBrowserModel+Desktop.swift`（mac-only）；iOS 的 `MobileSFTPController` 只是
    转发壳，新逻辑加进 `FileBrowserModel`。有意差异是 init 参数（`sortOptions`：nil = 读写 mac 偏好；`resolvesOwnerNames`）。
    由主机建 SFTP 会话用 `SFTPSession.make`（`Services/SSH/SFTPSession+Profile.swift`，走共享连接池）。
    其余共享件：`Features/Files/` 下的 `RemotePath` / `POSIXPermissionBits` / `RemoteEntrySort` / `RemoteEntry+Display` /
    `RemoteFileOperations` / `Views/RemoteFileIcon`，只依赖 `SFTPProviding`；文件操作显式接收所在目录（`in directory:`）。
  - 远程 Mac 的文件与命令（配对过的 Mac，走远控链路，不用 SSH）：线格式 `uTermFiles/RemoteFileWire.swift`
    （主程序、iOS、辅助程序三个 target 共用的同步组；同目录的 `RemoteFileService*` 是被控端的执行体，只编进
    Mac 主程序与 `uTermShellAgent`，在 pbxproj 的 `46494C455300000000000002` 里对 iOS 排除）。主控端
    `Core/Remote/RemoteMacFileProvider`（`SFTPProviding` 的又一个实现，`FileBrowserModel` 与命令行都只认
    这个协议）+ `RemoteMacClient.performFile`；消息 48 / 49、专用通道、握手能力 `files`（老版本不认新消息
    会断开，发之前必须看能力）。界面两端都复用现有的文件浏览器：Mac 是 `RemoteMacFilesWindow`
    （`SFTPBrowserView` + `FileBrowserModel(provider:startPath:)`），iOS 是 `MobileSFTPController(remoteMac:)`
    挂在普通的文件标签上。命令行 `macs` / `mac-*` 在 `ControlHandler+Mac` 与 `ControlMacSessions`（mac-only）。
    被控端的门禁是「允许打开本机终端」，不另设开关。子进程的退出状态用 `ExitWatch`，别用 `waitpid`
    （辅助程序忽略了 `SIGCHLD`）。设计与坑见 `docs/cli-and-skills.md` 的「配对过的 Mac」。
    **反方向**（被控 Mac 终端里的程序读写主控端的文件）同一对消息倒过来走：主控端握手多声明 `file-sharing`，
    `RemoteMacClient.handleSharedFileRequest` 只放行 `RemoteFileSharingStore`（mac-only，「我的 Mac」详情里
    一台一台加，默认没有、默认只读）里共享给那台 Mac 的文件夹，范围检查在辅助程序里做
    （`RemoteFileService.confine`，解析符号链接后比对；不能跑命令、不能打补丁、搜索不调 git）。被控端发请求走
    `RemoteHostConnection.performFile`，命令行不写 `--mac` 时取「此刻接管着发命令那个终端的设备」
    （`ControlMacSessions.defaultController`；终端编号靠辅助程序写进 shell 的 `UTERM_SESSION_ID`——
    **环境变量里只放终端编号，不放设备名**，设备会换）。别给这个方向加「整台开放」的开关：被控的 Mac
    可能是别人的。见同一份文档的「反方向」。
  - 远控「我的设备」（设备组：每台设备加入一次，新设备显示一次性 6 位数、组里任意一台输入，之后互相认）：核心 `Features/Remote/RemoteDeviceGroup`（+`+Join`，`@Observable`，两端共用）；名册 `Core/Remote/RemoteGroupRoster`（iCloud 钥匙串 `com.uozi.uTerm.remote.group`，记录靠组员的 Ed25519 签名，**被控端从不读它**）、本机状态与签名私钥 `RemoteGroupLocalStore`、名单算法 `RemoteGroupMembership`、加入的 CPace `RemoteGroupJoinCrypto`（`CPace.swift`）；规格与落地见 `docs/remote-device-group-design.md`（§7.1、§12、§13）。全 App 只有一个 `RemoteDeviceGroupService`（App 级单例在后台 `refresh()`；页面别再自己建 `RemoteDeviceGroup`，两个实例会互相清掉对方的待核对）；后台不生成远控身份，有身份时会补签名私钥。界面 Mac 是 `RemoteMyDevicesGroup` + 输码面板 `RemoteDeviceGroupPrompt`（mac-only），iOS 是 `RemoteMyDevicesScreen` + 根视图单子 `RemoteGroupJoinHandler`；文案与连带移除的勾选在共享的 `RemoteDeviceGroupCopy`。移除 / 输码加入 / 离开走 `RemoteDeviceGroupService` 带验证本人的入口（`remove` / `submit` / `leave`，先过 `RemoteGroupOwnerCheck`，§19），界面别直接调模型的同名方法（`RemoteGroupOwnerCheckLintTests` 拦）。旧的一对一确认（`RemoteSibling*`、名册 `com.uozi.uTerm.remote.devices`）已删，启动时 `RemoteLegacyDevices` 清掉残留，别复用那个 service。组里的 Mac（G2，§14）：`RemoteDeviceGroup+Hosts` 每轮发本机配对过的 Mac 的 `host`、替别的组员向在线的 Mac 担保（不同 Mac 并行、同一台一次一个；结果写成组员签名的 `grant`，只有中继配置封给对象设备，`Core/Remote/RemoteGroupHostRecords`）、收别人写给本机的 `grant` 交 `hosts.adopt`；问 Mac 经 `RemoteGroupHostAccess`（App 里是 `RemoteMacDirectory`，`RemoteMacClient.vouch(for:)`），服务 `start(hosts:localHost:)` 时交给模型。G3（§15）：`+Revoke` 从本机的移除记录推出撤销（`RemoteGroupLocalState.revocations`，每台 Mac 一格、撤销先于开通，同一个 ID 没撤完不开通），并回滚只凭被移除组员的 `grant` 收下的 Mac（`adoptedHosts`，`dropAdoptedHost` 不拉黑，别用「忘记」）；重装的设备（同 ID 新钥匙）由认下它的组员顺手移除旧身份；`+LocalHost` 让组里的 Mac 把组员记成自己的主控端（`RemoteGroupLocalHost` = `RemoteHostServer+DeviceGroup`，mac-only，担保者记成这台 Mac 自己），远控进程在服务时经 XPC 新加的 `groupAddController` / `groupDropController` 转过去，远控进程不读名册。被控端认担保（消息 50–53、能力 `device-vouch` / `sibling-revoke`）：纯规则在 `Core/Remote/RemoteVouch.swift`，来路存在独立账号 `peerVouches`（别加在 `RemotePeer` 上：旧远控进程重写信任表会丢字段）；同组撤销（消息 52）与设备组撤掉被移除的组员**不拉黑**（`RemoteIdentityStore.revoke(id:blocks: false)`），并连带撤掉一层层由被撤设备担保的主控端（`RemoteVouchPolicy.cascade`，留下一台、来路改挂 `reanchor`，手动配对的不动）；按资历（Mac 信任表里的 `pairedAt`，§18）：只能撤自己、自己的上游或比自己晚加到那台 Mac 的（否则 `not-senior`），撤上游时留下那一串里最早加入的（`survivor`），请求者可能连自己一起被撤（回执 `requesterRevoked`，组员一侧停下那台 Mac 等别人重新开通）；Mac 主人在 Mac 上撤销照旧拉黑。快通道（G4a，§16）：名册记录除了写钥匙串，同时经局域网直接送到别的设备，模型的名册是包着钥匙串的叠加层 `Core/Remote/RemoteGroupOverlayStorage`（`.live` 全 App 一份，只在内存；读到的 = 钥匙串 ∪ 快通道收到的），同步层 `RemoteGroupFastSync`（线路无关，线路抽象 `RemoteGroupPeerLink`）、局域网线路 `RemoteGroupLANLink`（Bonjour `_uterm-group._tcp`，两端 Info.plist 都要有；只认**钥匙串**名册里有 `device` 记录的设备）与 `Features/Remote/RemoteGroupLANService` / `RemoteGroupFastChannel`，由 `RemoteDeviceGroupService` 跟着 `start` / `stop` 起停、收到新东西立刻 `refresh()`；别再写第二份分流或同步。中继信箱（G4b，§17）是第二种 `RemoteGroupPeerLink`：每台设备拿默认中继的成员密钥以 `host` 注册信箱（ID 由设备 ID 派生、钥匙是另一把只存本机的 P-256，`RemoteGroupMailbox`），往别人的信箱投 `signal`；握手、逐帧加密、分片与线路对象在 `Core/Remote/RemoteGroupRelayLink`（`RemoteGroupRelaySession`），注册、投递、拨号去重与控制连接抽象（`RemoteGroupRelayControl` / `RemoteGroupRelayDialer`，测试换成内存假中继）在 `Features/Remote/RemoteGroupRelayService`；中继服务端没改。挑线路在同步层：`RemoteGroupLinkKind.priority`（局域网 > 中继），局域网在时中继拨不进来，局域网断了 `onLinkClosed` 叫中继马上补拨。核对码在做信任决定的一端输入（组员输入、新设备显示；配对审批是 Mac 输入、主控端显示）。
  - Provider（一个网络服务列出可远程使用的设备，提供画面、输入、终端、文件、命令；和配对、设备组、中继是两条路，**不是端到端加密**：密钥由 Provider 发）：
    协议 `docs/provider-protocol-v1.md`。核心 `Core/Provider/`（两端共用，远控进程不编）：`ProviderSigning`（每个账户一把
    P-256 密钥，优先安全隔区；每个请求签名）、`ProviderHTTP` / `ProviderAccountClient`（设备授权、带令牌的请求、刷新；
    刷新的 `Idempotency-Key` 在请求发出前落盘、新令牌存好后才清）、`ProviderAccountStore`（账户、密钥、令牌只进本机钥匙串，
    **不进 SwiftData、不同步**；测试宿主里走 `ProviderLocalState` 的内存存储）、`ProviderCatalog`（连不上不算删除；目录里没有了就不显示）、
    `ProviderFrame` / `ProviderScreenStream`（`framed-ws-v1`：从 avcC / hvcC 取参数集交给 `RemoteVideoDecoder`，按关闭码决定重连）、
    `ProviderInput`（`input-v1`；键一律先归成虚拟键码再经 `ProviderKeyCode` 变成 `KeyboardEvent.code`）、`ProviderSocket`
    （握手不带 `Origin` / Cookie，凭据只在子协议里）。**通道只从 `ProviderChannelOpener.open(_:)` 开**（画面、输入、终端、文件、命令都是
    一条 `ProviderSocket`，不知道自己走哪条路）：`ProviderRouter` 按协议 13.6 挑局域网 TCP / 打洞 / 中继（`ProviderLinkDialer`），都不通
    就走网关；链路是 `ProviderNoise`（NNpsk0，用公开向量核过）+ `ProviderLink`（复用、流控、保活、`RENEW`），打洞与中继复用远控的
    `RemoteDirectAttempt` / `RemoteP2PTransport` / `RemoteRelayClient`，别另写。对端的每个长度、条数都要有上限。
    终端 `ProviderTerminalBackend`（按字节编号接回，行为对齐 `PersistentSSHConnection`）、命令 `ProviderExec`（`start` 发出后断了**不重发**，
    会跑两遍；用 `call.output` 的地方必须自己处理取消，否则 `exitStatus()` 永远等）、文件 `ProviderSocketBridge`（socketpair 接到
    USSHCore 的 `SFTPClient`，和 SSH 共用 `SFTPSession`）；三种共用一个会话与链路的是 `ProviderShell`，由 `ProviderDirectory` 按目标持有。
    命令行把目标当主机用（`ControlHost` = SSH 档案 | Provider 目标，见 `docs/cli-and-skills.md` §4.1）：需要主机的动作只经 `resolveHost`，
    不许按来源另写一条。改协议 = 改 `docs/provider-protocol-v1.md` + 技能里的副本（`cp`，有测试核）+ `provider-testserver/`。界面模型 `Features/Provider/`：`ProviderDirectory`（账户与目录、添加与移除、
    打开可控制目标前的本机验证）、`ProviderEnrollment`（从链接或命令行来的先停在 `.confirming`，用户点头才联系对方；`utermctl provider …` 经 `ControlProviders` 走同一条路）、`ProviderViewerModel`（一次查看的会话、画面、输入）、`ProviderCopy`
    （状态与错误的文案，认识的错误码用自己的翻译）。**屏幕界面不另写**：`ProviderDesktopSource` 实现
    `RemoteDesktopExternalSource`，把画面与状态推给一个 `RemoteDesktopSession`（它的 `client` 是 `RemoteMacClient.standIn`，
    只是个名字、从不建连），两端直接用远程桌面的窗口 / 页面、画布和键盘条；`ProviderDesktopInputTranslator` 把
    `RemoteDesktopInput` 翻成 `input-v1`（补修饰键、左键当手指、滚动当拖动）。远程桌面界面里要给这类目标加东西时走
    `session.isExternal` / `externalActions` / `prefersDirectTouch` / `onNote`，别在视图里认 Provider 的类型。iOS 上手机类的目标
    把实体键、边缘手势（`externalGestures`，由 `ProviderSystemGesture` 替用户划）与旋转放在悬浮的 `RemoteDesktopAssistPanel` 里，
    本机转向时经 `followDevice(landscape:)` 让目标跟着转。
    目标列表各占一页、一个目标一张卡片：Mac 是欢迎窗口侧栏的「Provider」（`Features/Provider/Mac/ProviderPane`，mac-only，
    新文件要进 iOS 的排除表），iOS 是底部的「Provider」标签（`uTermMobile/Screens/Provider/`）。公开仓库里不写任何具体 Provider 的名字、域名。
    **入口按 `features` 给，不按 `kind`**（`ProviderTarget.entryPoints`：屏幕 > 终端 > 文件；屏幕要认识 `kind`，终端只给 `control`）：
    点卡片开第一个，终端、文件另在卡片尾部各一个图标按钮，右键 / 长按列全部；`canOpen` 与卡片状态都从它来，别再按「有没有画面」判。
    终端、文件按主机编号（`Row.hostID`，`ProviderHostID.isProviderTarget` 只看编号就分得清）经 `ProviderDirectory+Entries`
    （`terminalBackend(hostID:)` / `openFiles(hostID:)`，打不开抛 `ProviderEntryError`）开，打开前都过 `confirmOpening(_:for:)`。
    Mac：终端是终端窗口 SSH 那一边的普通窗格（`PaneModel+Provider`；分屏、⌘T、关闭确认、会话登记照旧，登记的 serverID 就是
    hostID；不进保持进程、不跨启动；没有端口转发、Agent、状态栏、历史会话），断线 / 要用户处理的提示是 `TerminalReconnectBanner`；
    文件一扇窗口（`ProviderFilesWindow`：`SFTPBrowserView` + `FileBrowserModel.connect(name:readOnly:opening:)`，断了自己重连、
    留在原目录，只读目标的改动被拒时直说；外壳与远程 Mac 的文件窗口共用 `RemoteFilesWindowFrame`）。iOS：终端、文件是工作区标签，
    挂不入库的临时主机（`ProviderWorkspaceTabs`；`MobileWorkspace.tabsOnSavedHosts` 不算它们，不进标签归档，没有 Agent、历史会话、
    终端里的文件预览）。
    核对：`Provider*Tests`；`ProviderInteropTests`（要一个在跑的 Provider）与 `ProviderFrameTests.testRecordedSamplesDecodeWhenPresent`
    （要真机样本）平时跳过，文件头写了怎么喂。`provider-testserver/` 是只照协议文档写的 Go 参考端（独立模块，`GOWORK=off`，只供测试）：
    `make test-provider-server` 跑它的自测，`make test-provider-e2e` 起它并把网关、局域网、两种中继、打洞、续期六种配置各跑一遍互通用例。
  - 快捷命令 / 并行执行 / Agent：`QuickCommandLogic` + `QuickCommandStore`；`ParallelRunModel` / `ParallelRunTypes` /
    `ParallelCommandExecuting`（两端同一个状态机）；`AgentComposerSupport`、`TailScrollCoalescer`；聊天的文档
    `AgentChatFeed` / `ConsoleChatFeed`（见上面「Vendored 依赖」的 markdown-core）；模型服务选择 `AIProvider.active(in:id:)`。
  - 外壳：启动引导 `App/AppBootstrap`（`startCore` = CloudKit 订阅 → 建容器 → 共享偏好 → 局域网；`finishCore` =
    应用锁 → 拉共享偏好；**顺序不要动**，平台专属步骤留在各自 `App.init` 两段之间）；`ModelRegistry`、
    `CloudKitSyncStatus`、`AppLockPreference` / `AppLockModel`、`LANSyncCoordinator`（含接收端激活）。
  - 偏好键名：全部 `UserDefaults` / `@AppStorage` / KVS 键在 `Core/Preferences/DefaultsKey.swift`。新增键先加表，
    **已有键的字符串值永远不改**（改了 = 丢用户设置、断 iCloud 同步），`DefaultsKeyTests` 把每个值钉死，
    `DefaultsKeyLintTests` 拦生产代码里裸写的 `@AppStorage("…")` / `forKey: "…"`。
- **命名**：共享类型别用 SwiftUI / 系统已有的名字（如 `PreferenceKey`）——会在模块里遮住系统类型，iOS 侧编译失败，
  mac 侧可能还看不出来。
- **还没合的**（两端规则本来就不同，合了会改行为）：终端的退出流监听与断开 / 重连状态机（mac 只把 `.connected`
  翻成断开并持续监听；iOS 首个事件就停）；CLI 的 `injectInput` 仍直接 `await backend.write`
  （要等写入落地，不能进输入队列）；`StartupMaintenance.run` 两端时机不同，各留在入口。端口转发与 CLI 控制通道的
  钥匙串仍在主线程同步读（会话屏障要求同步创建）。
  Markdown 两端都是 markdown-core 的 Metal 文档（宿主视图各一份、接口相同，见「Vendored 依赖」）；还分开的只有宿主里
  平台自己的那部分（Mac 的滚轮与滚动条、iOS 的手势、编辑菜单与键盘收起）。
  终端换引擎之后：输出泵、影子终端、镜像快照、程序状态是两端同一份。还分开的是
  **surface 什么时候吃字节**——Mac 的 surface 建好后不销毁，切走标签也照吃；iOS 只在 App 在前台且 surface 报出了和视图一致的
  网格时吃，隐藏 60 秒放掉 surface、露出来重建再回放（`SurfaceGridGate`）；Mac 对应的是 `surfaceGrid` + `holdsGridReports`。
  另外：holder 检查点只有 Mac 有；字体配置两端各写（Mac 带 `font-style = Medium`，iOS 不带；两端都不开 `font-thicken`）；
  OSC 7501 查询的应答 Mac 发 `ProgramStatusTracker.queryReply`、iOS 发 vt 拟好的那串；引擎 wakeup 要不要同步重画按平台定死
  （iOS 同步、Mac 不同步）。

## 远控中继 `relay/`

`relay/` 是独立的 Go 模块（用户自建，没有官方服务器）：TCP 中继加 UDP STUN，只转发不解密。协议见 `relay/PROTOCOL.md`，部署见 `relay/README.md`，方案与读数见 `docs/remote-control-research.md` §15。

- 中继自身的测试：`cd relay && GOWORK=off go test -race ./...`（上层有 `go.work`，不加 `GOWORK=off` 会报错）。
- 经真实中继的端到端：`make test-relay-e2e`。`make test-fast` 里这组用例会跳过。
- 配置里有成员私钥，别写进日志。

## 被控端的远控进程 `uTermRemoteHost/`

被控端（手机 / 别的 Mac 接管这台 Mac）的网络与采集跑在包内的 `uTermRemoteHost.app`（`Contents/Helpers/`）里：
带沙盒的 LaunchAgent，`SMAppService.agent` 注册，launchd 在 App 连它的 mach 服务 `com.uozi.uTerm.RemoteHost` 时按需拉起。
App 更新、崩溃、被强制结束时已建立的远控连接不断。方案、探针、取舍见 `docs/remote-control-daemon-plan.md`（§14 是探针结果）。

- **同一套代码两处跑**：`RemoteHostServer` / `RemoteHostConnection` / 桌面 / 中继在远控进程里服务；App 里也有一个
  `RemoteHostServer`，`agent` 不为 nil 时只镜像状态（`applyAgentState`）、把操作转给远控进程，设置页与命令行照旧读它。
  服务端只经 `RemoteHostSessions` 看终端：进程内是 `RemoteRegistrySessions`，远控进程里是 `RemoteForwardedSessions`
  （字节经 XPC 从 App 来，512 KiB 信用窗口流控）。**别让被控端代码直接碰 `TerminalSession` / `TerminalSessionRegistry`**。
- **XPC 协议只加不改**（`Features/Remote/Agent/RemoteHostAgentProtocol.swift`）：App 更新后旧的远控进程可能还在服务
  （有设备连着时等它们断开才换，`RemoteHostAgentBridge.scheduleUpgradeCheck`）。新操作加 case、新字段加可选。
- **交给 XPC 的闭包都标 `@Sendable`**（错误回调、`invalidationHandler`、回复）：XPC 在自己的队列上调，默认继承主线程隔离
  的闭包会在运行时直接中断（`_dispatch_assert_queue_fail`）。监听器的 delegate 也是在 XPC 队列上调的。
- **钥匙串与设置归 App**：远控进程没有钥匙串访问组，App 在 `hello` 里交身份、信任表、中继配置、设置，远控进程只放内存；
  写入（配对、改名、中继证书）回传 App 落盘，App 不在时排队。被控端用到的身份账号见 `RemoteHostAgentBridge.secretAccounts`。
- **权限**：屏幕录制（含声音）、本地网络归到 uTerm（tccd 按 `SMAppService` 的父 App 认），用户不用另授权。**「辅助功能」
  （PostEvent，控制鼠标键盘、远程解锁、帘幕）不归过去**：tccd 按远控进程自己的身份判，系统设置里要另外打开「uTerm 远程控制」
  （2026-11-14 实测，2.1.1–2.1.4 因此被控 Mac 只能看）。被控端的授权只经 `RemoteHostPermissionSource` 查和申请（远控进程在
  服务时问它，命令 `desktopPermissions` / `requestPostEvents`），别在 App 进程里直接 `CGPreflightPostEventAccess` 当被控端
  的状态。远控进程的沙盒里读不到用户文件，远程文件与命令交给它包内嵌的那份 `uTermShellAgent.xpc`。
- **系统设置里的名字与图标**：名字在 `uTermRemoteHost/{zh-Hans,en}.lproj/InfoPlist.strings`；`Info.plist` 里未本地化的
  `CFBundleDisplayName` 必须等于包的文件名 `uTermRemoteHost`，否则系统不用本地化名字、只显示文件名（`CFBundleName` 构建时
  也会被换成 `PRODUCT_NAME`）。图标是 uTerm 图标加角标，由 `scripts/render-helper-icon.swift` 生成。本机终端的 holder 同理：
  它是 `Helpers/uterm-holder.app`（不是裸可执行文件——裸文件 tccd 只按路径记，系统设置里只有文件名和通用图标），disclaim 后
  终端里程序的授权记在「uTerm 终端」名下；资源在 `Config/uterm-holder/`（`uTermHolder/` 同步组也编进主程序等 target，资源
  不能放那里），由 holder target 的 Run Script 拷进包。开发机上系统设置
  显示旧名字 / 空白图标时，先看 `lsregister -dump` 里是不是登记了一堆 DerivedData 里的同 bundle id 副本，`lsregister -u` 掉。
- **什么时候不用它**（服务留在 App 里，行为同以前）：测试宿主、没装在 `/Applications` 或 `~/Applications` 的构建（开发构建
  与正式版同 bundle id，注册同一个任务会顶掉正式版的）、用户在「登录项与扩展」里关了它、`DefaultsKey.remoteHostAgentDisabled`。
- **App 走了**：远控进程宽限期内照常服务（崩溃 120 秒、Sparkle 更新 300 秒），终端暂停、桌面与文件不受影响；App 回来按原会话
  重新接入（第一段是新快照）。用户 ⌘Q 时随之结束。到期就停止服务并正常退出（`KeepAlive` 只在崩溃时重启）。
  **回来的 App 换了 build（更新）时远控进程立即退出**：换过包的旧进程过不了 App 的签名核对（`-67065`），tccd 也不认它的
  屏幕录制授权（手机开屏幕报「用户拒绝」）。App 连续几次等不到握手回话就注销再注册它（救 2.1.5 及以前不会自己退的旧进程）；握手 10 秒没回也算一次（`RemoteHostAgent.helloTimeout`：launchd 拉不起进程时连接不断、只是一直排队，没有超时 App 会永远停在「正在连接」）。开发机上的典型起因：开机时系统按 bundle id 重新登记任务，挑中了 build 号更大的工作树 Debug 构建，之后那份被重编或删掉；或后台项目记录里缓存着当年开发签名的启动约束（launchd 报 `Launch Constraint Violation`）。先 `lsregister -u` 掉非 `/Applications` 的副本，再让 App 注销再注册（重启 App 即可触发）。
  所以更新会让远控连接断一次，见方案文档 §4.5。
- **进程身份不写死**：bundle id 前缀是构建设置 `UTERM_BUNDLE_ID`（`Config/Version.xcconfig`，正式版 `com.uozi.uTerm`，
  外部贡献者在 `Config/Local.xcconfig` 换成自己的），9 个 target 的 bundle id、entitlements、iOS 后台任务 id、远控进程的
  launchd plist（构建时按前缀替换，正式前缀下逐字节不变）都由它派生。代码里的 mach 服务名、XPC 服务名、互认身份、登录项 id
  一律走 `AppIdentity`（`uTermHolder/CodeSigningTeam.swift`，读本进程 Info.plist 的 `UTermBundleIDBase`）；iOS 用
  `Bundle.main.bundleIdentifier`。钥匙串服务名、日志 subsystem、队列名、UTType **不**跟着变（改了丢已有用户的数据）。
- **加文件**：远控进程只编列出来的共享源码（pbxproj 里 `Exceptions for "uTerm" folder in "uTermRemoteHost" target`）。
  被控端代码引用了新的类型就要把它的文件加进去；那个文件又拖进主控端或终端引擎的代码时，把用得到的部分拆成单独文件。
- **launchd plist**（`Config/com.uozi.uTerm.RemoteHost.plist`）在注册时被缓存，改了它 App 会先注销再注册（按内容摘要判断）；
  尽量别改。远控进程不能链接包内的动态库，`verify-distribution-signing` 核这一条和沙盒、调试权限。
- 测试：`RemoteHostAgentTests`（同一进程里的匿名 XPC 监听器 + 真 `RemoteMacClient`）；`scripts/remote-host-live-test.sh`
  把刚编好的远控进程登记成 launchd 任务（不经 SMAppService、不广播 Bonjour）跑 `RemoteHostAgentLiveTests`：真沙盒、
  真 mach 服务、两头核签名、内嵌文件服务、App 重启续上。SMAppService 注册、TCC 归属、Sparkle 换包、真机远控要在装好的
  公证包上手动验（清单见方案文档 §15）。

## 主机上的会话保持进程 `holder/`

`holder/` 是独立的 Go 模块，编出 `uterm-holder`（Linux amd64 / arm64，静态链接，无依赖）。App 第一次连某台主机时，经用户同意把它传到
`~/.local/share/uterm/bin/uterm-holder-<版本>`（不需要 root），之后每个终端会话在主机上由它持有 PTY：SSH 连接断了
（手机退后台被挂起、换网络）shell 接着跑，重新连上经 exec 通道按「已收到的位置」接回，断开期间的输出补上。
和 Mac 本机那个 `uTermHolder/`（重启不断终端）是两个程序，帧协议相同（`uTermHolder/HolderWire.swift`，**只加帧、不改已有帧**）。

- App 这头在 `uTerm/Services/SSH/HostHolder/`（两端共享）：`HostHolder`（常量、主机上跑的命令、打包的二进制）、
  `HostHolderInstaller`（上传 + `probe`）、`HostHolderLink`（一条 exec 通道上的帧收发）、`PersistentSSHConnection`
  （后端：自己重连、接回；用不了保持进程的主机退回 `SSHConnection`）。**现在只有 iOS 的终端用它**
  （`MobileTerminalTransportFactory.makeLive`）；Mac 仍走原来的路径。没有开关（维护者定），但**装之前要用户确认**（见下面「往主机上放东西」）。
- 二进制随 App 打包，不进版本库：`make holder`（`scripts/build-host-holder.sh`）交叉编译、LZMA 压缩到
  `uTerm/Services/SSH/HostHolder/Binaries/`（已 gitignore），源码没变就不重编；`make build` / `archive` / `test*` /
  `archive-mobile` 等都先依赖它。需要本机有 Go。
- **发版之后改了 Go 源码就必须升版本**：`holder/cmd/uterm-holder/main.go` 的 `version` 与 `HostHolder.version` 一字不差
  （`HostHolderTests` 拦着）。主机上的文件名带版本，不升的话已经装过的主机永远用旧二进制。
- 会话什么时候结束：shell 退出；关标签（`close()` 发 `terminate`）；没有客户端接着超过 24 小时
  （`HostHolder.detachedTimeoutSeconds`，App 被系统杀掉后没人回来接）。
- **两种接回**，都在 `PersistentSSHConnection` 里：
  - 连接断了、后端对象还在（App 被挂起、换网络）：按已收到的位置接（`HostHolderAttach.fromOffset`），补断开期间的字节。
  - App 被系统结束后重新打开（新的后端对象、空的终端，同一个会话 id）：第一次接入从主机存着的**检查点**开始
    （`fromStoredCheckpoint`）——检查点是影子终端的快照加程序状态（`TerminalCheckpointBlob`，和 Mac 本机 holder 同一个格式，
    只带最近 `HostHolder.checkpointScrollbackLines` 行回滚；另带一份回放流，App 更新换了引擎、快照解不开时由
    `TerminalCheckpointBlob.restorableSnapshot` 重画成快照），App 进后台时、每收到 8 MiB 输出各存一张
    （`CheckpointingTerminalBackend.saveCheckpoint`）。没存过就把主机上留着的那 16 MiB 整段补上。
  - 补的那段字节按**历史**交给输出泵（`TerminalOutputItem.history`）：照常解析，里面的查询不答、通知不发，程序状态照收。
    只有刚新建的会话例外（shell 启动时发的查询等着回答）。检查点对应字节流上的哪个位置，靠同步点
    （`TerminalOutputItem.afterFed` + `HostHolderStreamPosition.mark`）在泵的锁里对齐，别改成数 tap 的字节数：
    泵里还会进别的字节（光标复位、本端加的提示）。
- iOS 的标签归档（`uTermMobile/Screens/Workspace/MobileTerminalTabArchive.swift`，偏好键 `mobile.restorableTerminalTabs`，只存本机）：
  直连主机、没断开的终端标签连同会话 id 记下来，启动时由根视图里的 `MobileTerminalTabRestorer` 开回来。测试宿主里它不读不写
  （和正式版共用一份偏好）。会话结束后控制器换一个会话 id（`MobileTerminalController.hostSessionID`），之后「重新连接」开的是新会话。
- iOS 的 Code 是底部标签栏里单独的一页（`uTermMobile/Screens/Code/CodeScreen.swift`，`MTab.code`），不在工作区里：一台主机一个
  `ClaudeHistoryTab`，存在 `MobileWorkspace.codes`（根视图持有，外壳重建不丢），页头菜单切换、开别的、关当前主机。入口都先把那台主机放进
  `codes`、再 `MobileStore.showCodePage()`（收起工作区、切到这一页）。里面跑着的终端照终端标签页算（键盘、实时活动、深链接、归档），
  键盘归属仍只由工作区屏裁决（Code 页在前时给它露着的终端，`MobileWorkspace.codePageID` 当它的格子）。接管 Mac 时 63 号消息的镜像落到这里，
  不占工作区的标签、不跟 Mac 的标签顺序（`slot` 不用）；只有点的就是 Code 里的会话、或 Mac 面板上的 Code 那一行
  （`MobileStore.takeOver(revealingCode:)`）才切过来。归档格式只加不改：Code 记在 `codeTabs`（`position` 写 0）、当前主机记在
  `activeCodeTab`，里面的会话仍按终端标签页记在 `tabs`（带 `codeTab`）；Code 还是工作区标签页时存的表照旧开回到 Code 页。
- iOS 进后台向系统要约 30 秒运行时间（`MobileBackgroundGrace`，只给直连主机的会话）：短暂切出去连接不断，检查点也靠这段时间发出去。
- 回前台、网络刚变（Wi-Fi ↔ 蜂窝）时不等看门狗：`ConnectionWatchdog` 一收到路径更新就调 `networkPathChanged`，控制器转给
  `ReconnectingTerminalBackend.recheckAfterDisruption`。原来走的网卡没了直接断开重连，否则 2 秒时限探一次；正在重连就取消退避马上再试。
  只有判错了无所谓的后端实现它（多重连一次、画面不动），普通 `SSHConnection` 仍然等看门狗的 3 秒稳定期。
- 用不了的主机：不是 Linux、不是这两种架构、`KillUserProcesses=yes` 且没开 linger（退出登录会清进程，矩阵见
  `holder/cmd/uterm-holder/systemd.go`）。系统、架构不对时只读地判定、什么都不写（每次新连接多一次 `uname`）；
  传上去之后 `probe` 才发现用不了的（这时用户已同意过）留 `.unsupported` 标记、删掉二进制，之后直接走普通 PTY。
- 测试：`make test-holder`（`cd holder && GOWORK=off go test -race ./...`）；`make test-holder-e2e` 起一个 Docker 里的
  sshd 走真实 SSH。App 侧的真连用例 `PersistentSSHConnectionLiveTests` 默认跳过，开关是
  `TEST_RUNNER_UTERM_LIVE_SSH_PORT`（配 `…_USER` / `…_PASSWORD`，可以直接指向 e2e 那个镜像起的容器）。
- 真机验证：`holder/scripts/device-verify.sh --device <udid>`（或 `--simulator <名字>`）。它在 Mac 上起一次性的 sshd 容器，
  按阶段跑 `MobileTerminalDeviceVerifyTests`，从外面切后台、挂起进程、掐连接、杀进程再重开。测试会话下系统不会自己挂起宿主
  进程，所以挂起是 `devicectl device process suspend` 做的；系统自己挂起、Wi-Fi ↔ 蜂窝切换、根视图里的标签恢复入口要人手试。

### 往主机上放东西（维护者定：一律先问用户）

App 自己往主机上写的只有两样：会话保持进程（上面）和历史会话的状态栏转接（`AgentStatusLineBridge`，
`~/.local/share/uterm/statusline/`，含读额度的探针 `ClaudeUsageProbe` / `AntigravityQuotaProbe`）。两样都先经
`RemoteInstallConsentCenter`（`uTerm/Services/SSH/RemoteInstallConsent.swift`，全 App 一份）问用户，回答按主机、按样记在本机
（`DefaultsKey.remoteInstallConsent`，同意、拒绝都记）；没有界面能弹（测试宿主、后台）时这一次不放、不记。弹框出口：iOS 是根视图的
`.alert`，Mac 是启动时装的 `RemoteInstallConsentAlert`（NSAlert）。这台 Mac 自己（`.local`）和配对过的 Mac（`.pairedMac`，上面本来就装着 uTerm，也没有主机设置页可改）不用问，只问 SSH 主机。真彩那一行另有确认横幅。
选择在每台主机的编辑页「主机组件」里看和改（「安装前询问 / 允许 / 拒绝」，随保存写入，`HostDraft.installDecisions`；
Mac 只显示状态栏转接，会话保持程序只有 iOS 用），删主机时一起忘掉。**拒绝 = 不用、并从主机上删掉已装的**；加确认之前就装好的
（没问过、但主机上已经有）第一次用到时补问一次（保持进程见 `PersistentSSHConnection.mayUseHolder`，状态栏见
`AgentHistoryModel.prepareStatusLines`）。`RemoteInstallConsentCenter.decide` 分得清「拒绝」（false，可以删）与「没问到」（nil，什么都不动）。
**新加任何往主机上写文件的自动行为都要走它**；只读的探测（`uname`、`attach` 看装没装）不用问。测试要装时显式给同意
（`installApproval: { true }`、`statusLineInstallApproval = { true }`，或往 `store` 里记一条、结束时 `forget`）。

## iOS 灵动岛 / 锁屏（实时活动）与「离开后继续运行」

- 组件扩展 target `uTermLiveActivity`（`com.uozi.uTerm.LiveActivity`，嵌在 `uTermMobile` 的 `PlugIns/`），源码在 `uTermLiveActivity/`，
  Info.plist 是根目录的 `uTermLiveActivity-Info.plist`。App 与扩展共用的类型只有 `uTermActivityShared/TerminalActivityAttributes.swift`
  （同步组，两边都编）。**扩展不编 `uTerm/` 的共享源码**：文字全部由 App 算好放进 `ContentState`，扩展里只用 `Text(verbatim:)`，
  不进文案目录（`SWIFT_EMIT_LOC_STRINGS = NO`）。扩展的 build 号由它自己的 `Set Build Number` 阶段写，必须等于 App 的
  （`verify-mobile-signing` 核）；改那段脚本要三处一起改。
- App 侧在 `uTermMobile/Screens/LiveActivity/`：`TerminalActivityCenter`（根视图持有并注入；观察工作区、建 / 更新 / 收实时活动、
  后台时发本地通知、`uterm://terminal/<标签页 ID>` 深链接）、纯函数 `TerminalActivityContent`（排序、截断、已暂停）、
  `TerminalKeepAlive`（标签页长按菜单「离开后继续运行」，iOS 26 的 `BGContinuedProcessingTask`，标识 `com.uozi.uTerm.terminal.*`）。
  `BGContinuedProcessingTask` 的提交 / 汇报 / 交还只有一份：`uTermMobile/Shell/ContinuedProcessingLease.swift`，并行执行也用它。
- **没有推送**（要团队的 APNs 钥匙放服务器上，中继是用户自建的，不可能）。App 挂起后内容停在最后一次：挂起前推一次「已暂停」，
  每次更新带 `staleDate` 兜底，扩展把过期内容按已暂停画。ActivityKit 只允许在前台发起，所以条件一满足就在前台建。
- iOS 上 `UNUserNotificationCenter` 的 delegate 只有 `TerminalNotificationRouter` 一个（前台不弹横幅，同没有 delegate 时）。
- 测试：纯逻辑 `TerminalActivityTests`；接真控制器的 `TerminalActivityCenterTests`（真机上真的建实时活动；系统给的后台
  时间由用例经 `TerminalActivityCenter(backgroundTimeRemaining:)` 给，先「无限」再有限，不然走不到「已暂停」）；
  真机看灵动岛用 `TerminalActivityDeviceTests`，默认跳过，`TEST_RUNNER_UTERM_LIVE_ACTIVITY_DEVICE=plain|keep` 打开，
  外面切后台（`devicectl device process launch … com.apple.Preferences`）再截屏。**测试会话里系统不挂起宿主、后台时间读到「无限」**，
  量不了「多久暂停」：那要用 Debug 构建的启动参数 `devicectl device process launch --console … com.uozi.uTerm -- -LiveActivityDebugDemo YES`
  （值写 `keep` 顺带开后台保持）开演示终端，看 stderr 里的 `[live-activity]` 行。Duo 截屏要 `--display-unique-id 123-456-789`。
- 2026-11-19 Duo 实测：普通后台系统给 25 秒，到点前 5 秒推「已暂停」；后台保持期间 App 一直在跑（实测 150 秒仍实时），
  但**灵动岛被系统自己的「后台继续处理」占着**（展开态，标题 / 副标题 / 进度 / 停止键），我们的实时活动这时看不到，
  状态靠 `TerminalKeepAlive` 写进系统那份的副标题。横屏时灵动岛竖着窄，紧凑态右侧放不下字就换图标（`ViewThatFits`）。

## CloudKit schema

iOS 与 macOS 通过共享容器 `iCloud.com.uozi.uTerm` 同步（SwiftData，`cloudKitDatabase: .automatic`）。
两端的 entitlements 都把 `com.apple.developer.icloud-container-environment` 钉死在 **Production**，
因此**没有任何构建连 Development**——而 `NSPersistentCloudKitContainer` 的自动 schema 初始化只对
Development 生效。结论：**新增 / 改名 `@Model` 属性不会被任何一次运行自动推上 CloudKit**，同步会对
该字段静默失败。别指望「跑一下就好了」。

发版前（以及任何动过 `@Model` 之后）跑：

```
make check-cloudkit-schema
```

它 = `scripts/check-cloudkit-schema.py`：从源码解析全部 `@Model` 的存储属性 → 按 SwiftData→CloudKit
映射算出期望字段 → 跟 `xcrun cktool export-schema --environment production` 的线上 schema 逐字段比对；
同时核对模型注册表。注册表只有一份：`uTerm/Core/Persistence/ModelRegistry.swift` 的 `ModelRegistry.types`，
`AppModelContainer` / `MobileModelContainer` / iOS 测试夹具都引用它；**新增 `@Model` 只加在这里**。脚本解析它，
并核对两个建容器的文件确实引用了 `ModelRegistry.types`；注册表或容器文件找不到、解析出 0 个类型都会报错退出
（不再静默跳过）。有漂移就非零退出。
自测：`bash scripts/check-cloudkit-schema.test.sh`（全离线，不碰真实容器）。

扫描根不止本仓库：`ChatSession` / `ChatMessageRecord` 这两个 `@Model` 在 uAppKit 的 AgentKit 里，
Makefile 因此把 SwiftPM 的 checkout（`build/DerivedData/…/checkouts/uAppKit/Sources/AgentKit`，找不到时
退回 `~/Library/Developer/Xcode/DerivedData/uTerm-*/…`）一并喂给脚本。两个根都找不到时 target **报错退
出（2）**，不降级成「少扫两个类型也算过」——容器注册 10 个类型，少扫谁就等于谁不设防。换机器可显式传
`make check-cloudkit-schema CLOUDKIT_AGENTKIT_ROOT=/path/to/uAppKit/Sources/AgentKit`。

首次使用需要 CloudKit Management Token：`xcrun cktool save-token --type management`（存 keychain）。

报了漂移就按提示修（`cktool` 对 production 只读，只能先补 Development 再去 Console 部署）：

```
python3 scripts/check-cloudkit-schema.py --emit-schema /tmp/uTerm.ckdb
xcrun cktool import-schema --team-id <TEAM> --container-id iCloud.com.uozi.uTerm \
    --environment development --file /tmp/uTerm.ckdb
# CloudKit Console → 容器 → Development → Schema → Deploy Schema Changes… → Deploy to Production
make check-cloudkit-schema   # 部署后重跑，必须干净
```

漏做的后果不是「新字段不同步」这么轻：`NSCloudKitMirroringDelegate` 遇到 production 里不存在的**类型**
会整体初始化失败（`Cannot create new type CD_X in production schema`），连旧的主机 / 密钥也一起停止同步。

映射表（`TYPE_MAP`，已对照真实已部署字段核过）：`Bool`/`Int`→`INT64 QUERYABLE SORTABLE`，
`String`/`UUID`→`STRING QUERYABLE SEARCHABLE SORTABLE`，`Date`→`TIMESTAMP QUERYABLE SORTABLE`，
`Data` 与非模型数组（如 `[UUID]`）→`BYTES QUERYABLE SORTABLE`；可选性不影响类型与索引。
to-one 关系镜像成一个 `STRING` 引用字段，to-many 靠子表反向键、自己没有字段。碰到映射表里没有的类型脚本
会**报错退出**（而不是猜），补进 `TYPE_MAP` 前先用 `export-schema` 看真实类型。

不要为了让 Debug 自动维护 Development schema 而给 Debug 单独一份 entitlements：Debug 与 Release 共用
同一个 bundle id、同一份本地 store，同一个 store 在两个 CloudKit 环境间来回切会反复重置镜像元数据并整库
重传。理由与替代方案见 `uTerm/uTerm.entitlements` 里的长注释。

## Build Versioning

- `MARKETING_VERSION`（用户可见版本，main.feat.patch）**两个平台各有一份真值源**；**两份的 main.feat（前两段）必须一致**，只有 patch 可以不同（2026-11-20 起，规则见发版 skill 的「版本号对齐」）：
  - macOS（`uTerm`）：`Config/Version.xcconfig`，由 **project 级** `baseConfigurationReference` 注入所有 target；
  - iOS（`uTermMobile`）：`Config/VersionMobile.xcconfig`，由 `uTermMobile` 与 `uTermMobileTests` 的 **target 级** `baseConfigurationReference` 引用。target 级 xcconfig 叠在 project 级之上，于是覆盖掉 macOS 那份 `MARKETING_VERSION`。
  不要在 pbxproj 里再写 `MARKETING_VERSION`（会覆盖 xcconfig）。改动后核对两边：`xcodebuild -showBuildSettings -scheme uTermMobile -destination 'generic/platform=iOS' | grep MARKETING_VERSION` 应为 iOS 那份，`-scheme uTerm -destination 'platform=macOS'` 仍应为 macOS 那份。
- 改版本只用命令，不要手改文件：
  - macOS：`make print-version` / `make set-version VERSION=x.y.z` / `make bump-patch|bump-minor|bump-major`
  - iOS：同名目标加 `-mobile` 后缀 —— `make print-version-mobile` / `make set-version-mobile VERSION=x.y.z` / `make bump-{patch,minor,major}-mobile`
- 底层是同一个 `scripts/bump-version.sh`（含自测 `scripts/bump-version.test.sh`），靠 `--mobile`（或 `--file PATH`）选目标文件，不是复制两份脚本。
- `CFBundleVersion`（build 号）由 `Set Build Number` Run Script 在编译期设为 **`git rev-list --count HEAD` + `Config/BuildNumberOffset`**（Makefile 的 `BUILD_NUMBER` / `make print-build` 同一算法），只写产物 Info.plist，源码无 churn。**不要手改**。偏移量文件的来历：2026-09-11 一次 `git pull --rebase` 把已发布 1.13.0 (build 379) 之前的 7 个 merge commit 压平，提交数从 382 掉到 373，Sparkle / TestFlight 都要求 build 号单调递增，于是用 `+9` 把计数接回去。它**只能调大、不能调小**，且只在「历史重写让计数低于已发布 build 号」时才动；平时发版不用管它。
- `uTerm`（macOS）、`uTermMobile`（iOS）、远控进程 `uTermRemoteHost`、灵动岛扩展 `uTermLiveActivity`、融合模式的窗口代理 `uTermWindowProxy` **各有一份**该 phase（脚本内容一字不差，UUID 不同：`CFCFCFCF000000000000F0F1` / `...F0F3` / `52484F53540000000000000B` / `4C495645414354000000000B` / `5750524F585900000000000C`；`...F0F2` 是 `Config` 组、`...F0F4` 是 `VersionMobile.xcconfig`，加新对象前先 grep 查重）。一个 `PBXShellScriptBuildPhase` 对象不能挂在两个 target 上，所以只能复制，不能共用；改脚本要五处一起改。窗口代理的版本号（`MARKETING_VERSION`）同样走 project 级 xcconfig，bundle id 是 `$(UTERM_BUNDLE_ID).window-proxy`；辅助程序为每个远端 App 建的壳（`~/Library/Caches/com.uozi.uTerm/ProxyShims/`）的 bundle id 与版本号从包里这份的 Info.plist 取。
- **一次构建只用一个号**：脚本先看构建设置 `UTERM_BUILD_NUMBER`，有就用它，没有才现查 git。Makefile 的 `BUILD_NUMBER` 一次 make 只算一次（`:=`），经 `$(BUILD_NUMBER_ARG)` 交给每一条 xcodebuild（`internal/release.mk` 的 archive 同样带上）；新加 xcodebuild 命令也要带。原因：各 target 的这个 phase 在构建中各自的时刻跑，构建途中有新提交时 App 与包里的远控进程会拿到不同的号，远控进程见 App 的号和自己不同就当自己是更新前的旧进程、退出不服务，远控与中继整个不可用（2026-11-26 远控 1571 / App 1572，手机上 Mac 一直「不在线」）。Xcode 里直接编或手敲 xcodebuild 没有这个设置，仍可能撞上，所以 mac 的 `Embed Shell Agent` 阶段拷完远控进程后核对两边的 `CFBundleVersion`，不一致直接让构建失败（重编一次即可）。
- 该脚本需要所在 app target 的 `ENABLE_USER_SCRIPT_SANDBOXING = NO`（两个 app target 都已设，测试 target 不需要）。不要改回 YES，否则脚本无法写产物 plist。
- build 号（不是版本号）两个平台仍**共用**同一个来源，所以同一次提交产出的 macOS DMG 与 iOS TestFlight 构建 build 号相同。TestFlight 要求同一 `CFBundleShortVersionString` 下 build 号**严格递增**——补传一次同一提交的构建会撞号，此时应先产生新提交（发版 skill 的 release commit 天然会 +1）。

## 发版

发版（Developer ID 导出、DMG、公证、Sparkle appcast、iOS 分发与 TestFlight、发布日志）是维护者专用的，流程、目标与脚本在
`internal/`（维护者私有，公开仓库没有；`Makefile` 末尾 `-include internal/release.mk` 接进来）。公开仓库只有面向用户的
`CHANGELOG.md`。

## 性能探针

- 列表/表格渲染的判定、读数、已排除的路与未决账全在 `docs/scroll-perf-findings.md`（开头有一页总表）；动手改列表前先读它的「与 uTable 结论不同之处」与「探针纪律」两节。
- 全量用 `make test-fast` / `make test-mobile-fast`（并行全跑，失败用例再串行复核，以串行结果为准）：实测 macOS 2368 个用例约 5 分钟（串行 40 分钟以上），iOS 217 个约 5 分钟。悬停探针和性能探针并行时会假红，性能探针在机器忙时串行也会红（脚本复核前会等负载回落，等不到会提示）；钥匙串用例在锁屏时必失败（-25308）。
- 有配对的算力 Mac 在线时用 `make test-dock`（`scripts/test-dock.sh`）：本机编好、签好测试包送过去并行跑，失败的回本机串行复核、以本机为准，
  本机同时可以打包。2026-12-17 实测全量 6390 条加签名打包共约 7 分钟（先后做约 16 分钟）。有人打开那台 Mac 的桌面就自动停（退出码 75）。
  那台 Mac 要有 Xcode、UDID 登记在开发者账号里且描述文件含它（Xcode 不会主动更新旧的描述文件：挪开本机缓存的那份再编一次）。
- 夹具在 `uTermTests/Support/`（`ProbeWindow` / `ProbeMetrics` / `VisionTextProbe`），自证用例 `ProbeSmokeTests`——**别再抄第二份**。
  Metal 文档的用例（读回画面、`waitUntil`、在视图树里找文档）用 `MetalDocumentProbe`，两端 `Support/` 各一份。
- 测试宿主里窗口进出场动画是关着的（测试包的 principal class `UTermTestBundlePrincipal`，`uTermTests/Support/TestHostWindowAnimations.swift`）：AppKit 收窗口的动画跑在 GCD 全局队列的工作线程上、等屏幕的 display link，全量跑到一半显示器睡了，每收一个窗口卡住一条线程，攒满 90 条（`kern.wq_max_constrained_threads`）后全局并发队列上的活全都排不上。别在用例里把 `NSAutomaticWindowAnimationsEnabled` 再打开（回归用例 `TestHostWindowAnimationTests`）。
- 跑法（含 worktree、`build-for-testing` + `test-without-building` 的完整命令、以及「不要加 `CODE_SIGNING_ALLOWED=NO`」等注意事项）见该文档的「跑法」一节。
- **iOS/iPadOS** 的测试 target 是 `uTermMobileTests`（宿主 `uTermMobile.app`，跑模拟器），一条命令 `make test-mobile`（换机器传 `MOBILE_DESTINATION`）。
- iOS 侧的 target 配置、夹具（`uTermMobileTests/Support/`）、基线读数与八条坑（模拟器运行时要单独下、`uTerm/` 加 AppKit-only 文件要同步改 `membershipExceptions`、CloudKit 报错是常态……）见 `uTermMobileTests/README.md`。
- **终端（Ghostty）的滚动与渲染**：读数、十轮返工的经过是维护者的内部测量记录（不在公开仓库，见 `docs/ghostty-eval/README.md`），定下的预算与结论写在用例与 `vendor/libghostty-spm/UTERM-PATCHES.md` 里；`docs/scroll-perf-findings.md` 里终端渲染的部分是旧引擎的。
  - Mac：`GhosttyMacScrollTests`（造带 phase 的滚动事件，读 IOSurface 核行界）、`GhosttyMacHostTests`、`GhosttyFontRenderingTests`（读像素核字重与标点位置）。夹具 `uTermTests/Support/GhosttySurfaceRig`（真的 surface + 在屏窗口）。**测试窗口被遮挡时显示节拍会停、第一帧常常是空的**：读画面的用例要等到有内容且连续两次读数相同才取帧；这几类并行时偶发假红，串行复核为准。
  - iOS：`uTermMobileTests/Probes/` 下的 `GhosttyScrollEdgeTests` / `GhosttySystemScrollJitterTests` / `GhosttyCapturedMomentumTests` / `GhosttyScrollFeelTests` / `GhosttySmoothScrollPixelTests`，回前台与隐藏标签是 `GhosttyBackgroundTests` / `TerminalHiddenRenderingTests`。模拟器只有 60 Hz，按 120 Hz 判定的几条（`GhosttyFrameBudgetTests`、`GhosttyOnScreenScrollTests` 的 fling、`GhosttyScrollFeelTests`、`testFlingMomentumRunsAtDisplayRate`）在模拟器上必红，要看真机。
  - 真机测量用维护者指定的那台（见 `internal/CLAUDE.md`），别的真机不要装包、不要跑测试。设备锁屏时 xcodebuild 会直接退出。
  - 测量用例默认跳过，开关是 `TEST_RUNNER_GHOSTTY_MEASURE=1`（Mac 的 `GhosttyMeasureTests`）/ `UTERM_MEASURE=1`（iOS）。量时间、帧率时别和别的编译同时跑。

## 界面画廊（`make gallery`）

`uTermTests/Support/UICatalog/` 是 macOS 每个窗口 / 状态的目录（移植自 uTable 的同名设施）：每条记录一个层级 ID + 构造闭包，
`UICatalogSnapshotTests` 浅深各渲一张，`make gallery` 拼成 `build/ui-gallery/latest/index.html`（`GALLERY_FILTER=子串` 只渲一部分，
`GALLERY_ARTIFACT=<目录>` 另出 Artifact 发布包，`make gallery-diff` 比改动前后）。

- 夹具全是假的：内存 SwiftData、一次性设置存储、`MockSFTP`、终端接 `MockBackend` 喂写好的 ANSI 输出、并行执行用假执行器 + 脚本化的
  `MockLLMClient`。**不连任何真主机**（转发规则别开 `autostart`，会真去连）。
- 终端是真的 Ghostty surface：`cacheDisplay` 拍不到 Metal 画面，渲染器把 IOSurface 那一帧贴回去；有终端的记录标 `live: true`
  （窗口透明地摆在屏上才有显示节拍）。Code 窗口的会话记录（Metal）同理：渲染器读回画布最后一个画面贴回去。
- 测试宿主带沙盒、写不进仓库：图挂成 XCTest 附件，`scripts/ui-gallery.py collect` 从 xcresult 导出。
- 要和用户看到的一样：整窗记录带系统红绿灯（单独拍了贴回去）；测试宿主不是前台 App，`UICatalogWindow` 覆盖了 AppKit
  判断「活跃外观」的私有方法，否则红绿灯是灰的。工作区的状态栏遥测走真解析器（`TelemetryModel.tick()` 吃写好的输出），
  预览区空着时的「最近打开」走真的打开 / 关闭流程填。离屏 `cacheDisplay` 画 CALayer 投影和屏幕合成器不一样（模糊大、
  偏移方向反），拍的那一下按比例改回去再还原（`UI_GALLERY_SHADOW_RADIUS` / `_OFFSET` 可调，默认 0.6 / -1.6，对着主按钮量的）。
  和装好的 App 对不上时，先拿 App 的真窗口截图比一遍。
- 产品侧只加了画廊用的注入口：`WelcomeView(initialPane:initialSelection:)`、`WorkspaceWindowView(catalogModel:)`、
  `TerminalWindowView(catalogModel:)`、`CodeWindowView(catalogModel:)`、`SFTPWindowView(catalogTabs:)`、`ParallelRunWindowView(catalogModel:)`、
  `ServerFormView(catalogStartsAtBottom:)`（表单停在最底下，拍跳板机那一节），App 里都走默认值；
  iOS 侧 `RemoteDesktopSession.showGalleryWindow`（不连 Mac，把一张图当窗口模式的画面送进画布，官网截图用）；`TelemetryModel.tick()` 由 private 放宽成 internal。
- Provider 页不在画廊里：Mac 是 `ProviderPaneSnapshotTests`（设 `UTERM_REMOTE_SHOTS` 才拍），iOS 是 `ProviderScreenSnapshotTests`；
  夹具含有画面带终端 / 文件的、没有画面的主机、只读、不可用、不认识的种类、长名字，两端各拍一张 RTL。
- iOS 对应的是 `uTermMobileTests/Probes/StyleGalleryTests`（压力夹具，核排版，见 `uTermMobileTests/README.md`）；宣传用的干净几屏是
  同目录的 `PromoGalleryTests`（文件名 `promo-*`，同一个开关 `UTERM_STYLE_SHOTS_DIR`）。其中 `testPromoScreensOnDevice` 在
  iPhone Duo 模拟器里整屏挂真的外壳、由宿主脚本 `simctl io screenshot` 截（带状态栏那一列与屏幕圆角）；远程桌面的窗口模式用
  Mac 画廊「终端窗口/手机窗口模式」那张图当画面。终端里的 Claude Code 是真的录制（`Recordings/README.md`）。
- 官网在维护者私有仓库（`internal/website/`，公开仓库没有），产品画面只取这些截图，不手画界面。

## 文案目录（`uTerm/Localizable.xcstrings`）

两端共用一份 String Catalog。里面的键是编译器抽出来的：`SWIFT_EMIT_LOC_STRINGS = YES` 让每个源文件编译时吐
一份 `.stringsdata`（文件里进了 `LocalizedStringKey` 的字面量：`Text("…")` / `navigationTitle` / `.alert("…")` /
`Window("…")` 等；走 `String` 参数的文案——`SettingsRow` 的 label / hint、`MInsetRow` 的 label、`UDButton` 的
title——编译器不抽，所以调用处要包 `String(localized:)`，见下面「多语言」）。把 `.stringsdata` 合进目录这一步只有 Xcode 的 IDE 在构建后会做，
`xcodebuild` 不做，Apple 的 `xcstringstool sync` 只保留带翻译的条目（一跑会删光几百个未翻译的空壳键，别用）。

- **抽文案用 `make sync-strings`**：先把 `uTerm`（mac）与 `uTermMobile`（iOS 模拟器）各编一遍拿到两端的
  `.stringsdata`，再用 `scripts/sync-strings.swift` 合进目录——输出格式逐字节对齐 Xcode（排序、空壳写法、
  文件末尾无换行），所以之后 Xcode 再写也不会产生无意义的 diff。规则同 Xcode：新键加空壳；代码里没了且
  有翻译的标 `stale`；没了又没翻译的删掉（`--no-prune` 改成只标 stale）；`manual` 的永不动。
- `make check-strings` 只核不写，目录落后于代码时非零退出（发版前自检）。
- 两端的 `.stringsdata` 必须都给：mac-only 文件只有 mac 构建才产出，只喂一端会把另一端独有的键当成
  「代码里没了」。工具在某个目录下找不到 `.stringsdata` 会直接报错。
- 自测：`bash scripts/sync-strings.test.sh`（含用仓库真实目录做的 round-trip 校验）。

### 多语言（2026-11 起）

源语言简体中文（`developmentRegion = zh-Hans`），另带 **en、zh-Hant（台湾用语）、ja、ko**。目录里每个键都要带齐这四种，
`make check-translations`（`scripts/translations.py`，自测 `scripts/translations.test.sh`）缺一个或占位对不上就非零退出。

- **写文案的规矩**（新代码照做，否则那句话永远是中文）：
  - 走 `String` 参数的地方（`SettingsRow` / `MInsetRow` / uAppKit 的 `UDButton` 等的标题、模型里返回 `String` 的
    `title` / `label` / `message`、`errorDescription`、交给 `NSAlert` 的文字）一律 `String(localized: "…")`。
    SwiftUI 直接收字面量的（`Text("…")`、`Button("…")`、`.help`、`.alert` 标题、收 `LocalizedStringKey` 的自家 helper）不用包。
  - 拼接写成一个带插值的整句（`String(localized: "已连接\(name)")`），别 `"…" + x`；列表分隔符用
    `String(localized: "、", comment: "并列项之间的分隔符")`。
  - 插值：`String` 直接插；表示**数量**的 `Int` 直接插（英文会走复数）；**标识**类整数（端口、PID、年份、版本、错误码、
    核对码）插 `String(x)`，否则按区域加千分位（`47,310`）；`Double` 等先格式化成 `String`。
  - 短而有歧义的词加 `comment:`。同一句中文在两处意思不同（如侧栏的「置顶」和菜单动作「置顶」）就给其中一处显式的键：
    `String(localized: "sidebar.pinned", defaultValue: "置顶", comment: …)`，并在目录里手写它的 zh-Hans 值。
  - 不翻译：日志、断言消息、`#Preview`、测试；示例终端输出用 `Text(verbatim:)`。**不要拿显示文字做比较 / 前缀匹配**
    （换了语言就失效）——用错误类型或 code（例：`RemoteMacLocalFileError`、`SSHConnectionError.authenticationFailed`）。
  - 发给大模型的提示词照旧用中文写，但要求模型回答用界面语言：`AgentReplyLanguage.displayName`（uAppKit 审批理由同理）。
- **翻译流程**：`make sync-strings`（新键进目录）→ `python3 scripts/translations.py missing --out todo.json`（带源码位置）
  → 翻成 `{"键": {"en": …, "zh-Hant": …, "ja": …, "ko": …}}` → `python3 scripts/translations.py merge todo-out.json`
  → 再 `make sync-strings`（回到 Xcode 格式）→ `make check-translations`。术语统一：主机 host / 主機 / ホスト / 호스트，
  中继 relay / 中繼 / リレー / 릴레이，远程控制 Remote Control / 遠端控制 / リモート操作 / 원격 제어，标签页 tab / 分頁 / タブ / 탭，
  会话（终端）session / 工作階段 / セッション / 세션，对话（AI）conversation / 對話 / 会話 / 대화；句中「」引用的设置名必须和那个设置自己的译名一致。
- **界面语言**：mac 的「设置 › 外观 › 语言」（`AppLanguage`）写本进程的 `AppleLanguages`，重启生效；iOS 用系统设置里的 App 语言。
- **别的进程**：远控进程（`uTermRemoteHost`）与 `uTermShellAgent.xpc` 也带这份目录（pbxproj 里各有一条只含
  `Localizable.xcstrings` 的例外；shell agent 为此加了 Resources 阶段），但**包里只留它们自己用到的那几百条**：
  各自的 `Subset Strings` 脚本阶段（`scripts/subset-strings.py`，自测 `scripts/subset-strings.test.sh`）在 Resources
  之后按本 target 的 `.stringsdata` 从目录取子集、换掉 Xcode 编出的全量（全量一份 7 MB，四处各放一份时包有 108 MB）。
  所以这两个 target 的 `SWIFT_EMIT_LOC_STRINGS` 必须开着（关了脚本报错），它们的代码里也**不能按变量取文案**
  （`String(localized: String.LocalizationValue(变量))`、`LocalizedStringKey(变量)`：编译器抽不出键，子集里就没有，
  界面上显示中文原文）。新加带文案目录的辅助进程照这个做。裸可执行文件 `uterm-ssh` 没有 bundle，
  `uTermSSH/SSHHelperBundle` 往上找外层的 `uTerm.app` 取文案。uAppKit 的每个 target 自带 `Localizable.xcstrings`，
  包里的文字必须 `bundle: .module`。
- **Info.plist 文案**：主程序 `uTerm/InfoPlist.xcstrings`（对 iOS 排除）、iOS `uTermMobile/InfoPlist.xcstrings`、
  holder 的 `Config/uterm-holder/<语言>.lproj/InfoPlist.strings`（由 Run Script 拷，加语言要改脚本）、远控进程的
  `uTermRemoteHost/<语言>.lproj/InfoPlist.strings`。
- **命令行**：`scripts/utermctl` 自带翻译表（`TRANSLATIONS`，按 `UTERM_LANG` → 系统 `AppleLanguages` → `LANG` 选语言），
  App 那一侧的 `ControlHandler*` 消息跟 App 的语言走。`--json` 的字段名、错误码不翻译。

## 雷电 5 RDMA 算力与存储底座（双机联调与构建加速）

- 本机（MacBook Pro）与配对的算力母舰（Mac Studio）通过雷电 5（80 Gbps RDMA，`7+ GB/s` QP2 零拷贝通道）连接，双机统一规范路径为 `/Users/Shared/Workspace/uozi/uTerm`（本机软链指向当前仓库，母舰共享 LLVM CAS 编译缓存 `/Users/Shared/Workspace/.uterm/cas-cache`）。
- 耗时编译优先使用 `make offload-build`（或 `utermctl offload -- <cmd>`）；全量 XCTest 回归优先使用 `make shard-test`（或 `utermctl shard-test --scheme uTerm`，65% 母舰 + 35% 本机并发分片）；开辟后台独立工作树使用 `utermctl workspace spawn-agent --branch <branch>`。拔线离线时 `offload` 与 `shard-test` 均会自动 0 报错回退本机执行。
