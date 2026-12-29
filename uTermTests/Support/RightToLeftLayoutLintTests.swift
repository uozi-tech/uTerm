import Foundation
import XCTest

/// 全仓源码 lint：从右到左（RTL）界面语言下会指反的方向图标。
///
/// `chevron.right` / `chevron.left` / `arrow.right` / `arrow.left` 是**物理方向**的 SF Symbol，
/// RTL 下不镜像：「下一级」的箭头还朝右、后退键还朝左，和镜像过的布局正好反着。
/// 要用会随界面方向翻转的 `chevron.forward` / `chevron.backward` / `arrow.forward` / `arrow.backward`。
/// 展开箭头配 `disclosureChevronRotation(_:)`（`chevron.forward` + 转 90°，RTL 下也朝下）。
///
/// 2026-11-29 用 RTL 伪语言跑界面画廊时，SFTP 路径栏、各处展开箭头、iOS 返回键都指反了，
/// 改完由这条钉住。确实要物理方向的（例如表示「屏幕右边」的图示）加进 `allowed` 并写清原因。
///
/// 纯文本扫描，不建窗、不 import uTerm。源码枚举复用 `GestureChainLintTests.swiftFiles()`
///（`uTerm/` + `uTermMobile/`）。
final class RightToLeftLayoutLintTests: XCTestCase {

    /// 允许物理方向的文件名（不是路径）。
    /// - `RemoteScreenBridgeSection.swift`：箭头指的是另一台 Mac 的屏幕摆在桌上的哪一侧，和界面方向无关。
    /// - `RemoteDesktopScreen.swift`：快捷面板里「左边 / 右边的桌面」，说的是那台 Mac 上桌面的排列。
    private static let allowed: Set<String> = ["RemoteScreenBridgeSection.swift", "RemoteDesktopScreen.swift"]

    /// 只认**整个名字**就是这四个的字面量：`arrow.left.arrow.right`、`arrow.right.to.line`、
    /// `chevron.left.forwardslash.chevron.right` 这类组合图标本身不表示前进后退，不拦。
    private static let pattern = try! NSRegularExpression(pattern: #""(chevron|arrow)\.(left|right)""#)

    func testNoPhysicalDirectionSymbols() throws {
        var offenders: [String] = []
        for file in try GestureChainLintTests.swiftFiles() where !Self.allowed.contains(file.lastPathComponent) {
            let source = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in source.components(separatedBy: "\n").enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                let range = NSRange(line.startIndex..., in: line)
                if Self.pattern.firstMatch(in: line, range: range) != nil {
                    offenders.append("\(file.lastPathComponent):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty, """
            物理方向的 SF Symbol 在从右到左的界面语言下不镜像（\(offenders.count) 处）：
            \(offenders.joined(separator: "\n"))
            换成 chevron.forward / chevron.backward / arrow.forward / arrow.backward；
            展开箭头用 chevron.forward 配 disclosureChevronRotation(_:)。
            """)
    }

    /// 自证：模式认得出单独的物理方向名字，放过组合图标与随方向翻转的名字。
    func testPatternMatchesOnlyBarePhysicalNames() {
        func hits(_ s: String) -> Bool {
            Self.pattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }
        XCTAssertTrue(hits(#"Image(systemName: "chevron.right")"#))
        XCTAssertTrue(hits(#"navArrow("chevron.left", enabled: true)"#))
        XCTAssertTrue(hits(#"x ? "arrow.right" : "doc""#))
        XCTAssertFalse(hits(#"Image(systemName: "chevron.forward")"#))
        XCTAssertFalse(hits(#"Image(systemName: "arrow.left.arrow.right")"#))
        XCTAssertFalse(hits(#"Label("关闭", systemImage: "arrow.right.to.line")"#))
        XCTAssertFalse(hits(#"return "chevron.left.forwardslash.chevron.right""#))
    }
}
