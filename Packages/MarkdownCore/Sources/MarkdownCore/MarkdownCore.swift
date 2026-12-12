// Markdown 核心的 C 接口（`mdcore.h`）：`import MarkdownCore` 就能调 `mdcore_*`。见 Package.swift 的说明。
@_exported import MDCore
import QuartzCore

public enum MarkdownCoreRuntime {
    /// 这台机器上能建渲染器（有 Metal 设备）：建一个、马上销毁。
    ///
    /// 也是主程序里第一处引用核心的代码：没有它，Debug 构建的 `uTerm.debug.dylib` 里没有 `mdcore_*`（静态库里没人引用的
    /// 目标文件不会链进来），测试 bundle 链不上（`MarkdownCoreSmokeTests`）。会话记录用上核心之后它就不是唯一的了。
    public static func canCreateRenderer() -> Bool {
        let layer = CAMetalLayer()
        guard let ctx = mdcore_create(Unmanaged.passUnretained(layer).toOpaque()) else { return false }
        mdcore_destroy(ctx)
        return true
    }
}
