import SwiftData
import XCTest
@testable import uTerm

/// AppKit 界面里顶替 `@Query` 的那一份：同一个库保存后重取，别的库保存不碰它。
@MainActor
final class ModelQueryTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(for: ServerProfile.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    }

    private func insert(_ name: String, in container: ModelContainer) throws {
        let context = ModelContext(container)
        let profile = ServerProfile()
        profile.name = name
        context.insert(profile)
        try context.save()
    }

    func testReloadsWhenItsOwnStoreIsSaved() async throws {
        let container = try makeContainer(), query = ModelQuery<ServerProfile>(ModelContext(container))
        XCTAssertTrue(query.items.isEmpty)
        try insert("a", in: container)
        for _ in 0..<50 where query.items.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(query.items.map(\.name), ["a"])
    }

    /// 拿着查询的页面还没释放、外面已经不用那个库了：别的库保存时不能去取它（会直接崩）。
    func testOutlivesEveryoneElseUsingItsStore() async throws {
        let query = ModelQuery<ServerProfile>(ModelContext(try makeContainer()))
        try insert("b", in: makeContainer())
        try await Task.sleep(for: .milliseconds(100))
        query.reload()
        XCTAssertTrue(query.items.isEmpty)
    }
}
