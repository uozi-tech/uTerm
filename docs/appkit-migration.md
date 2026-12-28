# Mac 版界面从 SwiftUI 迁到 AppKit

目标：外观和操作方式不变，界面逐块换成 AppKit。原生控件用 uAppKit 的（见 uAppKit 的 `docs/appkit-migration.md`），
不在这里另写一套。iOS 版另做；`uTermLiveActivity` 必须保留 SwiftUI。

## 进度

八批全部改完：应用入口、主菜单、窗口外壳；设置、授权引导、已知主机；密钥、导入、分组、VPN、主机表单、欢迎页；文件浏览、
预览、编辑器、外部打开；端口转发、并行执行、命令面板；远程控制、Provider；Code、AI 助手、控制台；终端窗口、工作区、SFTP 窗口。

还留着 SwiftUI 的地方：

- 每扇窗口外面的薄壳：取环境里的对象、限定最小尺寸、`TitlebarDragRegion`（只有 SwiftUI 的宿主视图要它）。
- Metal 文档里嵌的小件（审批卡片、计划卡片、附件）：文档的插槽接 `AnyView`，两端共用。
- 编辑器、Markdown、图片预览的外层，两端或测试共用；里面本来就是 AppKit 视图。
- 应用锁的盖板、主机表单和 VPN 表单的弹窗外壳，仅 DEBUG 的组件画廊。

### 还是 SwiftUI 的

2026-12-28 和「uTerm x tolo」那条线合并后，这些新界面还没迁，约 3600 行，都在 bot 窗口里（外壳已经是 AppKit，经 `LocalShellAreaPage.codeTab` 挂进来）：

| 界面 | 文件 |
|---|---|
| bot 列表、bot 页的头和提示、新建 / 编辑 bot | `Bots/Views/BotBrowser`、`BotCodeTab`、`BotViewParts` |
| 会话页（派出的任务、审批、提问、输入框） | `AgentSession/Views/AgentdSessionView`、`AgentTurnMenus` |
| 会话总览（两端共用） | `AgentSession/Overview/AgentOverviewList` |
| 右侧面板（会话、过程、文件、命令输出） | `ClaudeHistory/Views/CodePanel*`、`AgentRunOutputView` |
| 过程、后台任务条（两端共用） | `ClaudeHistory/Views/AgentProcessViews` |
| 聊天里的计划卡片、权限卡片、待处理数字 | `Console/Views/ConsoleCardViews`、`AttentionBadge` |

`BotViewParts` 是只给这些用的旧控件，迁完一起删。两端共用的几份迁的时候，iOS 那一半要先挪到 `uTermMobile/`。

## 外壳的结构

- 入口在 `UTermEntryPoint`，自己起 `NSApplication`；`UTermLifecycleDelegate` 管生命周期与链接。
- `App/AppController.swift`：全 App 共用的对象与接线，进程里一份。
- `App/Windows/`：`AppWindows` 创建并持有全部普通窗口，同一个身份只开一扇；每种窗口在
  `AppController+Windows.swift` 登记一次。开窗口写 `private let openWindow = AppWindowOpener()`，用法同 SwiftUI 的
  `openWindow`；关窗口用环境值 `closeWindow`（弹窗里仍用 `dismiss`）。
- `App/Menu/MainMenu.swift`：整个主菜单。系统标准项的译文取自系统自己的用词，键用 `menu.` 开头。

## 一块界面怎么迁

外面留一层很薄的 SwiftUI 外壳：从环境里取对象、管 `.sheet`，里面用 `AppKitHost { SomePage(…) }` 放整块 `NSView`。
窗口外壳、测试和画廊因此不用跟着改。

- `Shared/AppKit/`：`Preference`（顶替 `@AppStorage`）、`ModelQuery`（顶替 `@Query`）、`ListTable`（行数没有上限的列表）、
  `HoverRow`（可点的一行）、`FormParts` / `SelectField`（表单）、`BorderedBox` / `CardView`（成块内容）、`SlotView`（内容整个换掉的位置）。
- `WindowPage`：占一整扇窗口的页面。上屏、关掉、成为前台窗口各调一次；`onCommand` 只在前台窗口响应菜单命令；`layOut` 摆标题栏、
  内容卡、状态栏。⌘W、关窗确认、窗口登记这些看不见的接线是零尺寸的 `NSView`，用 `wire` 挂上去。
