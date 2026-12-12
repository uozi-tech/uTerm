# 编 Markdown 核心（MDCore.xcframework）

平时不用手动编：`make mdcore` 有现成的 zip 就取，没有就自动现编。这里写现编做了什么、要什么，以及出 zip 的命令。

## 要准备的

| 东西 | 版本 | 说明 |
|---|---|---|
| Odin | `dev-2026-12:709b1cf51`（Homebrew 的 `odin` 2026-12，`brew install odin`） | 清单的 `odin_version`；版本不同只提示、照编 |
| Xcode | 当前发版用的那一版 | `clang`（编 md4c）、`metal`（编着色器，嵌进核心）、`lipo`、`libtool`、`xcodebuild -create-xcframework` |
| Rust | 不要 | 公式库是上游预编的（`pkg/ratex/lib/libmdcore_math.a`）；换公式库才要，见 `pkg/ratex/README.md` |

不联网。

## 现编：`make mdcore-build`（`scripts/build-mdcore.sh`）

1. 核对 `pkg/ratex/lib/libmdcore_math.a` 的 sha256 等于清单的 `ratex_lib_sha256`。
2. 跑上游的 `build.sh <build/mdcore-build/lib>`，环境变量 `ARCHS=arm64`、`MACOSX_DEPLOYMENT_TARGET=26.0`（清单的 `archs`、
   `macos_deployment_target`）。它把源码拷进工作目录、编着色器（`quad.metallib`，`#load` 进核心）、`odin build -build-mode:static
   -o:speed -target:darwin_arm64`、编 md4c（公开符号改名成 `mdcore_*`）、从公式库 `lipo -thin` 出 arm64，`libtool` 合成
   `libmdcore.a`。M5 Pro 上约 50 秒。
3. 单架构时把 `build.sh` 出的胖文件拆回普通静态库（`lipo -thin`）。
4. 核对 `mdcore.h` 里声明的每个 `mdcore_*` 在库里都有定义。
5. 头文件和 `module.modulemap` 放进 `Headers/MDCore/`，`xcodebuild -create-xcframework` 出 `MDCore.xcframework`，装进
   `Packages/MarkdownCore/BinaryTarget/`，stamp 记 `local-build <mdcore_version> <源码摘要>`。

产物：`libmdcore.a` 约 14 MB（arm64，没 strip；主程序链接时按用到的部分取）。

## 出 zip（换清单用）

```sh
make mdcore-build MDCORE_BUILD_ARGS='--pack ~/Workspace/uozi/uTerm-mdcore-artifacts/<日期> --no-install'
```

打印 `mdcore_sha256=…` 和 `source_sha256=…`，写进 `MDCORE.lock`。zip 不是逐字节可复现的（压缩包里有时间），每出一次 sha256 都不同，
清单记的是维护者目录里那一份。

最近一次：2026-12-12，上游 `137c73c7`，Odin `dev-2026-12:709b1cf51`，zip 5.6 MB。
