import AgentKit
import AppKit
import SwiftData
import SwiftUI
import XCTest
@testable import uTerm

/// 工作区右边的 Agent 栏拖到最窄时，内容不能比栏宽。
///
/// 2026-12-23 用户实测：栏拖到 220pt，输入区工具栏最窄的一档仍要约 270pt，整栏被它撑宽、居中溢出 ——
/// 左边压到终端上，右边的发送钮与回答正文被卡片裁掉。
@MainActor
final class AgentSidebarNarrowWidthTests: XCTestCase {
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        for window in windows {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        windows = []
        try await super.tearDown()
    }

    private final class WidthBox { var width: CGFloat = 0 }

    private func settle(_ host: NSView) async throws {
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 空闲、运行中又有草稿（停止 + 发送并排）、再加一条排队消息：三种状态在列宽下限、默认宽都放得下。
    func testSidebarContentFitsColumnAtMinimumWidth() async throws {
        let container = try ModelContainer(
            for: ChatSession.self, ChatMessageRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let suite = "agent-sidebar-width-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let provider = AIProvider(name: "Probe", kind: .anthropic, baseURL: ProviderPreset.anthropicBaseURL,
                                  model: "claude-sonnet-4-6")
        for column in [WorkspaceColumnLayout.inspectorRange.lowerBound, WorkspaceUIState().inspectorWidth] {
            let model = AssistantModel(client: PendingStreamClient(), provider: provider, apiKey: "sk-probe")
            defer { model.dispose() }
            model.reasoningPreferences = AgentReasoningPreferences(defaults: defaults)
            XCTAssertNotNil(model.effortChoice, "没有思考深度那枚按钮，工具栏少一个控件，量不出最宽的情形")

            let box = WidthBox()
            let host = NSHostingView(rootView: AssistantView(
                serverContext: "probe", serverName: "probe", model: model,
                activeProviderIDString: .constant(provider.id.uuidString))
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { box.width = $0 }
                .frame(width: column, height: 700)
                .modelContainer(container)
                .defaultAppStorage(defaults))
            host.frame = NSRect(x: 0, y: 0, width: column, height: 700)
            windows.append(ProbeWindow.make(contentRect: host.frame, styleMask: [.borderless], contentView: host,
                                            key: false, placement: .offScreen))

            try await settle(host)
            XCTAssertEqual(box.width, column, accuracy: 0.5, "空闲，栏宽 \(column)")

            model.input = "第一条"
            Task { await model.send(serverContext: "probe") }
            try await settle(host)
            model.input = "草稿"
            try await settle(host)
            XCTAssertTrue(model.canStop && model.hasDraft, "没进到停止 + 发送并排的状态")
            XCTAssertEqual(box.width, column, accuracy: 0.5, "停止 + 发送并排，栏宽 \(column)")

            await model.send(serverContext: "probe")
            model.input = "又一条草稿"
            try await settle(host)
            XCTAssertFalse(model.queuedMessages.isEmpty)
            XCTAssertEqual(box.width, column, accuracy: 0.5, "有排队消息，栏宽 \(column)")
        }
    }
}

/// 一直不回话的假服务：对话停在流式状态。
private final class PendingStreamClient: LLMClient, @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [AsyncThrowingStream<LLMEvent, Error>.Continuation] = []

    func stream(messages: [ChatMessage], system: String,
                config: LLMRequestConfig) -> AsyncThrowingStream<LLMEvent, Error> {
        AsyncThrowingStream { continuation in
            lock.withLock { streams.append(continuation) }
        }
    }
}
