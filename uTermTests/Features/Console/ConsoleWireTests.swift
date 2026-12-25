import Foundation
import XCTest
@testable import uTerm

/// 控制台聊天的线格式与纯规则：字段名是和 `scripts/uterm-console-bridge` 的约定，改名会让桥接静默失效。
final class ConsoleWireTests: XCTestCase {

    /// 多选：桥接发来的卡片里每项的 `options`（`id` / `label` / `detail` / `recommended`）、`card_update` 的 `option`
    /// 都解得开；按下的选项在事件的 `option` 里。
    func testPlanOptionsUseTheKeysOfTheBridge() throws {
        let post = Data("""
        {"kind": "plan_card", "plan": {"planID": "p", "title": "t", "items": [{"key": "probe_config", "summary": "s",
          "options": [{"id": "hide", "label": "隐藏", "detail": "只读看不到", "recommended": true},
                      {"id": "keep", "label": "保持"}]}]},
         "update": {"planID": "p", "itemKey": "probe_config", "status": "approved", "option": "keep"}}
        """.utf8)
        let decoded = try JSONDecoder().decode(ConsolePost.self, from: post)
        XCTAssertEqual(decoded.plan?.items.first?.options, [
            ConsolePlanOption(id: "hide", label: "隐藏", detail: "只读看不到", recommended: true),
            ConsolePlanOption(id: "keep", label: "保持"),
        ])
        XCTAssertEqual(decoded.update?.option, "keep")

        let event = ConsoleEvent(seq: 3, kind: ConsoleWire.EventKind.planAction, messageID: "m", planID: "p",
                                 itemKey: "probe_config", action: "choose", option: "hide", actionID: "a")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        XCTAssertEqual(object["option"] as? String, "hide")
        XCTAssertEqual(ConsoleWire.PlanAction(rawValue: "choose"), .choose)
    }

    func testPlanItemKeys() {
        for key in ["pr#123", "issue#120", "ghsa:GHSA-xxxx-xxxx-xxxx", "plugin:p_demo123", "renovate#119"] {
            XCTAssertTrue(ConsoleWire.isPlanItemKey(key), key)
        }
        for key in ["", "pr 123", "pr#1\nrm -rf", "键"] {
            XCTAssertFalse(ConsoleWire.isPlanItemKey(key), key)
        }
    }

    func testSafeNameMatchesTheBridge() {
        XCTAssertEqual(ConsoleWire.safeName("../a<b>[c];d.png"), "a_b__c__d.png")
        XCTAssertEqual(ConsoleWire.safeName(".."), "file")
        XCTAssertEqual(ConsoleWire.safeName("line\nbreak.txt"), "line_break.txt")
        let long = ConsoleWire.safeName(String(repeating: "长", count: 400) + ".png")
        XCTAssertLessThanOrEqual(long.utf8.count, 180, "按字节截：APFS 文件名上限 255 字节")
        XCTAssertTrue(long.hasSuffix(".png"))
    }

    func testOnlyRasterImagesAreImages() {
        XCTAssertEqual(ConsoleWire.attachmentKind(forMime: ConsoleWire.mimeType(forName: "a.PNG")), ConsoleWire.AttachmentKind.image)
        XCTAssertEqual(ConsoleWire.attachmentKind(forMime: "image/svg+xml"), ConsoleWire.AttachmentKind.file, "SVG 能带脚本，不当图片画")
        XCTAssertEqual(ConsoleWire.attachmentKind(forMime: ConsoleWire.mimeType(forName: "log.txt")), ConsoleWire.AttachmentKind.file)
    }
}

final class ConsoleInboxTests: XCTestCase {
    private func message(_ seq: Int64) -> ConsoleEvent { ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.message) }

    func testCapacityDropsTheOldest() {
        var inbox = ConsoleInbox()
        for _ in 0..<(ConsoleInbox.capacity + 3) { inbox.enqueue(message) }
        XCTAssertEqual(inbox.pending.count, ConsoleInbox.capacity)
        XCTAssertEqual(inbox.pending.first?.seq, 4)
    }
}
