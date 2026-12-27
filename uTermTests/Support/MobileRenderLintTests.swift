import Foundation
import XCTest

/// `uTermMobile/` 的渲染形态纯文本 lint。
///
/// 跑在 macOS 的 `uTermTests` 里，不建窗、不依赖模拟器启动，几百毫秒内守住几类渲染反模式
/// （整表 fetch、单击+长按同链、行体现建 formatter），防止修过的问题悄悄再长出来。
///
/// 其余仅供人工盘点的宽口径报告（非 lazy 栈、无界 `@Query`）需设 `UTERM_LINT_REPORTS=1` 才执行。
final class MobileRenderLintTests: XCTestCase {

    // MARK: - 判红：整表 fetch 不许进渲染路径

    /// `uTermMobile/` 里的 `context.fetch(FetchDescriptor<…>())` 只允许用来
    /// **求下一个 `sortOrder`**（写入路径，一次性）。
    ///
    /// 这一轮修掉的 `KeysScreen.usedCount` 就是反例：它在 `MInsetRow` 的
    /// 行体里调 `context.fetch(FetchDescriptor<ServerProfile>())` ——
    /// **每渲染一行就把整张主机表取出来物化一遍**再 filter。
    /// 渲染路径要取数请用 `@Query`（有订阅）或 `context.fetchCount`（不物化）。
    ///
    /// 按编号只取一行的（谓词 `$0.id ==`）不是整表，也放行。
    ///
    /// 判据是「同一行里必须跟着 `.map(\.sortOrder).max()`」：这是那个写入路径
    /// 惯用法的指纹，别的用法一概亮红，要放行就得来改这条注释。
    func testNoWholeTableFetchOutsideSortOrderSeeding() throws {
        var offenders: [String] = []
        for file in try GestureChainLintTests.mobileFiles() {
            let source = try String(contentsOf: file, encoding: .utf8)
            for (i, line) in source.components(separatedBy: "\n").enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.contains("context.fetch("), !trimmed.hasPrefix("//"),
                      !trimmed.hasPrefix("///") else { continue }
                guard !line.contains("sortOrder"), !line.contains("#Predicate { $0.id ==") else { continue }
                offenders.append("\(Self.relative(file)):\(i + 1)  \(trimmed)")
            }
        }
        for o in offenders { print("[mobile-lint] 整表 fetch：\(o)") }
        XCTAssertTrue(offenders.isEmpty, """
            `uTermMobile/` 里有渲染路径上的整表 fetch（\(offenders.count) 处）：
            \(offenders.joined(separator: "\n"))
            行体里 `context.fetch(FetchDescriptor<T>())` 会把整张表取出来**物化成模型对象**，
            而且是每行一次。要订阅用 `@Query`，只要个数用 `context.fetchCount`，
            要按行取派生量就在 body 里建一次字典往下传。
            """)
    }

    // MARK: - 闸门：单击 + 长按同链（白名单棘轮）

    /// 已有显式防重入时间戳守卫的已知文件；禁止任何新文件再挂「单击 + 长按同链」。
    private static let allowedTapAndLongPressFiles: Set<String> = [
        "uTermMobile/Screens/SFTP/FilesSessionBody.swift",
    ]

    /// SwiftUI 里 `.onTapGesture` 与 `.onLongPressGesture` 同链时，
    /// 「长按满时长触发一次、抬手时**再**派发一次 tap」是有可能的 ——
    /// 真发生了就是「长按一个目录：动作面板弹出来的同时目录也被打开了」。
    func testNoTapAndLongPressOnTheSameChain() throws {
        var offenders: [String] = []
        for file in try GestureChainLintTests.mobileFiles() {
            let rel = Self.relative(file)
            let source = try String(contentsOf: file, encoding: .utf8)
            for chain in GestureChainLintTests.modifierChains(in: source) {
                let compact = chain.text.replacingOccurrences(of: " ", with: "")
                guard compact.contains(".onLongPressGesture"),
                      GestureChainLintTests.hasSingleTap(chain.text) else { continue }
                if !Self.allowedTapAndLongPressFiles.contains(rel) {
                    offenders.append("\(rel):\(chain.line)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty, """
            `uTermMobile/` 新增了「单击 + 长按同链」（\(offenders.count) 处）：
            \(offenders.joined(separator: "\n"))
            请拆分手势或改用 `Button` + `.contextMenu`；若确需共存并已加时间戳守卫，请登记白名单。
            """)
    }

    // MARK: - 闸门：行体现建 formatter（白名单棘轮）

    /// 已有历史遗留文件；禁止任何新文件在视图里现建 `DateFormatter()` / `ByteCountFormatter`。
    private static let allowedInlineFormatterFiles: Set<String> = [
        "uTermMobile/Screens/Workspace/MobileConsoleAttachments.swift",
    ]

    /// `DateFormatter()` / `RelativeDateTimeFormatter()` /
    /// `ByteCountFormatter.string(fromByteCount:` 都是几十微秒级的构造开销，
    /// 摊到逐行调用就是掉帧。数字 / 时间统一走 `UFormat`（uAppKit）与
    /// `UTermFormat`（`uTerm/Shared/Formatting`），两者都是纯函数、不建 formatter。
    func testNoFormattersBuiltInline() throws {
        let needles = ["DateFormatter()", "RelativeDateTimeFormatter()",
                       "ByteCountFormatter()", "ByteCountFormatter.string("]
        var offenders: [String] = []
        for file in try GestureChainLintTests.mobileFiles() {
            let rel = Self.relative(file)
            let source = try String(contentsOf: file, encoding: .utf8)
            for (i, line) in source.components(separatedBy: "\n").enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), needles.contains(where: { trimmed.contains($0) })
                else { continue }
                if !Self.allowedInlineFormatterFiles.contains(rel) {
                    offenders.append("\(rel):\(i + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty, """
            `uTermMobile/` 新增了视图内现建 formatter（\(offenders.count) 处）：
            \(offenders.joined(separator: "\n"))
            请改用 `UFormat` / `UTermFormat` 纯函数格式化，避免滚动掉帧。
            """)
    }

    // MARK: - 按需盘点报告（UTERM_LINT_REPORTS=1）

    /// 非 lazy 容器 + 每行一个 Button 盘点报告（需设 `UTERM_LINT_REPORTS=1`）。
    func testReportNonLazyStackWithButtonRows() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UTERM_LINT_REPORTS"] == "1",
                          "盘点报告默认跳过；设置 TEST_RUNNER_UTERM_LINT_REPORTS=1 可输出清单")
        var hits: [String] = []
        for file in try GestureChainLintTests.mobileFiles() {
            let source = try String(contentsOf: file, encoding: .utf8)
            let lines = source.components(separatedBy: "\n")
            for (i, line) in lines.enumerated() {
                guard line.contains("VStack("), !line.contains("LazyVStack") else { continue }
                let window = lines[i..<min(i + 40, lines.count)].joined(separator: "\n")
                guard window.contains("ForEach("),
                      window.contains("Button") || window.contains("NavigationLink") else { continue }
                hits.append("\(Self.relative(file)):\(i + 1)  "
                    + line.trimmingCharacters(in: .whitespaces))
            }
        }
        print("[mobile-lint] 非 lazy VStack + ForEach 行体带 Button：\(hits.count) 处（仅提示）")
        for h in hits { print("[mobile-lint]   - \(h)") }
    }

    /// 无界 `@Query` 盘点报告（需设 `UTERM_LINT_REPORTS=1`）。
    func testReportUnboundedQueries() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UTERM_LINT_REPORTS"] == "1",
                          "盘点报告默认跳过；设置 TEST_RUNNER_UTERM_LINT_REPORTS=1 可输出清单")
        var hits: [String] = []
        for file in try GestureChainLintTests.mobileFiles() {
            let source = try String(contentsOf: file, encoding: .utf8)
            for (i, line) in source.components(separatedBy: "\n").enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), trimmed.contains("@Query"),
                      !trimmed.contains("fetchLimit"), !trimmed.contains("Queries.")
                else { continue }
                hits.append("\(Self.relative(file)):\(i + 1)  \(trimmed)")
            }
        }
        print("[mobile-lint] @Query 无 fetchLimit：\(hits.count) 处（仅提示）")
        for h in hits { print("[mobile-lint]   - \(h)") }
    }

    // MARK: - 工具

    private static func relative(_ url: URL) -> String {
        guard let r = url.path.range(of: "/uTermMobile/") else { return url.path }
        return String(url.path[r.lowerBound...].dropFirst())
    }
}
