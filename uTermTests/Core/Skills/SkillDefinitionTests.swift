import Foundation
import XCTest
@testable import uTerm

/// 技能的真值源是仓库文件（`skills/<slug>/` 下的 `SKILL.md` 与 `references/*.md`、`scripts/utermctl`），构建期的
/// 「Copy utermctl CLI and Skills」阶段把它们拷进 `uTerm.app/Contents/Resources/`，
/// 安装器只建指向包内的链接。
///
/// 这里守两件事：**包里的东西与仓库逐字节一致**（构建阶段没漏、没坏、没被误删），以及
/// 文档本身的几条不变量。`make check-skills` 只跑这一个文件加安装器那份。
final class SkillDefinitionTests: XCTestCase {
    /// 从本测试文件路径回推仓库根：`<repo>/uTermTests/Core/Skills/SkillDefinitionTests.swift`。
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func repositoryFileData(_ relativePath: String) throws -> Data {
        let url = repositoryRoot.appending(path: relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("仓库文件不可见（\(relativePath)），跳过同步校验")
        }
        return try Data(contentsOf: url)
    }

    private func skillDocument(_ definition: SkillDefinition) throws -> String {
        try XCTUnwrap(String(
            data: repositoryFileData("skills/\(definition.slug)/SKILL.md"), encoding: .utf8))
    }

    /// 测试宿主就是构建出来的 uTerm.app；不是 app 宿主时没有包可查。
    private func hostBundleURL() throws -> URL {
        let url = Bundle.main.bundleURL
        guard url.pathExtension == "app" else {
            throw XCTSkip("测试宿主不是 uTerm.app（\(url.path)），跳过包内资源校验")
        }
        return url
    }

    // MARK: - 包内资源 ↔ 仓库文件

