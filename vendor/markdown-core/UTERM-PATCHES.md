# vendor/markdown-core

上游：<https://github.com/pluk-inc/markdown-preview>（MIT），取它的 `markdown-core/` 子目录，提交
`137c73c715e79ecda4da0d6e7bd0280d443094c7`（2026-12-11）。`LICENSE` 是上游仓库根目录的那份（子目录里没有）。

Markdown 核心：Odin 写的，md4c 解析 + CoreText 排版 + Metal 画字，C 接口在 `include/mdcore.h`（模块 `MDCore`）。
会话记录以后整份画成一个 Metal 文档用它（阶段 3 起）；现在只接进来，界面还没用。Swift 侧是本地包 `Packages/MarkdownCore`，
只链进 macOS 主程序 `uTerm`。

## 取了哪些、没取哪些

`scripts/sync-markdown-core.sh <上游检出>` 按清单的 `upstream_commit` 同步，只取编译要的：

- 取：`src/`、`include/`、`extensions/`、`pkg/`（md4c、diagram、ratex）、`build.sh`、`README.md`、`AGENTS.md`。
- 不取：上游的测试（`*_test.odin`、`testdata/`、`test.sh`）、两个对照工具（`pkg/diagram/oracle/`、`extensions/syntax/oracle/`）、
  跑分（`bench/`、`BENCHMARKS.md`、`pkg/diagram/bench/`）。整个子目录 63 MB，取下来 15 MB，其中 8.5 MB 是下面那个公式库。
- `pkg/ratex/lib/libmdcore_math.a`：公式排版的预编静态库（Rust 写的 RaTeX，源码在 `pkg/ratex/src`）。上游随仓库带着，
  好让编核心不用装 Rust。它是上游的输入、不是我们的构建产物，所以照上游原样放进来（双架构，不改这个文件），清单记它的 sha256、
  编前核对；`build.sh` 编的时候 `lipo -thin` 只取 arm64，App 里只有 arm64。阶段 5（iOS）要用 cargo 另编 iOS 的切片。

## 二进制

`MDCore.xcframework`（`libmdcore.a` + `Headers/MDCore/{mdcore.h, module.modulemap}`）不进版本库，`make mdcore` 放进
`Packages/MarkdownCore/BinaryTarget/`：

- 维护者本机：`UTERM_MDCORE_ARTIFACTS`（`internal/config.mk`）指向放 zip 的目录，按 `MDCORE.lock` 的文件名和 sha256 取、解开。
- 取不到 zip、或这里的源码和出 zip 时的不一样（清单的 `source_sha256`）：用 Odin 从本目录现编（`scripts/build-mdcore.sh`，约 1 分钟，
  要 `brew install odin`），stamp 记 `local-build <mdcore_version> <源码摘要>`。
- 只编 arm64、最低 macOS 15.0（清单的 `archs`、`macos_deployment_target`，同工程）。头文件放在 `Headers/MDCore/` 下一层：
  `ghostty-vt.xcframework` 的 `module.modulemap` 在 `Headers/` 顶层，两份拷进同一个 include 目录会撞。
- 编法见 `BUILD.md`。

## 本地补丁

补丁放在 `patches/`，按编号重放（`scripts/sync-markdown-core.sh` 同步完自动打，放不上就停下）；`mdcore_version` 的 `p` 后面是最大编号。
生成办法：改好文件后对上游原样 `diff -u --label a/<路径> --label b/<路径>`，存成 `patches/<编号>-<名字>.patch`。

- **0001 `source-code-locations-filename`**（`build.sh`）：Odin 编核心时加 `-source-code-locations:filename`。不加的话
  `runtime.Source_Code_Location`（断言、越界检查、分配器的出错信息里用）存的是编译机上的绝对路径，一份库里有 374 个
  （`/Users/<名字>/…/build/mdcore-build/…` 和 `/opt/homebrew/Cellar/odin/…`），会跟着 App 发出去。改成只留文件名，
  出错信息照样看得出是哪个文件哪一行。核对：`strings -a libmdcore.a | grep -c /Users/` 为 0。

