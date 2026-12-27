import AppKit
import SwiftData
import UDesignKit
import XCTest
@testable import uTerm

/// 编辑转发的卡片：端口框总够填五位数，矮窗口里标题和按钮都在，校验跟着输入走。
@MainActor
final class PortForwardFormLayoutTests: XCTestCase {
    private func editor(_ rule: ForwardingRule? = nil, rules: [ForwardingRuleSnapshot] = [], onSave: @escaping (ForwardEditorDraft) -> Void = { _ in }) -> ForwardEditor {
        let server = ServerProfile()
        server.name = "prod-db"
        server.host = "10.0.0.8"
        return ForwardEditor(server: server, existing: rule, allRules: rules, onCancel: {}, onSave: onSave)
    }

    private func rule(_ port: Int) -> ForwardingRule {
        ForwardingRule(serverID: UUID(), name: "数据库", kind: .local, listenHost: "very-long-listen-address.internal.example.com", listenPort: port,
                       destHost: "db.internal.example.com", destPort: 5432, destLabel: nil, autostart: false, sortOrder: 0)
    }

    func testPortFieldsKeepUsableWidthBesideLongAddress() {
        let editor = editor(rule(15432))
        _ = WelcomeFixture.mount(editor, size: NSSize(width: ForwardEditor.width, height: 640), self)
        for endpoint in WelcomeFixture.views(ForwardEditor.Endpoint.self, in: editor) {
            XCTAssertGreaterThanOrEqual(endpoint.port.frame.width, 104)
            XCTAssertGreaterThan(endpoint.host.frame.width, endpoint.port.frame.width)
        }
    }

    func testButtonsStayVisibleInAShortWindow() throws {
        let editor = editor(rule(15432))
        _ = WelcomeFixture.mount(editor, size: NSSize(width: ForwardEditor.width, height: 380), self)
        for title in ["取消", "保存"] {
            let button = try XCTUnwrap(WelcomeFixture.views(UDButtonView.self, in: editor).first { $0.title == title })
            XCTAssertTrue(editor.bounds.contains(button.convert(button.bounds, to: editor)), title)
        }
    }

    func testConflictBlocksSavingAndOffersAnotherPort() throws {
        let taken = rule(8080)
        var saved: ForwardEditorDraft?
        let editing = rule(9090)
        let editor = editor(editing, rules: [taken.snapshot, editing.snapshot]) { saved = $0 }
        let window = WelcomeFixture.mount(editor, size: NSSize(width: ForwardEditor.width, height: 640), self)
        let save = try XCTUnwrap(WelcomeFixture.views(UDButtonView.self, in: editor).first { $0.title == "保存" })
        XCTAssertTrue(save.isEnabled)
        let port = try XCTUnwrap(WelcomeFixture.views(ForwardEditor.Endpoint.self, in: editor).first?.port)
        // 全角数字换成半角。
        port.onChange?("８０８０")
        WelcomeFixture.settle(window)
        XCTAssertEqual(port.text, "8080")
        XCTAssertFalse(save.isEnabled)
        let suggest = try XCTUnwrap(WelcomeFixture.views(UDButtonView.self, in: editor).first { $0.title.hasPrefix("改用 ") && !$0.isHiddenOrHasHiddenAncestor })
        suggest.onPress?()
        WelcomeFixture.settle(window)
        XCTAssertTrue(save.isEnabled)
        save.onPress?()
        XCTAssertEqual(saved?.listenPort, Int(port.text))
        XCTAssertNotEqual(saved?.listenPort, 8080)
    }
}
