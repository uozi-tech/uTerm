import Foundation

/// 返回当前仓库根目录，兼容 Xcode 27 CAS Prefix Mapping（`#filePath` 会被改写为 `/^src/...` 或 `/^wt/...`）
/// 与 `make test-dock` 跨机执行（算力 Mac 上的源码路径不同于编译机）。
///
/// 优先级：
/// 1. 环境变量 `UTERM_REPO_ROOT`（由 `Makefile` / `scripts/test-*.sh` / `utermctl` 经 `TEST_RUNNER_UTERM_REPO_ROOT` 传入）；
/// 2. 回退到 `#filePath` 相对定位（仅限未启用 Prefix Mapping 的 IDE 直接运行）。
///    若 `#filePath` 已被映射为 `/^...` 而环境变量缺失，立刻 `fatalError` 失败，避免静默误报。
func testRepoRoot() -> URL {
    if let env = ProcessInfo.processInfo.environment["UTERM_REPO_ROOT"], !env.isEmpty {
        return URL(fileURLWithPath: env, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
    }
    let compiled = #filePath
    if compiled.hasPrefix("/^") {
        fatalError("编译启用了 Prefix Mapping（#filePath=\(compiled)），运行测试必须设置 TEST_RUNNER_UTERM_REPO_ROOT")
    }
    return URL(fileURLWithPath: compiled)
        .deletingLastPathComponent()   // uTermTestSupport
        .deletingLastPathComponent()   // repo root
        .standardizedFileURL
        .resolvingSymlinksInPath()
}