- **0002 `transcript-bubble`**（`src/document/{document,alerts,parse}.odin`、`src/base/base.odin`、`src/layout/{alerts,layout}.odin`、
  `include/mdcore.h`）：会话记录里你说的话画成靠右的气泡。写法是提示块，种类 `uterm-you-<宽>`（`> [!uterm-you-320]`，宽度是宿主
  用正文字体量的那段话贴身要的点数，`AgentTranscriptArtDrawing.bubbleWidth`）：
  - 卡片靠一栏右边，宽 = 宿主给的宽 + 左右内边距 14，左边至少空 64；上下内边距 9、圆角 18。
  - 标签那一行不显示、不占高，也没有自己的卡片片段，正文第一块的片段往上伸过内边距、带上圆角，整个气泡是一块卡片。
  - 卡片的底色是样式新加的 `bubble`（不透明，描边才画满一圈），描边照提示块用 `code_border`。
  - 解析时把宽度记在块的 `Shape.bubble` 上、标签块记 `Shape.bubble_title`；`nest_x`、`push_containers`、`alert_room`
    按它排。`Shape` 因此大了 8 字节（56 → 64），一个分区放不下 59 块，`PART_BLOCKS` 改成 58（只影响核心内部的分区粒度）。
  - 只认最外层的那个 `uterm-you-…`；种类名对核心是「未知种类」，样子按提示（note）走的地方都被上面这几处盖掉了。

- **0003 `transcript-row-place`**（`src/layout/notes.odin`、`src/mdcore.odin`、`include/mdcore.h`）：新接口
  `mdcore_range_place(ctx, start, end, &top, &bottom)`，给源码里一段（UTF-8 字节）的块在页面上从哪到哪（排那几块，块在收起的提示块里就展开）。
  会话记录拿它垫搜索命中那一条的底色（画在画布下面，不挤动排版）、把命中那一条滚到视口中间。实现照 `heading_top`：
  `block_at_offset` 找头尾两块、`lay_out_block` 两块都排完再读位置（排后一块可能挪动前一块）。

- **0004 `transcript-glyph-weight`**（`src/renderer/shaders/quad.metal`、`src/renderer/metal_darwin.odin`、`src/base/base.odin`、
  `src/mdcore.odin`、`include/mdcore.h`）：样式新加 `glyph_weight`，灰度字形（不含彩色 emoji）每个像素的覆盖率取
  `1 / (1 + glyph_weight)` 次方，笔画边缘深一点、字稍粗一点，拉丁字母和中日韩字一起（苹方常规与中等之间没有别的档，
  靠字重做不到「一点点」）。核心不做字体平滑、按覆盖率画，同样的字重看着比 AppKit 画的细；2026-12-13 用户报
  「字体可以稍微加粗一点点」，宿主给 0.25。值经 `Uniforms.fade.y`（原来没用）进着色器，0 = 原样。

- **0005 `transcript-heading-scale`**（`src/base/base.odin`、`src/layout/{layout,selection}.odin`、`include/mdcore.h`）：样式新加
  `heading_scale[6]`，一到六级标题是正文的几倍，0 = 核心自己的（2、1.692、1.308、1.154、1、0.846，写文档的比例）。
  `HEADING_SCALE` 挪到 `base`，`Metrics.heading` 按样式算好，排版和选字读它。2026-12-15 用户报标题偏大（iOS 正文 17 时一级标题 34），
  宿主给 1.4 / 1.25 / 1.1 / 1 / 1 / 1（`TranscriptPlatform.headingScale`）。

- **0006 `copy-table-rows`**（`src/document/{address,cells}.odin`）：选区跨过两块以上时，里面的表格拷成一行一行、格子之间制表符
  （`mdcore_selection_text`）。上游只有选区两头都在同一张表里才这样，连着表格外面的字一起选时一格一行，粘进表格软件、聊天里都
  看不出是表；2026-12-19 用户定成一行一行。格子范围取画高亮用的 `table_selection`（一头在表里 = 整行，整张跨过 = 整张），拷出来的
  就是高亮的那些；按行写的循环从 `cells_reader_copy` 抽成两处共用的 `append_rows`，行与行之间换行、最后一行后面不带。选区正好停在
  表的开头、结尾时这张表没有字。两头都在同一张表、一格里选一段、列表、代码块、图不变（`reader_copy` 调 `text_between` 的两头都在
  同一块里，走不到这里）。

