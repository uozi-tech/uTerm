import XCTest
@testable import uTerm

final class ProviderModelCatalogTests: XCTestCase {
    private let root = URL(string: "https://api.example.com")!

    // MARK: - 请求

    func testOpenAIRequestUsesV1ModelsWithBearer() {
        let request = ProviderModelCatalog.request(kind: .openai, baseURL: root, apiKey: " sk-1 ")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/models")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-1")
        XCTAssertNil(request.value(forHTTPHeaderField: "x-api-key"))
    }

    func testAnthropicRequestUsesAPIKeyHeaderAndOnePage() {
        let request = ProviderModelCatalog.request(kind: .anthropic, baseURL: root, apiKey: "ak")
        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/models?limit=1000")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "ak")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    /// 本机 Ollama 等无 key 端点：不发空的 Authorization。
    func testEmptyKeySendsNoAuthHeader() {
        let request = ProviderModelCatalog.request(kind: .openai,
                                                   baseURL: URL(string: "http://localhost:11434")!,
                                                   apiKey: "  ")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    // MARK: - 解码

    func testDecodeKeepsServerOrderDropsBlanksAndDuplicates() throws {
        let json = #"{"data":[{"id":"claude-opus","type":"model"},{"id":" "},{"id":"claude-haiku"},{"id":"claude-opus"}],"has_more":false}"#
        XCTAssertEqual(try ProviderModelCatalog.decodeModelIDs(Data(json.utf8)), ["claude-opus", "claude-haiku"])
    }

    func testDecodeRejectsUnexpectedShape() {
        XCTAssertThrowsError(try ProviderModelCatalog.decodeModelIDs(Data(#"{"models":[]}"#.utf8))) {
            XCTAssertEqual($0 as? LLMClientError, .invalidResponse)
        }
    }

    // MARK: - 文案

    func testErrorMessages() {
        XCTAssertEqual(ProviderModelCatalog.message(for: LLMClientError.httpError(status: 401, body: "")),
                       "认证失败，检查 API Key")
        XCTAssertEqual(ProviderModelCatalog.message(for: LLMClientError.httpError(status: 404, body: "x")),
                       "该端点没有 /v1/models 模型列表接口，检查 Base URL")
        XCTAssertEqual(ProviderModelCatalog.message(for: LLMClientError.httpError(status: 500, body: "boom")),
                       "HTTP 500：boom")
    }
}
