# uTerm 列表 / 表格渲染性能探针手册

> 本文已精简为可复用的**跑法、已证伪路径、探针纪律与仍开着的未决账**；2026-09 历史逐视图原始读数表与已随旧引擎/旧 SwiftUI Markdown 淘汰的记录保存在 git 历史中。终端（Ghostty）渲染结论见 `vendor/libghostty-spm/UTERM-PATCHES.md`，Markdown（Metal `markdown-core`）测试见 `uTermTests/Features/Preview/MarkdownPreviewCostTests.swift` 与 `MetalDocumentProbe`。

## 1. 夹具与跑法

- **夹具位置**：macOS 在 `uTermTests/Support/`（`ProbeWindow` / `ProbeMetrics` / `VisionTextProbe` / `MetalDocumentProbe`），自证用例 `ProbeSmokeTests`；iOS 在 `uTermMobileTests/Support/` 与 `uTermMobileTests/Probes/`（详见 `uTermMobileTests/README.md`）。**禁止复制第二份夹具。**
- **跑单类探针**（已内置 Xcode 27 CAS + Prefix Mapping，跨 worktree 40s 级编译）：
  ```sh
  make test-fast          # 全量并行 + 失败串行复核
  make test-dock          # 算力 Mac 并行 + 本机串行复核
  # 单类探针（必须带 TEST_RUNNER_UTERM_REPO_ROOT 供 testRepoRoot 使用，且不要加 CODE_SIGNING_ALLOWED=NO）：
  TEST_RUNNER_UTERM_REPO_ROOT="$PWD" caffeinate -dimsu xcodebuild test-without-building \
    -project uTerm.xcodeproj -scheme uTerm -destination 'platform=macOS' \
    -derivedDataPath build/DerivedData -enableCodeCoverage NO -parallel-testing-enabled NO \
    -only-testing:uTermTests/ProbeSmokeTests
  ```
- **注意事项**：
  - **不要加 `CODE_SIGNING_ALLOWED=NO`**（Keychain 用例需要 entitlement）。
  - 跑性能探针时避免与重编译并发；不要全局 `pkill -f`。
  - 沙盒内 `CKError "Service Unavailable"` 是连不上 `cloudd` 的常态；内存 `ModelConfiguration` 必须带 `cloudKitDatabase: .none`。
  - 全量并行下偶发负载假红的时间型护栏（单跑复核为准）：`WelcomeSidebarCostTests.testSidebarScale`、`ServerListSelectionScrollProbeTests.testSelectionDrivenScrollToStaysResponsive`、`GlobalForwardingRowHoverTests.testExtremeScale`、`CAMotionCostTests.testPulseDotCostsNoMainThreadCPU`。
  - iOS 模拟器刷新率跟随宿主（常见 60 Hz），按 120 Hz 判定的流畅度用例（`GhosttyFrameBudgetTests`、`GhosttyOnScreenScrollTests` fling、`GhosttyScrollFeelTests`）需在真机看。

## 2. 已验证规律与排除的死路（动手改列表前必看）

### 与 uTable 经验不同的地方
1. **形态可移植，量级不可照搬**：先用探针量当前视图真实量级，不要套用其他工程的倍增预期。
2. **`.help` 悬停门控不是万能刀**：仅在「行常驻且行内挂多个自建平台 tooltip 视图」时有收益；每行一个 `.help` 在 20,000 条目档的帧差在噪声内。
3. **`onHover` 不是每行一个 AppKit 追踪区**：瓶颈在 SwiftUI 内部 hover 区域表；高密列表用整表单一跟踪层（`RowHoverTracker`）可将滚轮下「光标在内/在外」的 1.38–2.60× 差异压平至 ~1.0×。
4. **先查 body / 行体里的循环，再数控件**：如侧栏高频读 SwiftData 属性、命令面板单次 body 重复 filter+dedupe+group、`@Model` 计算属性里暗藏 `JSONDecoder`（45µs/行）。

5. **`NSViewRepresentable` 包着很多子视图时自己答 `sizeThatFits`**：不答的话 SwiftUI 每次排版都问 AppKit 的 `fittingSize`，把整棵子树的约束加进布局引擎算一遍。代码编辑器（一行一个子视图）因此滚一步、按一个键都跟着全文长度走：1.5 MB 时 378 / 397 ms，答了之后 0.3 / 2.6 ms（`CodeEditorCostTests`）。
6. **存着的大结构体要原地改**：`if var document = self.document { document.update(…) }` 时手里有两份，每个数组、字典都整个拷一遍；写成 `document?.update(…)`。会话记录流式每批因此从跟着整篇走变成只跟末尾走（`TranscriptUpdateCostTests`）。
7. **读数看 `-O`**：测试包默认是 `-Onone`，Swift 侧的占比会失真。另开一个 DerivedData、`build-for-testing` 时加 `SWIFT_OPTIMIZATION_LEVEL=-O` 编一份量（Debug 配置不变，`@testable` 照用）。