- `PageSlot` 整页换内容用，`SlotView` 换一小块用；左右并排的整栏用 `NSStackView.columns` 加 `ColumnDivider`。
- `SettingsSectionView`：带观察、通知、提示框和常用控件接线的基类。行一次建好，状态变了只改值或 `isHidden`，不重建整页。
- 成块的内容用细边框圈，不铺灰底。

## 踩过的坑

- **不要用 `NSHostingController` 当窗口内容。** 窗口转入后台、最小化时它也会触发内容的 `onDisappear`，终端窗口在那里收会话。
  用 `NSHostingView`（`AppServicesGateTests.testContentOutlivesHidingAndEndsWithClose` 看住）。
- `NSHostingView` 只更新 `contentMinSize`，不会把窗口撑大；解锁后换上正式内容时要自己撑（`AppWindowController.fitToMinimum`）。
- `scenePhase` 离开 `Scene` 就不更新，由窗口的可见状态算出来再给。
- `SlotView` 单独占一行时，横向抱紧优先级要低于页面「撑满宽度」的约束（480），否则整页会缩成一条。
- `UDSettingsRowView` 的标题很容易被压窄；行尾输入框的「想要多宽」优先级要低于 250。
- uAppKit 的按钮类不是 `open`，不能继承，自己画的行用 `HoverRow`。
- 没提供 `NSColor(UD.xxx)` 的文件要显式 `import SwiftUI`。
- 开关拨完先按模型的值摆回去：要先验证身份的、可能注册失败的，没成之前要留在原处（`SettingsSectionView.toggle`）。

- 重建子视图的地方用 `observe(distinct:)`：读的是集合里的一项时，集合别处变了也会触发，用普通的 `observe` 会把聊天记录、
  终端跟着重建。同一轮观察里改了自己读的值不会再触发，要手动再刷一次。
- `NSStackView(views:)` 默认不把子视图撑满（`.gravityAreas`），整栏并排要设 `.fill`。
- `WindowCloseProxy` 挂在窗口的关联对象上：窗口只弱引用 delegate，没人留着它，关窗前的确认就不出来了。
- 列表行自己处理按下的，要一起重写 `accessibilityPerformPress`，不然旁白点不动。
- `draggingEntered` 和 `draggingUpdated` 要一起重写，只写前一个，拖着动一下就变成不接收。

- `UDSettingsRowView` 右边放一排按钮时，按钮的字从短变长，行不会重新量宽，按钮会被挤没：这种行用 `setRows` 整行重建（见 `AgentdDaemonGroup`）。
- 别的进程画的界面（Tolo）上面不能盖任何一层，卡片用 `CardView(_, hostsExtension: true)`。

## 每批都要检查

- 画廊改前改后对比；窗口最窄、默认、很宽；长文字；浅色和深色；同一行控件等高（`LayoutProbe`）。
- 都在 Mac Studio 上跑，不占用本机屏幕。

## 速度上要留意的

- 铺满整块的视图别用 `draw(_:)` 画底色和边框：拉伸时每一帧都重画整块位图。只有底色的用 `updateLayer`，边框用四角固定、中间拉伸的小图。
- 内容没有大小时先别排：按零宽零高排会报约束冲突，光是记日志就能让窗口打开慢一倍。`AppKitHost` 等进了窗口才放内容；用例要等排过一遍再查大小和位置。
- 一扇窗口别拆成几个 `AppKitHost`：每一块都会让 SwiftUI 单独量一遍。
- 行多的页面直接摆位置，别用约束：一行要三十来条，打开时大半时间花在上面。设置行（uAppKit）、窗口标题栏、主机列表的行都是这样做的，改完打开快过 SwiftUI 版。约束和直接摆混着用反而更慢。
- 直接摆位置时用 `place(_:)`；文字标签先过一遍 `frame(forAlignmentRect:)`，不然会被截成「…」。
- 画字的字体用 `UDNSFont`，不要每次新建 `NSFont`：系统偶尔给出坏的，那一块画不出来。
- 每帧耗时受芯片频率影响，差一两毫秒要看指令数，再按接近真实拖动的间隔量一遍。
- 对比新旧两版要交替着量，同时看耗时和指令数；一边采样一边量会让数字偏。
- 表格的行代理（`NSTableRow`）没有新式辅助功能的键，用例里不要用 KVC 去读。
