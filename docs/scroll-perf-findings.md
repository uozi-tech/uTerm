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

8. **可增长的 `TextField(axis: .vertical)` 和 `TextEditor` 每按一键都跟全文长度走**：把整篇在绑定和文本存储之间来回对、整篇量高。换 `PlainTextEditor`（`NSTextView` / `UITextView`，量高只排开头几行）。一键的主线程 CPU（`NativeSurfaceCostTests` / `NativeSurfaceCostProbeTests`）：

   | 已有文字 | macOS TextEditor | macOS TextField | macOS 原生 | iOS TextField | iOS TextEditor | iOS 原生（输入框 / 文本框） |
   |---|---|---|---|---|---|---|
   | 10 KB | 20 ms | 24 ms | 7–9 ms | 24 ms | 17 ms | 5 / 8 ms |
   | 100 KB | 101 ms | 118 ms | 16 ms | 216 ms | 105 ms | 6 / 9 ms |

9. **一直往末尾接、贴着底看的输出用 TextKit 1**：TextKit 2 每接一行要把视口重排几遍，还会去查拼写、认链接（`NSTextCheckingOperation`）。并行执行 24 台 × 1200 行，一拍 p50：懒栈 11.4 ms、TextKit 2 47 ms、TextKit 1 加共用写入节拍（`ParallelOutputPump`，每帧最多 5 ms）1.9 ms；10 秒里收到的心跳 361 → 736 拍。iOS 的四格网格也一样：每来一批就写的 `UITextView` 占主线程 54%，比懒栈的 42% 还差；攒成至多 50 ms 写一次后 24–29%。
10. **不滚的 `UITextView` 会给每一行建一个视图**（1200 行的格子几千个），`NSTextView` 不会。iOS 的长输出让文本视图自己滚。
11. **SwiftData 属性别在每次更新里按行读**：`profiles.map(\.id)` 2000 台就是几毫秒，`ForEach` 自己还要读几遍。行身份用对象身份（`ObjectIdentifier`），搜索与计数读 `HostSearchIndex` 存着的值。欢迎页主机列表只改了行身份、再在条数变时换掉整叠懒栈（`.id(profiles.count)`，不逐条对增删），2000 台按一下 ↓ 18.3 → 9.0 ms，换筛选最慢一次 364–380 → 24–29 ms。
12. **搜索先折叠再 `contains`**：`localizedStandardContains` / `localizedCaseInsensitiveContains` 逐条调用，比对一份折叠好的字符串做子串查找贵几倍。
13. **`TimelineView(.periodic)` 不看内容变没变**：并行执行的计时每 0.1 秒让整条进度栏重排，跑着占主线程一成、跑完也不停；换成自己走表的 `NSView` 后跑着 0.4%。

14. **半透明的字别交给 `NSTextField` 画**：暗夜下 `UD.text4`（38% 的白）画出来像 60%，和旁边 SwiftUI 的字对不上；在 `draw(_:)` 里自己画，或用 `NSTextView`，深浅一致。

15. **iOS 等高卡片只建看得见的（`MCardWindow`）**：首页以前 120 台以内全建、以上懒加载。现在首次打开与台数无关：100 台 304 → 95–105 ms，120 台 408 → 96–107 ms；滚一步 120 台 10.6 → 5.9–8.1 ms。卡片上的长按菜单由网格统一挂，每张卡各挂一个时滚一步多 3 ms。
16. **自己另起的宿主要转交整份环境**：先把会变的键读一遍（`forHosting`），不然变了不会再更新；`colorScheme` 用宿主自己的（`MHostedContent`），照抄外层的话切换深浅色后字停在旧颜色上。
17. **macOS 要滚得顺的 `NSScrollView` 别覆盖 `scrollWheel`**（它的裁剪视图、文档视图也一样）：类里一有这个覆盖，`isCompatibleWithResponsiveScrolling` 就是 false，AppKit 不再自己接管手势。独立小程序在 120 Hz 内屏上量（合成手势，各两轮），松手后的惯性每步 16.7 ms，不覆盖时 8.3 ms；手指还在动的那段两种一样，跟着事件走。要先看一眼滚轮事件的，用本地事件监视器（`DocumentWheelRouter`）；要让给外层的，在 `hitTest` 里对滚轮事件让开。回归 `MarkdownScrollBounceTests.test_scrolling_stays_responsive`。

### 已用数据证伪的路（别重走）
- **iOS 并行执行窄屏列表换文本视图**（2026-12-22）：格高随输出，给高度要先把整格排一遍，第一次翻到 2400 行的格子 165ms（懒栈中位数 ~30ms）；每 100 行切一块放进懒栈，外面那层懒栈的估高和它来回打架，`layoutIfNeeded` 停不下来。
- **主机列表、文件表、工作区文件树换 `NSTableView` 托管 SwiftUI 行**（2026-12-22）：文件表按一下 ↓ 14–16 ms，换了不变，挂载从 15 变 27 ms。主机列表换了是快一倍，但把行身份改便宜之后懒栈一样快（见第 11 条），挂载 4 ms 对 17 ms；而且每行一个宿主，滚动时的悬停事件不稳定（`WelcomeServerListHoverGateTests`），环境也得自己转交。
- **分组外层无条件换 `LazyVStack`**：小规模真档（10 组 / 50 行）p95 反从 2.00ms 飙到 15.41ms（故保留 `lazyRowThreshold = 120`）。
- **只换懒栈不做「悬停才建」**：把成本从挂载搬到滚动时现建行，200 条档超预算 0% → 20%。
- **传输浮层行去 `Button` / 进度写加第二层节流**：`LazyVStack` 与源头 4Hz emitter 已压住，二次节流属于死代码且破坏同步测试。
- **Shell 网格留在 SwiftUI 里修**：`scrollTo(edge: .bottom)`、`.defaultScrollAnchor`、行戳 `.equatable()`、50 行分块等均无法把极端档压进 8.33ms（已换 `ParallelOutputView`，见上面第 9 条）。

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

- **欢迎页左侧栏**：2000 台 / 60 组击键 ~15ms（10 组 ~5ms）：剩下的是非 lazy 的分组 `ForEach` 和每组一行的快捷键按钮，跟组数走。
- **⌘K 命令面板**：2202 项击键 ~7.2ms，剩下的是合并、分组（`groupCommandPaletteByMatchPriority`）。
- **SFTP 文件表**：5 标签同时挂载 75ms；20000 条目筛选第一键 ~89ms（建折叠名字和换掉整屏的行），之后 16–31ms。传输进度写入整表失效与浮层 `rows` 每 body 排序（高并发调大时需重估）。
- **iOS 并行执行窄屏列表**：仍是懒栈。跨格一跳 p50 ~30ms、跟每格行数无关，但 1200 / 2400 行时偶尔有一跳 0.4–2 秒。
