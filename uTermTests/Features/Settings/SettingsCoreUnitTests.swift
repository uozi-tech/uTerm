import AppKit
import SwiftUI
import UDesignKit
import XCTest
@testable import uTerm

final class ChatRetentionPresentationTests: XCTestCase {
    func testOptionsIncludeDefaultAndNeverClean() {
        let days = ChatRetentionPresentation.options.map(\.days)
        XCTAssertEqual(days, [0, 30, 90, 180, 365])
        XCTAssertTrue(days.contains(ChatHistoryStore.defaultRetentionDays), "默认值必须是一个预设档")
    }

    func testLabels() {
        XCTAssertEqual(ChatRetentionPresentation.label(for: 0), "不清理")
        XCTAssertEqual(ChatRetentionPresentation.label(for: 180), "180 天")
        XCTAssertEqual(ChatRetentionPresentation.label(for: 45), "45 天", "不在预设里的值（mac 上填的）照样显示")
    }

    func testFootersShareWordingWithPlatformVariants() {
        let base = "超过该天数未更新的 AI 对话在启动时清理。"
        XCTAssertEqual(ChatRetentionPresentation.footer(for: 30, platform: .iOS), base)
        XCTAssertEqual(ChatRetentionPresentation.footer(for: 30, platform: .macOS), base)
        XCTAssertTrue(ChatRetentionPresentation.footer(for: 0, platform: .iOS).contains("不清理"))
        XCTAssertTrue(ChatRetentionPresentation.footer(for: 0, platform: .macOS).contains("填 0 表示不清理"))
    }
}

@MainActor
final class PreferenceBindingTests: XCTestCase {
    private final class Box {
        var value: String
        init(_ value: String) { self.value = value }
    }

    private func binding(_ box: Box) -> Binding<String> {
        Binding(get: { box.value }, set: { box.value = $0 })
    }

    func testReadsKnownRawValue() {
        let box = Box(SSHHostKeyPolicy.strict.rawValue)
        XCTAssertEqual(binding(box).rawValue(SSHHostKeyPolicy.self, default: .ask).wrappedValue, .strict)
    }

    func testUnknownOrEmptyFallsBackToDefault() {
        XCTAssertEqual(binding(Box("garbage")).rawValue(SSHHostKeyPolicy.self, default: .ask).wrappedValue, .ask)
        XCTAssertEqual(binding(Box("")).rawValue(LogLevel.self, default: .info).wrappedValue, .info)
    }

    func testWritesRawValueBack() {
        let box = Box("garbage")
        let enumBinding = binding(box).rawValue(AppearancePreference.self, default: .system)
        enumBinding.wrappedValue = .dark
        XCTAssertEqual(box.value, AppearancePreference.dark.rawValue)
        XCTAssertEqual(enumBinding.wrappedValue, .dark)
    }
}

/// 删掉模型服务后选谁：要从删之前的列表里挑邻居，不能读删之前的 `@Query` 快照取 `first`
///（删的正好是第一个时，选中会停在已删的 ID 上）。
final class ProvidersSettingsSelectionTests: XCTestCase {
    private let a = UUID(), b = UUID(), c = UUID()

    func testDeletingFirstSelectsTheNextOneNotTheDeletedOne() {
        XCTAssertEqual(ProvidersSettingsView.selection(afterDeleting: a, in: [a, b, c]), b)
    }

    func testDeletingMiddleSelectsTheFollowingOne() {
        XCTAssertEqual(ProvidersSettingsView.selection(afterDeleting: b, in: [a, b, c]), c)
    }

    func testDeletingLastSelectsThePreviousOne() {
        XCTAssertEqual(ProvidersSettingsView.selection(afterDeleting: c, in: [a, b, c]), b)
    }

    func testDeletingTheOnlyOneSelectsNothing() {
        XCTAssertNil(ProvidersSettingsView.selection(afterDeleting: a, in: [a]))
    }

    func testUnknownIDFallsBackToFirst() {
        XCTAssertEqual(ProvidersSettingsView.selection(afterDeleting: UUID(), in: [a, b]), a)
    }
}

