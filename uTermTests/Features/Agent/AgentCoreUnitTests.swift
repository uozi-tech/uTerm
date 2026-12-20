import AgentKit
import UDesignKit
import XCTest
@testable import uTerm

final class AssistantInputBarLayoutTests: XCTestCase {
    /// 窄面板里模型名要给审批档位与主操作钮让位：收缩档必须明显比完整档窄。
    func testModelLabelShrinksInCompactTier() {
        XCTAssertLessThan(AgentComposerLayout.modelLabelCompactWidth,
                          AgentComposerLayout.modelLabelMaxWidth / 2)
    }

    /// 菜单按「从保守到放权」排，且三档一个不少。
    func testSafetyMenuListsEveryModeByAutonomy() {
        XCTAssertEqual(AgentSafety.byAutonomy, [.confirm, .readAuto, .auto])
        XCTAssertEqual(Set(AgentSafety.byAutonomy), Set(AgentSafety.allCases))
        XCTAssertEqual(Set(AgentSafety.allCases.map(\.symbolName)).count, AgentSafety.allCases.count)
    }

    // 卡片、发送 ⇄ 停止、回车 / esc 的守卫住在 uAppKit 的 `UDAgentComposerTests`：
    // 组件本体在共享包里，守卫跟着源码走。
}

@MainActor
final class ChatMessageRecordToolCallTests: XCTestCase {
    func testRoundTripToolCalls() {
        let calls = [ToolCallState(id: "c1", name: "run_command", command: "ls",
                                   status: .done, output: "a\nb", exitCode: 0)]
        let rec = ChatMessageRecord(roleRaw: ChatMessage.Role.assistant.rawValue, text: "ok",
                                    toolCallsJSON: ChatMessageRecord.encode(calls))
        XCTAssertEqual(rec.asChatMessage.toolCalls, calls)
    }

    func testEmptyWhenNoColumn() {
        let rec = ChatMessageRecord(roleRaw: ChatMessage.Role.user.rawValue, text: "hi")
        XCTAssertTrue(rec.asChatMessage.toolCalls.isEmpty)
        XCTAssertEqual(rec.toolCallsJSON, "")   // 旧数据默认空串
    }
}

@MainActor
final class LLMClientFactoryTests: XCTestCase {
    func testAnthropicKindReturnsAnthropicClient() {
        let p = AIProvider(name: "x", kind: .anthropic,
                            baseURL: "", model: "")
        let c = LLMClientFactory.make(for: p)
        XCTAssertTrue(c is AnthropicClient)
    }

    func testOpenAIKindReturnsOpenAIClient() {
        let p = AIProvider(name: "x", kind: .openai,
                            baseURL: "", model: "")
        let c = LLMClientFactory.make(for: p)
        XCTAssertTrue(c is OpenAIClient)
    }
}

final class ToolCallStateTests: XCTestCase {
    func testParseCommandFromArguments() {
        let s = ToolCallState(from: LLMToolCall(
            id: "c1", name: "run_command",
            argumentsJSON: #"{"command":"ls -la","explanation":"列目录"}"#))
        XCTAssertEqual(s.id, "c1")
        XCTAssertEqual(s.command, "ls -la")
        XCTAssertEqual(s.explanation, "列目录")
        XCTAssertEqual(s.status, .pending)
        XCTAssertNil(s.output)
    }

    func testMalformedArgumentsYieldsEmptyCommand() {
        let s = ToolCallState(from: LLMToolCall(id: "c2", name: "run_command",
                                                argumentsJSON: "{not json"))
        XCTAssertEqual(s.command, "")
        XCTAssertEqual(s.status, .pending)
    }

    func testChatMessageDefaultsToNoToolCalls() {
        XCTAssertTrue(ChatMessage(role: .user, text: "hi").toolCalls.isEmpty)
    }
}

final class ToolSpecTests: XCTestCase {
    func testRunCommandOpenAIShape() throws {
        let json = ToolSpec.runCommand.openAIJSON()
        XCTAssertEqual(json["type"] as? String, "function")
        let fn = json["function"] as? [String: Any]
        XCTAssertEqual(fn?["name"] as? String, "run_command")
        let params = fn?["parameters"] as? [String: Any]
        XCTAssertEqual(params?["type"] as? String, "object")
        let props = params?["properties"] as? [String: Any]
        XCTAssertNotNil(props?["command"])
        XCTAssertEqual(params?["required"] as? [String], ["command"])
    }

    func testRunCommandAnthropicShape() throws {
        let json = ToolSpec.runCommand.anthropicJSON()
        XCTAssertEqual(json["name"] as? String, "run_command")
        let schema = json["input_schema"] as? [String: Any]
        XCTAssertEqual(schema?["type"] as? String, "object")
        let props = schema?["properties"] as? [String: Any]
        XCTAssertNotNil(props?["command"])
        XCTAssertEqual(schema?["required"] as? [String], ["command"])
    }
}
