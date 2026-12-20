import Foundation

/// 返回当前仓库根目录，兼容 Xcode 27 CAS Prefix Mapping（`#filePath` 会被改写为 `/^src/...` 或 `/^wt/...`）。
///
/// 优先级：
/// 1. 环境变量 `UTERM_REPO_ROOT`（由 `Makefile` / `scripts/test-*.sh` / `utermctl` 经 `TEST_RUNNER_UTERM_REPO_ROOT` 传入）；
/// 2. 编译期 `#filePath` 向上三级（Xcode IDE 内 ⌘U 直接跑单测时走这里）。
func testRepoRoot() -> URL {
    if let raw = ProcessInfo.processInfo.environment["UTERM_REPO_ROOT"], !raw.isEmpty {
        return URL(fileURLWithPath: raw, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
    }
    let compiled = #filePath
    #if targetEnvironment(simulator)
    if compiled.hasPrefix("/^") {
        fatalError("编译启用了 Prefix Mapping（#filePath=\(compiled)），在模拟器运行测试必须设置 TEST_RUNNER_UTERM_REPO_ROOT")
    }
    #endif
    return URL(fileURLWithPath: compiled)
        .deletingLastPathComponent()   // Support
        .deletingLastPathComponent()   // uTermMobileTests
        .deletingLastPathComponent()   // repo root
        .standardizedFileURL
        .resolvingSymlinksInPath()
}
