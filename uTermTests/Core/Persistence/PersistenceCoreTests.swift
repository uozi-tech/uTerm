import Security
import SwiftData
import XCTest
@testable import uTerm

final class KeychainAccessibilityTests: XCTestCase {
    func testSecretsRequireUnlockedDevice() {
        XCTAssertEqual(KeychainStore.accessibility,
                       kSecAttrAccessibleWhenUnlocked as String)
    }
}

/// `ModelContext.saveOrLog`：store 层原来的 `try? context.save()` 换成它之后，存得进去时行为不变（真的落盘、
/// 返回 true、不去拼日志文字）。
@MainActor
final class ModelContextSaveOrLogTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(for: ServerProfile.self, ServerGroup.self, configurations: config)
    }

    func testSavesAndReturnsTrueWithoutBuildingTheMessage() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(ServerGroup(name: "prod", colorHex: "#f87171", isPinned: false, sortOrder: 0))

        var messageBuilt = false
        let saved = context.saveOrLog({ messageBuilt = true; return "新建分组" }())

        XCTAssertTrue(saved)
        XCTAssertFalse(messageBuilt, "存进去了就不拼日志文字")
        XCTAssertFalse(context.hasChanges)
        // 另开一个上下文读：确实落进了存储，不只是留在这个上下文里。
        let other = ModelContext(container)
        XCTAssertEqual(try other.fetch(FetchDescriptor<ServerGroup>()).map(\.name), ["prod"])
    }

    func testStoreWritesStillPersist() throws {
        let container = try makeContainer()
        let store = GroupStore(context: ModelContext(container))
        let group = try XCTUnwrap(store.create(name: "staging"))
        store.setPinned(group, true)

        let other = ModelContext(container)
        let fetched = try other.fetch(FetchDescriptor<ServerGroup>())
        XCTAssertEqual(fetched.map(\.name), ["staging"])
        XCTAssertEqual(fetched.first?.isPinned, true)
    }
}