/// 设置行在窄窗口里的版式：右侧是输入框时，左侧标签不能被挤没。
///
/// 实机（设置窗只剩一栏宽，「模型服务」的 Base URL / API Key 两行）：输入框带布局优先级、先撑到理想宽度，
/// 标签被挤到近乎零宽、一个字一行竖着排——行高被撑到一百多点，标签又被裁得看不见。
@MainActor
final class SettingsRowLayoutTests: XCTestCase {
    private func rowHeight(width: CGFloat, label: String, @ViewBuilder trailing: @escaping () -> some View) -> CGFloat {
        let host = NSHostingView(rootView: SettingsRow(label: label, trailing: trailing).frame(width: width))
        host.frame = CGRect(x: 0, y: 0, width: width, height: 400)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    func testTextFieldRowKeepsItsLabelInANarrowPane() {
        for width: CGFloat in [300, 360, 420] {
            let height = rowHeight(width: width, label: "Base URL") {
                UDTextField(placeholder: "如 https://api.openai.com", text: .constant("https://ai.example.com"))
                    .frame(minWidth: 160, maxWidth: 360)
            }
            XCTAssertLessThan(height, 60, "宽 \(width)：行被竖排的标签撑高了")
        }
    }

    func testKeyRowWithButtonKeepsItsLabelInANarrowPane() {
        let height = rowHeight(width: 360, label: "API Key") {
            HStack(spacing: 8) {
                UDTextField(placeholder: "粘贴新 Key", text: .constant(""), isSecure: true, revealable: true)
                    .frame(minWidth: 140, maxWidth: 280)
                UDButton(title: "保存", style: .primary) {}
            }
        }
        XCTAssertLessThan(height, 60, "行被竖排的标签撑高了")
    }
}

final class SettingsTabSelectionTests: XCTestCase {
    func test_key_is_stable_for_menu_and_settings_view() {
        XCTAssertEqual(SettingsTabSelection.key, "settingsTabSelection")
    }

    func test_about_menu_target_selects_about_tab() {
        XCTAssertEqual(SettingsTabSelection.aboutMenuTarget, SettingsSection.about.rawValue)
        XCTAssertEqual(SettingsTabSelection.tab(from: SettingsTabSelection.aboutMenuTarget), .about)
    }

    func test_invalid_stored_tab_falls_back_to_general() {
        XCTAssertEqual(SettingsTabSelection.tab(from: "missing"), .general)
        XCTAssertEqual(SettingsTabSelection.tab(from: nil), .general)
        XCTAssertEqual(SettingsTabSelection.tab(from: ""), .general)
    }

    /// 「高级」拆成了 连接 / 同步 / 诊断：旧版本记住的 "advanced" 落到「连接」。
    func test_legacy_advanced_maps_to_connection() {
        XCTAssertEqual(SettingsTabSelection.tab(from: "advanced"), .connection)
    }

    /// 旧版本写过的其余 rawValue 原样可解析（这些值存在用户偏好里）。
    func test_legacy_raw_values_still_parse() {
        let legacy: [(String, SettingsSection)] = [
            ("general", .general), ("providers", .providers), ("terminal", .terminal),
            ("remote", .remote), ("cli", .cli), ("about", .about),
        ]
        for (raw, section) in legacy {
            XCTAssertEqual(SettingsTabSelection.tab(from: raw), section, raw)
        }
    }

    func test_every_section_round_trips() {
        for section in SettingsSection.allCases {
            XCTAssertEqual(SettingsTabSelection.tab(from: section.rawValue), section)
        }
    }
}

/// 「同步诊断」列表的排版（macOS 弹窗与 iOS `SyncDiagnosticsSheet` 共用）。
final class SyncDiagnosticsPresentationTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!

    func testEmptyEntriesGiveNoRowsAndAnExplanation() {
        XCTAssertTrue(SyncDiagnosticsPresentation.rows([], timeZone: utc).isEmpty)
        XCTAssertFalse(SyncDiagnosticsPresentation.emptyMessage.isEmpty)
    }

    /// 缓冲区新的在末尾，列表要新→旧。
    func testRowsAreNewestFirst() {
        let entries = [
            CloudKitSyncMonitor.Entry(date: Date(timeIntervalSince1970: 0), text: "setup 开始"),
            CloudKitSyncMonitor.Entry(date: Date(timeIntervalSince1970: 1), text: "setup 完成 · 1s"),
            CloudKitSyncMonitor.Entry(date: Date(timeIntervalSince1970: 2), text: "import 开始"),
        ]
        let rows = SyncDiagnosticsPresentation.rows(entries, timeZone: utc)
        XCTAssertEqual(rows.map(\.text), ["import 开始", "setup 完成 · 1s", "setup 开始"])
        XCTAssertEqual(rows.map(\.id), entries.reversed().map(\.id), "行 id 沿用事件 id")
    }

    func testRowFormatsTimeAsHoursMinutesSeconds() {
        // 1970-01-01 13:05:07 UTC
        let entry = CloudKitSyncMonitor.Entry(date: Date(timeIntervalSince1970: 13 * 3600 + 5 * 60 + 7),
                                              text: "export 失败 · 网络不可用")
        let row = SyncDiagnosticsPresentation.rows([entry], timeZone: utc).first
        XCTAssertEqual(row?.time, "13:05:07")
        XCTAssertEqual(row?.text, "export 失败 · 网络不可用")
    }

    func testTitles() {
        XCTAssertEqual(SyncDiagnosticsPresentation.title, "同步诊断")
        XCTAssertEqual(SyncDiagnosticsPresentation.copyButtonTitle, "拷贝日志")
    }
}
