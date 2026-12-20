import Foundation
import XCTest

/// 生产源码 lint：`App` 结构体里带声明处初值的 `@State` 属性，禁止在 `init()` 中直接读取。
///
/// ## 为什么
///
/// SwiftUI 对 `@Observable` 类型的 `@State private var x = Foo()` 存的是 `@autoclosure` 闭包。
/// 视图树尚未安装 `@State` 存储时（即 `App.init()` 期间），每次读 `x` 都会重新求值闭包、新建一个独立实例；
/// 等 `Scene` 挂载 `.environment(x)` 时又会再建一份。2026-12-20 实测 `uTermApp.remoteMacs` 因此在 CLI
/// （`ControlMacSessions`）与主界面（`WelcomeView` / 系统监控）之间裂成两份，导致两条连接互抢唯一一路雷电 RDMA。
///
/// 凡是 `init()` 内要引用或配置的 `@State` 服务，必须在声明处省略初值，在 `init()` 里用局部 `let` 构造一次，
/// 再以 `_prop = State(initialValue: prop)` 写入。
final class AppStateInitLintTests: XCTestCase {

    func testNoInlineInitializedStateReadInsideAppInit() throws {
        let appFiles = try Self.appStructFiles()
        XCTAssertGreaterThanOrEqual(appFiles.count, 2, "夹具失效：应当至少扫到 macOS 与 iOS 两个 App 入口文件")

        let rootPath = DefaultsKeyLintTests.repoRoot.path + "/"
        var offenders: [String] = []
        for file in appFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let relative = file.path.replacingOccurrences(of: rootPath, with: "")
            offenders.append(contentsOf: Self.findOffenders(in: source, relativePath: relative))
        }

        XCTAssertTrue(offenders.isEmpty, """
            App.init() 中直接读取了带声明处初值的 @State 属性（\(offenders.count) 处）：
            \(offenders.joined(separator: "\n"))
            请去掉该 @State 属性声明处的 `= …`，改为在 init() 内用局部 let 构造唯一实例，再用 `_prop = State(initialValue: prop)` 注入。
            """)
    }

    /// 夹具自检：确认扫描器既能认出两个 App 入口，也能抓出故意构造的违规写法。
    func testScannerCatchesSyntheticViolation() throws {
        let appPaths = try Self.appStructFiles().map(\.path)
        XCTAssertTrue(appPaths.contains { $0.hasSuffix("/uTerm/App/uTermApp.swift") })
        XCTAssertTrue(appPaths.contains { $0.hasSuffix("/uTermMobile/App/MobileApp.swift") })

        let badSample = """
            struct FakeApp: App {
                @State private var remoteMacs = RemoteMacDirectory()
                @State private var okService: OkService

                init() {
                    let okService = OkService()
                    _okService = State(initialValue: okService)
                    use(remoteMacs)
                    remoteMacs.onForget = {}
                }
            }
            """
        let caught = Self.findOffenders(in: badSample, relativePath: "FakeApp.swift")
        XCTAssertEqual(caught.count, 2, "扫描器应当抓出 2 处 init 内对带初值 @State 的读取：\(caught)")
    }

    // MARK: - 扫描实现

    private static func appStructFiles() throws -> [URL] {
        var result: [URL] = []
        for file in try DefaultsKeyLintTests.productionSwiftFiles() {
            let source = try String(contentsOf: file, encoding: .utf8)
            if source.contains(/\bstruct\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*App\b/) {
                result.append(file)
            }
        }
        return result
    }

    private static func findOffenders(in source: String, relativePath: String) -> [String] {
        let lines = source.components(separatedBy: "\n")
        // 找出结构体声明处带 `=` 初值的 `@State` 属性名。
        var inlineStateProps: Set<String> = []
        for line in lines {
            let code = stripLineComment(line)
            if let match = code.firstMatch(of: /@State\b[^=\n]*\bvar\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::[^=\n]+)?=/) {
                inlineStateProps.insert(String(match.1))
            }
        }
        guard !inlineStateProps.isEmpty else { return [] }

        // 定位 `init(` 方法体并扫描其中的裸标识符引用（排除 `_prop`、`let prop =` 及成员访问 `.prop`）。
        var offenders: [String] = []
        var index = 0
        while index < lines.count {
            let code = stripLineComment(lines[index])
            guard code.contains(/\binit\s*\(/) else {
                index += 1
                continue
            }
            var depth = 0
            var sawOpenBrace = false
            var shadowed: Set<String> = []
            while index < lines.count {
                let current = stripLineComment(lines[index])
                if sawOpenBrace {
                    if let decl = current.firstMatch(of: /\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\b/) {
                        shadowed.insert(String(decl.1))
                    }
                    for prop in inlineStateProps where !shadowed.contains(prop) {
                        if referencesProperty(prop, in: current) {
                            offenders.append("\(relativePath):\(index + 1) reads inline-initialized @State '\(prop)' inside init()")
                        }
                    }
                }
                for ch in current {
                    if ch == "{" {
                        depth += 1
                        sawOpenBrace = true
                    } else if ch == "}" {
                        depth -= 1
                    }
                }
                index += 1
                if sawOpenBrace && depth <= 0 { break }
            }
        }
        return offenders
    }

    private static func stripLineComment(_ line: String) -> String {
        guard let range = line.range(of: "//") else { return line }
        return String(line[..<range.lowerBound])
    }

    private static func referencesProperty(_ name: String, in code: String) -> Bool {
        let pattern = "(?<![A-Za-z0-9_.])" + NSRegularExpression.escapedPattern(for: name) + "(?![A-Za-z0-9_])"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return false
        }
        // 去掉字符串字面量，免得日志或标识符文案误报。
        let withoutStrings = code.replacing(/"[^"\\]*(?:\\.[^"\\]*)*"/, with: "\"\"")
        let range = NSRange(withoutStrings.startIndex..<withoutStrings.endIndex, in: withoutStrings)
        return regex.firstMatch(in: withoutStrings, range: range) != nil
    }
}