- **0007 `host-view-selection`**（`src/layout/selection.odin`）：选区盖过嵌入槽（地址 `uterm-slot:…` 的图，宿主在那里摆自己的视图，
  `MarkdownDocumentSlot`）时不铺选中的底色。槽里是卡片，Mac 上视图在画布上面，底色从圆角和上下的缝里露出一圈；iOS 上视图在画布
  下面，整张卡片蒙上一层。2026-12-20 用户报（选中控制台的计划卡片，四周一圈蓝；连点三下、在卡片里拖一下都会选中）。只认整行就是那张图的（槽都单独成一段）；
  真的图片照旧有底色，拷贝不变（槽的替代文字是空的，本来就拷不出字）。

`build.sh` 其余原样用：它本来就按环境变量 `ARCHS`、`MACOSX_DEPLOYMENT_TARGET` 编，输出目录由参数给；单架构时它出的是只含一个架构的
胖文件，`build-mdcore.sh` 拆回普通静态库。

以后要改核心照这个格式加下一个编号，`mdcore_version` 跟着改，`source_sha256` 重算，重出 zip。

## 升级步骤

1. 改 `MDCORE.lock` 的 `upstream_commit`，把上游检出到那个提交，跑 `scripts/sync-markdown-core.sh <检出目录>`。
2. 同步脚本已重放 `patches/`；有放不上的照上游的改动手改、重新生成那个 `.patch`。`include/mdcore.h` 变了的话看一遍调用方（`Packages/MarkdownCore`、会话记录的宿主视图）。
3. 改 `mdcore_version`；`source_sha256` 填 `scripts/fetch-mdcore.sh --source-hash` 的输出；公式库换了就改 `ratex_lib_sha256`；
   用了别的 Odin 就改 `odin_version`。
4. 出 zip：`make mdcore-build MDCORE_BUILD_ARGS='--pack <目录> --no-install'`，把打印的 `mdcore_sha256` 写进清单、zip 名和清单的
   `mdcore_zip` 一致；维护者把 zip 放进 `UTERM_MDCORE_ARTIFACTS` 的目录（新日期的目录就同时改 `internal/config.mk`）。
5. `make mdcore`、`bash scripts/fetch-mdcore.test.sh`、`MarkdownCoreSmokeTests`；动过排版的话看画廊的会话记录。

## 合规

- markdown-preview（含 markdown-core）：MIT，`LICENSE`。
- md4c：MIT，`pkg/md4c/LICENSE.md`（`build.sh` 把它的公开符号改了名，`mdcore_md_parse` 等，不和别的副本撞）。
- 图表库（`pkg/diagram`，Mermaid 渲染器 obsidianmd/pele 的 Odin 移植）：MIT，`pkg/diagram/LICENSE`。
- 代码高亮（`extensions/syntax`，highlight.js 的移植）：BSD-3-Clause，`extensions/syntax/LICENSE`。
- RaTeX（公式排版）：MIT，`pkg/ratex/licenses/RaTeX-LICENSE.txt`；KaTeX 字体：SIL OFL 1.1，
  `pkg/ratex/licenses/KaTeX-fonts-NOTICE.txt`、`SIL-OFL-1.1.txt`。字体编进了核心的二进制（`src/formula` 的 `#load`）。
- 都列在仓库根目录的 `THIRD_PARTY_NOTICES.md`。上面七份原文随 App 带着：`uTerm` target 的构建阶段「Copy Markdown Core Licenses」
  拷到 `uTerm.app/Contents/Resources/Licenses/markdown-core/`（MIT 要求每份拷贝带许可声明，OFL 要求字体的每份拷贝带版权声明和许可原文）。
  加减组件时同步改那段脚本。
- 不含密码学。