    /// catalog 与仓库 `skills/` 下的目录一一对应。构建阶段按目录拷，catalog 按 slug 链，
    /// 两边对不上就会出现「包里有、装不上」或「装上了、链接悬空」。
    func testCatalogMatchesRepositorySkillsDirectory() throws {
        let directory = repositoryRoot.appending(path: "skills", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            throw XCTSkip("仓库 skills/ 不可见，跳过")
        }
        let slugs = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey]
        )
        .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        .map(\.lastPathComponent)
        XCTAssertEqual(slugs.sorted(), SkillDefinition.catalog.map(\.slug).sorted())
    }

    /// 技能目录下全部文档（相对路径）。
    private func repositoryDocuments(_ definition: SkillDefinition) throws -> [String] {
        let directory = repositoryRoot.appending(path: "skills/\(definition.slug)", directoryHint: .isDirectory)
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: nil) else { return [] }
        let prefix = directory.standardizedFileURL.path + "/"
        return enumerator.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "md" }
            .map { String($0.standardizedFileURL.path.dropFirst(prefix.count)) }
            .sorted()
    }

    /// 包内每份文档（`SKILL.md` 与 `references/*.md`）与仓库文件逐字节相同 —— 链接装到
    /// 用户机器上读到的就是它。构建阶段按目录递归拷，漏拷 references 时这里会红。
    func testBundledSkillsAreByteIdenticalToRepositoryFiles() throws {
        let bundle = try hostBundleURL()
        for definition in SkillDefinition.catalog {
            let installer = SkillInstaller(definition: definition, bundleURL: bundle)
            let documents = try repositoryDocuments(definition)
            XCTAssertTrue(documents.contains("SKILL.md"))
            for document in documents {
                XCTAssertEqual(
                    try Data(contentsOf: installer.sourceDirectoryURL.appending(path: document)),
                    try repositoryFileData("skills/\(definition.slug)/\(document)"),
                    "包内 \(definition.slug)/\(document) 与仓库文件不逐字节相同"
                )
            }
        }
    }

    /// 并掉的旧技能不能再出现在包里 —— 构建阶段要把增量构建残留的旧目录删掉。
    func testRetiredSkillsAreGoneFromTheBundle() throws {
        let skills = SkillInstaller.skillsDirectoryURL(inBundle: try hostBundleURL())
        for slug in SkillDefinition.retiredSlugs {
            XCTAssertNil(SkillInstaller.fileType(at: skills.appending(path: slug)), "包里还残留 \(slug)")
        }
    }

    /// 技能里的 `bin/utermctl` 与 `~/.local/bin` 链过去的 `Resources/utermctl` 都与仓库
    /// 脚本逐字节相同、都带可执行位（包内文件随 app 签名，没有 quarantine，可以直接 exec）。
    func testBundledClientsMatchRepositoryFileAndAreExecutable() throws {
        let bundle = try hostBundleURL()
        let expected = try repositoryFileData("scripts/utermctl")
        let clients = [
            SkillInstaller(definition: .uTerm, bundleURL: bundle)
                .sourceDirectoryURL.appending(path: "bin/utermctl"),
            BinLinkInstaller(bundleURL: bundle).sourceURL,
        ]
        for client in clients {
            XCTAssertEqual(try Data(contentsOf: client), expected, "\(client.path) 与 scripts/utermctl 不一致")
            XCTAssertTrue(
                FileManager.default.isExecutableFile(atPath: client.path), "\(client.path) 要带可执行位")
        }
    }

    // MARK: - 文档不变量

    /// 客户端是包内脚本（随 app 签名，可以直接执行），所以定位那一节
    /// **`[ -x ]` 优先**、`[ -r ]` 只作兜底。
    func testRunSkillPrefersExecutingTheClientDirectly() throws {
        let doc = try skillDocument(.uTerm)
        XCTAssertTrue(doc.contains("[ -x \"$p\" ]"), "定位要先认可执行的那份")
        XCTAssertTrue(doc.contains("[ -r \"$p\" ]"), "不可执行时还要留个可读兜底")
        XCTAssertLessThan(
            doc.range(of: "[ -x \"$p\" ]")?.lowerBound ?? doc.endIndex,
            doc.range(of: "[ -r \"$p\" ]")?.lowerBound ?? doc.startIndex,
            "顺序反了：-x 必须在 -r 前面"
        )
    }

    /// 1.12.x 装下的链接指向 app 自己写出的文件（带 `com.apple.quarantine`，
    /// 见 `SkillInstallerTests.testAppWrittenFileIsQuarantinedAndCannotBeExecuted`）。
    /// 那批用户升级前撞上的症状必须还写在文档里，附带两条出路。
    func testRunSkillStillDocumentsTheLegacyQuarantineEscape() throws {
        let doc = try skillDocument(.uTerm)
        XCTAssertTrue(doc.contains("operation not permitted"),
                      "要写出症状，模型撞上时才认得出来")
        XCTAssertTrue(doc.contains("xattr -d com.apple.quarantine"),
                      "出路一：模型跑在非沙盒进程里，摘得掉")
        XCTAssertTrue(doc.contains("python3 \"$UTERMCTL\""),
                      "出路二：脚本可读，用解释器跑")
    }

    /// 技能里带的协议全文是 `docs/` 那份的副本：装到用户机器上的技能目录读不到仓库的 `docs/`。
    /// 改协议文档时两份一起改（`cp docs/provider-protocol-v1.md skills/uterm-provider/references/protocol.md`）。
    func testProviderSkillCarriesTheProtocolDocumentVerbatim() throws {
        XCTAssertEqual(
            try repositoryFileData("skills/uterm-provider/references/protocol.md"),
            try repositoryFileData("docs/provider-protocol-v1.md"),
            "技能里的协议副本落后于 docs/provider-protocol-v1.md"
        )
    }

    func testSlugsAreUnique() {
        let slugs = SkillDefinition.catalog.map(\.slug)
        XCTAssertEqual(Set(slugs).count, slugs.count)
        XCTAssertTrue(Set(slugs).isDisjoint(with: SkillDefinition.retiredSlugs), "并掉的旧 slug 不能复用")
    }

    func testFrontmatterIsWellFormed() throws {
        for definition in SkillDefinition.catalog {
            let doc = try skillDocument(definition)
            XCTAssertTrue(doc.hasPrefix("---\n"), "\(definition.slug) 缺少 frontmatter 开头")
            XCTAssertTrue(
                doc.contains("name: \(definition.slug)"),
                "\(definition.slug) 的 frontmatter name 与 slug 不符"
            )
            // frontmatter 的 description 是模型决定「要不要用这份技能」的唯一依据，
            // 空的等于这份技能永远不会被触发。
            let lines = doc.split(separator: "\n", omittingEmptySubsequences: false)
            guard let description = lines.first(where: { $0.hasPrefix("description: ") }) else {
                return XCTFail("\(definition.slug) 缺少 frontmatter description")
            }
            XCTAssertGreaterThan(description.count, 40, "\(definition.slug) 的 description 太短")
            XCTAssertEqual(lines.filter { $0 == "---" }.count, 2, "\(definition.slug) 的 frontmatter 没闭合")
            XCTAssertFalse(definition.displayName.isEmpty)
        }
    }

    /// 加一个 AI 工具（`SkillTarget` 新 case）时有两处编译器管不到，漏了只在真机上才露馅：
    /// - 沙盒 entitlements 的 home-relative 例外 —— 没有它 Release 版在 `~/.<tool>/` 下建不了链接；
    /// - `SKILL.md` 定位客户端的 `"$HOME"/.{…}` 循环 —— 没有它模型在该工具里找不到 utermctl
    ///   （除非用户恰好开了 `~/.local/bin` 链接）。
    func testEveryTargetIsCoveredByEntitlementsAndClientLookup() throws {
        let data = try repositoryFileData("uTerm/uTerm.entitlements")
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let allowed = try Set(XCTUnwrap(
            plist["com.apple.security.temporary-exception.files.home-relative-path.read-write"]
                as? [String]))

        let doc = try skillDocument(.uTerm)
        let prefix = "\"$HOME\"/.{"
        let suffix = "}/skills/uterm/bin/utermctl"
        let start = try XCTUnwrap(doc.range(of: prefix), "SKILL.md 里找不到定位客户端的目录循环")
        let end = try XCTUnwrap(doc.range(of: suffix, range: start.upperBound..<doc.endIndex))
        let lookup = Set(doc[start.upperBound..<end.lowerBound].split(separator: ",").map(String.init))

        for target in SkillTarget.allCases {
            let entitlementPath = "/\(target.dotDirectoryName)/"
            XCTAssertTrue(
                allowed.contains(entitlementPath),
                "uTerm.entitlements 缺 \(entitlementPath)，沙盒版装不进 \(target.displayName)"
            )
            // 从实际安装目录回推 `"$HOME"/.{…}/skills` 里的相对路径（如 claude、gemini/config）。
            let skillsParent = target.skillsDirectoryURL(homeDirectoryURL: URL(fileURLWithPath: "/"))
                .deletingLastPathComponent()
                .path
            let lookupEntry = skillsParent.hasPrefix("/.") ? String(skillsParent.dropFirst(2)) : skillsParent
            XCTAssertTrue(
                lookup.contains(lookupEntry),
                "SKILL.md 的定位循环缺 .\(lookupEntry)，\(target.displayName) 里找不到 utermctl"
            )
        }
    }

    /// `~/.local/bin/utermctl` 链接要能在**没有 `~/.local` 的账号**上建出来：`/.local/bin/`
    /// 只放行 bin 这棵子树，建 `~/.local` 本身还要一条字面路径 `/.local`（不带结尾斜杠 =
    /// 只管这一个路径，不放开 `~/.local/share` 等）。缺了它新账号上打开开关就报
    /// 「你没有将文件“bin”保存到文件夹“.local”中的权限」。
    func testEntitlementsAllowCreatingEveryAncestorOfLocalBin() throws {
        let data = try repositoryFileData("uTerm/uTerm.entitlements")
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let allowed = try XCTUnwrap(
            plist["com.apple.security.temporary-exception.files.home-relative-path.read-write"]
                as? [String])

        let home = URL(fileURLWithPath: "/sandbox-home", isDirectory: true)
        let binDirectory = BinLinkInstaller(
            homeDirectoryURL: home, bundleURL: URL(fileURLWithPath: "/Applications/uTerm.app")
        ).binDirectoryURL
        let components = Array(binDirectory.pathComponents.dropFirst(home.pathComponents.count))
        XCTAssertEqual(components, [".local", "bin"])

        // 带结尾斜杠的条目是子树（含目录自身），不带的只管那一个路径。
        func covers(_ relative: String) -> Bool {
            allowed.contains { entry in
                entry.hasSuffix("/") ? (relative + "/").hasPrefix(entry) : relative == entry
            }
        }
        for depth in 1...components.count {
            let relative = "/" + components.prefix(depth).joined(separator: "/")
            XCTAssertTrue(covers(relative), "uTerm.entitlements 没放行创建 ~\(relative)，没有它的账号上链接建不出来")
        }
        XCTAssertFalse(allowed.contains("/.local/"), "别把整个 ~/.local 放开，只要 /.local 这一个路径")
    }

    /// `SKILL.md` 引用的每份 reference 都在，每份 reference 也都被 `SKILL.md` 直接引用
    /// （只从 `SKILL.md` 链一层：模型顺着二级引用读文件时常只读开头）。
    func testReferencesAreLinkedOneLevelFromSkillDocument() throws {
        for definition in SkillDefinition.catalog {
            let doc = try skillDocument(definition)
            let documents = try repositoryDocuments(definition)
            let references = documents.filter { $0.hasPrefix("references/") }
            for reference in references {
                XCTAssertTrue(doc.contains("](\(reference))"), "SKILL.md 没有链到 \(reference)")
                let body = try XCTUnwrap(String(
                    data: repositoryFileData("skills/\(definition.slug)/\(reference)"), encoding: .utf8))
                XCTAssertFalse(body.contains("](references/"), "\(reference) 又链了别的 reference")
            }
            let linked = doc.ranges(of: "](references/").map { start in
                String(doc[start.upperBound...].prefix { $0 != ")" })
            }
            for name in linked {
                XCTAssertTrue(references.contains("references/\(name)"), "SKILL.md 链到了不存在的 references/\(name)")
            }
        }
    }

    /// 文档里出现的 `"$UTERMCTL" <子命令>` 必须是客户端真有的子命令，
    /// 否则模型会照着文档敲出 argparse 错误。
    func testDocumentedSubcommandsExistInTheClient() throws {
        let script = try XCTUnwrap(String(data: repositoryFileData("scripts/utermctl"), encoding: .utf8))
        let documented = [
            "ping", "hosts", "keys", "host-key", "trust", "run", "run-many",
            "quick-commands", "quick-run", "sftp", "forward", "terminals",
            "terminal", "disconnect", "relay", "provider", "macs", "mac",
            "workspace", "offload", "shard-test",
        ]
        for name in documented {
            XCTAssertTrue(
                script.contains("\"\(name)\""),
                "客户端里没有子命令 \(name)"
            )
        }
    }
}
