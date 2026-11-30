import XCTest
@testable import uTerm

/// 摘要库里几列的解法、`annotations/` 的标题。内容全是编的。
final class AntigravityConversationIndexTests: XCTestCase {
    func testWorkspaceURIs() {
        typealias I = AntigravityConversationInfo
        XCTAssertEqual(I.workspace(fromURIsJSON: #"["file:///home/user/projects/demo"]"#), "/home/user/projects/demo")
        XCTAssertEqual(I.workspace(fromURIsJSON: #"["file:///home/user/a%20b/c%E4%B8%AD"]"#), "/home/user/a b/c中")
        XCTAssertEqual(I.workspace(fromURIsJSON: #"["file:///a/one/","file:///a/two"]"#), "/a/one", "取第一个，去掉末尾的 /")
        XCTAssertEqual(I.workspace(fromURIsJSON: #"["vscode-remote://ssh/x","file:///a/two"]"#), "/a/two")
        XCTAssertNil(I.workspace(fromURIsJSON: ""))
        XCTAssertNil(I.workspace(fromURIsJSON: "[]"))
        XCTAssertNil(I.workspace(fromURIsJSON: "not json"))
        XCTAssertNil(I.path(fromFileURI: "file://otherhost/a"))
    }

    func testLastModifiedText() {
        let expected = try! Date("2026-11-20T02:00:00.5Z", strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        XCTAssertEqual(AntigravityConversationInfo.date(fromSQLiteText: "2026-11-20 10:00:00.500000+08:00")?.timeIntervalSince1970 ?? 0,
                       expected.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertNotNil(AntigravityConversationInfo.date(fromSQLiteText: "2026-11-20 10:00:00+08:00"))
        XCTAssertNil(AntigravityConversationInfo.date(fromSQLiteText: "yesterday"))
    }

    func testAnnotationTitle() {
        func title(_ text: String) -> String? { AntigravityAnnotation.title(in: Data(text.utf8)) }
        XCTAssertEqual(title(#"title:"修一下构建" last_user_view_time:{seconds:1 nanos:2}"#), "修一下构建")
        XCTAssertEqual(title(#"title: "say \"hi\" \\ there""#), #"say "hi" \ there"#)
        // 八进制写的是 UTF-8 字节。
        XCTAssertEqual(title(#"title:"\344\270\255\346\226\207 ok""#), "中文 ok")
        XCTAssertEqual(title(#"title:"two\nlines""#), "two lines")
        XCTAssertEqual(title(#"subtitle:"no" title:"yes""#), "yes")
        XCTAssertEqual(title(#"other:"title:\"fake\"" title:"real""#), "real", "字符串里的 title 不算")
        XCTAssertNil(title(#"last_user_view_time:{seconds:1}"#))
        XCTAssertNil(title(#"title:"""#))
        XCTAssertNil(title(#"title:"unterminated"#))
    }

    /// `AntigravitySummaryIndex` 读真实 SQLite：`agent_name`（如 `run_workflow` 派出的 `self`）、
    /// `parent_conversation_id`、`nesting_depth` 与 `conversation_parents` 表都会被识别为子代理；
    /// 缺少新增列的旧库结构也能正常读出不报错。
    func testSummaryIndexDetectsAllSubagentSignalsAndHandlesMinimalSchema() async throws {
        let root = "/home/user/.gemini/antigravity"
        let db = try SQLiteFixtureDatabase(name: AntigravitySummaryIndex.fileName)
        try db.exec("""
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                workspace_uris TEXT NOT NULL DEFAULT '[]',
                last_modified_time DATETIME NOT NULL DEFAULT '',
                parent_conversation_id TEXT NOT NULL DEFAULT '',
                agent_name TEXT NOT NULL DEFAULT '',
                nesting_depth INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE conversation_parents (
                conversation_id TEXT PRIMARY KEY,
                parent_id TEXT NOT NULL
            ) WITHOUT ROWID;
            """)
        let ws = #"["file:///home/user/proj"]"#
        let ts = "2026-11-29 20:05:22+08:00"
        try db.run("INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, ?)",
                   ["top-1", "主会话", ws, ts, "", "", 0])
        try db.run("INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, ?)",
                   ["wf-self", "", ws, ts, "", "self", 0])
        try db.run("INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, ?)",
                   ["wf-research", "", ws, ts, "", "research", 0])
        try db.run("INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, ?)",
                   ["nested-only", "", ws, ts, "", "", 1])
        try db.run("INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, ?)",
                   ["parents-tbl", "", ws, ts, "", "", 0])
        try db.run("INSERT INTO conversation_parents VALUES (?, ?)", ["parents-tbl", "top-1"])

        let host = SQLiteTestHost()
        await host.install(try db.snapshot(), at: root + "/" + AntigravitySummaryIndex.fileName)
        let infos = try await AntigravitySummaryIndex().conversations(root: root, provider: host)

        XCTAssertEqual(infos["top-1"]?.title, "主会话")
        XCTAssertEqual(infos["top-1"]?.isSubagent, false)
        XCTAssertEqual(infos["wf-self"]?.agentName, "self")
        XCTAssertEqual(infos["wf-self"]?.isSubagent, true, "run_workflow 派出的 self 子代理即使 parent_conversation_id 为空也应识别")
        XCTAssertEqual(infos["wf-research"]?.agentName, "research")
        XCTAssertEqual(infos["wf-research"]?.isSubagent, true)
        XCTAssertEqual(infos["nested-only"]?.nestingDepth, 1)
        XCTAssertEqual(infos["nested-only"]?.isSubagent, true)
        XCTAssertEqual(infos["parents-tbl"]?.parentID, "top-1")
        XCTAssertEqual(infos["parents-tbl"]?.isSubagent, true)

        // 旧表结构缺少 agent_name / nesting_depth / conversation_parents 时仍可正常读取。
        let legacy = try SQLiteFixtureDatabase(name: "legacy.db")
        try legacy.exec("""
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                workspace_uris TEXT NOT NULL DEFAULT '[]',
                last_modified_time DATETIME NOT NULL DEFAULT '',
                parent_conversation_id TEXT NOT NULL DEFAULT ''
            );
            """)
        try legacy.run("INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?)",
                       ["legacy-1", "旧库会话", ws, ts, ""])
        try legacy.run("INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?)",
                       ["legacy-sub", "", ws, ts, "legacy-1"])
        let legacyHost = SQLiteTestHost()
        await legacyHost.install(try legacy.snapshot(), at: root + "/" + AntigravitySummaryIndex.fileName)
        let legacyInfos = try await AntigravitySummaryIndex().conversations(root: root, provider: legacyHost)
        XCTAssertEqual(legacyInfos["legacy-1"]?.isSubagent, false)
        XCTAssertEqual(legacyInfos["legacy-sub"]?.isSubagent, true)
    }
}