### 已用数据证伪的路（别重走）
- **分组外层无条件换 `LazyVStack`**：小规模真档（10 组 / 50 行）p95 反从 2.00ms 飙到 15.41ms（故保留 `lazyRowThreshold = 120`）。
- **只换懒栈不做「悬停才建」**：把成本从挂载搬到滚动时现建行，200 条档超预算 0% → 20%。
- **传输浮层行去 `Button` / 进度写加第二层节流**：`LazyVStack` 与源头 4Hz emitter 已压住，二次节流属于死代码且破坏同步测试。
- **Shell 网格贴底替代方案**：`scrollTo(edge: .bottom)`、`.defaultScrollAnchor`、行戳 `.equatable()`、50 行分块等均无法把极端档压进 8.33ms，终局只有自绘终端面（C 档）。

## 3. 探针纪律（P1–P12：踩到就会得出假读数）

- **P1**：不要靠换 `rootView` 驱动 `@State` 重跑 body（同类型根视图会保留旧 `@State`），用 `@Observable` 盒子。
- **P2（SwiftData 三条）**：① 多档 `ModelContainer` 必须在挂第一个窗口前全建完，否则拆窗后重建会 SIGTRAP；② 内存库必设 `cloudKitDatabase: .none`，否则被 cloudd 重试挂住 ~100s；③ 换档时不要在旧 `@Query` 观察者未散时 `save()`，先 `closeAllWindows()` + 0.25s runloop，且数据造在 `container.mainContext`。
- **P3 / P4**：AX 树里纯 `Text` 在 `accessibilityValue`/`accessibilityTitle` 不在 `accessibilityLabel`；`.accessibilityAction(named:)` 落在 `accessibilityCustomActions()`。
- **P5 / P6**：流式贴底探针必须从空列表起流并断言 `tail-gap`；`proxy.scrollTo` 严禁传 `UUID?`（`Optional<UUID>` 与 `UUID` 不匹配会静默不滚）。
- **P7**：前→后对比一律单跑该用例，整类连跑会抬高基线与 RSS。
- **P8 / P9**：`alphaValue = 0` 窗口需每拍显式 `layoutSubtreeIfNeeded()` 并以「拍数」为判据；`@State` 有相等性去重，必须让输入数据真实变化（`mutateSource`）。
- **P10**：不等高 `LazyVStack` 滚到底不能一步跳 `maxOffset`，必须逐屏滚动并每步交付布局。
- **P11**：队列性能探针要造「前面堆满历史已完成项、活动项在队尾」的 `makeAgedQueue`，避免 `firstIndex` 一步命中掩盖 O(n)。
- **P12**：同时关注「挡真光标」（`blindsRealMouse`）与「内容区固定合成光标」（`transparentOnScreen(cursorAt:)` / `reportsSyntheticCursor`），后者才能量到真实滚轮经过行悬停的账。

## 4. 仍开着的未决账（按当前代码有效项）

- **并行执行 · Shell 网格**：极端档仍超 8.33ms，是唯一判定终局为自绘终端面（C 档）的视图。
- **欢迎页**：左侧栏 2000 台 / 60 组击键 ~21ms（非 lazy 分组 `ForEach`、`WelcomeSidebarNav.shortcutHint` 线性查找、11 个零尺寸快捷键按钮）；`WelcomeView.existingGroups` 每次 body 扫全表（~1.17ms）。
- **⌘K 命令面板**：2202 项击键 ~7.1ms（可预算小写化 title/detail 或移出主线程）。
- **SFTP 文件表 / 传输浮层**：5 标签同时挂载、筛选击键 ~52ms；传输进度写入整表失效与浮层 `rows` 每 body 排序（高并发调大时需重估）。
- **端口转发列表**：单主机异常规则行仍退回逐行 `.onHover`；全局 1000 行档剩 4.5% 帧越线（单行 `UDToggle` + 徽标本体开销）。
- **其他低优项**：`UDesignKit` 19 处通用 `.onHover`、Agent 面板冷挂载 0.9–1.3s 未拆项计时、历史下拉仅列最近 50 条。
