// swift-tools-version: 6.2

import PackageDescription

/// Markdown 核心（markdown-core，上游 pluk-inc/markdown-preview 的 `markdown-core/`，源码在 `vendor/markdown-core`）：
/// md4c 解析 + CoreText 排版 + Metal 画字的 C 接口（模块 `MDCore`，头文件 `mdcore.h`）。会话记录用它整份画成一个 Metal 文档。
///
/// - 二进制 `BinaryTarget/MDCore.xcframework` 不进版本库：`make mdcore` 按 `vendor/markdown-core/MDCORE.lock` 取 zip 或用 Odin
///   现编（`scripts/fetch-mdcore.sh` / `scripts/build-mdcore.sh`）。路径不存在 = 还没跑过 `make mdcore`。
/// - macOS arm64、iOS arm64（真机、模拟器）三个 slice，给两个 App（`uTerm`、`uTermMobile`）用；iOS 版没有公式排版
///   （`scripts/mdcore/math_stub.c`，公式画成源码）。别的 target 不要声明它：
///   它是静态库，同一份进两个镜像就是两份。测试 target 也不声明（同 USSHStack 的说明：测试 bundle 声明包依赖，Xcode 会改成
///   动态链接、漏掉链接任务），用宿主 App 里的那份。
/// - `MarkdownCore` 这个 Swift target 只转出 `MDCore`、带上它要的系统框架；C 接口的说明见 `mdcore.h`。
let package = Package(
    name: "MarkdownCore",
    platforms: [
        .macOS("15.0"),
        .iOS("18.0"),
    ],
    products: [
        .library(name: "MarkdownCore", targets: ["MarkdownCore"]),
    ],
    targets: [
        .target(
            name: "MarkdownCore",
            dependencies: ["MDCore"],
            linkerSettings: [
                // 画字（CAMetalLayer、Metal）、排版（CoreText / CoreGraphics），核心经 Objective-C 运行时调这些框架。
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Foundation"),
                .linkedLibrary("objc"),
            ]
        ),
        .binaryTarget(name: "MDCore", path: "BinaryTarget/MDCore.xcframework"),
    ],
    swiftLanguageModes: [.v6]
)
