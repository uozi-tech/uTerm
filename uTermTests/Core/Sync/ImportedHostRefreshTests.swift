import AppKit
import CoreData
import SwiftData
import XCTest
@testable import uTerm

/// 别的设备改的主机写进本机数据库之后，开着的窗口要跟着变，不用重启。
///
/// CloudKit 的导入不经 `ModelContext`：系统在 SwiftData 底下的 Core Data 协调器上另开上下文写库，
/// 所以 `ModelContext.didSave` 不会响。这里照样在同一个协调器上写。
@MainActor
final class ImportedHostRefreshTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 库里先有一台叫 before 的主机；一并交回它底下的协调器。
    private func makeStore() throws -> (ModelContainer, NSPersistentStoreCoordinator) {
        let schema = Schema(ModelRegistry.types)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(
            "import", schema: schema, url: directory.appendingPathComponent("import.store"), cloudKitDatabase: .none))
        let captured = Captured()
        let token = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) {
                captured.coordinator = ($0.object as? NSManagedObjectContext)?.persistentStoreCoordinator
            }
        defer { NotificationCenter.default.removeObserver(token) }
        let host = ServerProfile()
        host.name = "before"
        container.mainContext.insert(host)
        try container.mainContext.save()
        return (container, try XCTUnwrap(captured.coordinator))
    }

    private nonisolated final class Captured: @unchecked Sendable { var coordinator: NSPersistentStoreCoordinator? }

    private func importChange(_ coordinator: NSPersistentStoreCoordinator,
                              _ change: @escaping @Sendable (NSManagedObjectContext) throws -> Void) async throws {
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.transactionAuthor = "NSCloudKitMirroringDelegate.import"
        try await context.perform {
            try change(context)
            try context.save()
        }
    }

    nonisolated private static func hosts(_ context: NSManagedObjectContext) throws -> [NSManagedObject] {
        try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "ServerProfile"))
    }

    private func wait(_ names: @autoclosure () -> [String], for expected: [String],
                      file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<40 where names() != expected { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(names(), expected, file: file, line: line)
    }

    /// 界面靠观察重画：读过的名字变了要通知到。
    func testImportedRenameWakesTheOpenHostList() async throws {
        let (container, coordinator) = try makeStore()
        let model = WelcomeModel(context: container.mainContext)
        let drawn = Drawn(model)
        XCTAssertEqual(drawn.names, ["before"])
        for name in ["one", "two", "three"] {
            try await importChange(coordinator) { try Self.hosts($0).first?.setValue(name, forKey: "name") }
            try await wait(drawn.names, for: [name])
        }
    }

    func testImportedHostAppearsAndDisappears() async throws {
        let (container, coordinator) = try makeStore()
        let model = WelcomeModel(context: container.mainContext)
        let drawn = Drawn(model)
        try await importChange(coordinator) {
            let host = NSEntityDescription.insertNewObject(forEntityName: "ServerProfile", into: $0)
            host.setValue(UUID(), forKey: "id")
            host.setValue("added", forKey: "name")
            host.setValue(1, forKey: "sortOrder")
        }
        try await wait(drawn.names, for: ["before", "added"])
        try await importChange(coordinator) { context in
            try Self.hosts(context).filter { $0.value(forKey: "name") as? String == "before" }.forEach(context.delete)
        }
        try await wait(drawn.names, for: ["added"])
    }

    /// 真的那一列：行和右边的详情都要换成新名字。
    func testImportedRenameRedrawsRowAndDetail() async throws {
        let (container, coordinator) = try makeStore()
        let model = WelcomeModel(context: container.mainContext)
        let window = WelcomeFixture.mount(ServerList(model: model), size: NSSize(width: 800, height: 400), self)
        let root = try XCTUnwrap(window.contentView)
        try await importChange(coordinator) { try Self.hosts($0).first?.setValue("renamed", forKey: "name") }
        for _ in 0..<40 where Self.texts(in: root).filter({ $0 == "renamed" }).count < 2 {
            try await Task.sleep(for: .milliseconds(50))
            WelcomeFixture.settle(window)
        }
        let texts = Self.texts(in: root)
        XCTAssertEqual(texts.filter { $0 == "renamed" }.count, 2, "\(texts)")
        XCTAssertFalse(texts.contains("before"), "\(texts)")
    }

    private static func texts(in root: NSView) -> [String] {
        WelcomeFixture.views(NSTextField.self, in: root).map(\.stringValue)
    }

    /// 自己保存也会让库文件发出「有外部写入」的通知，不能当成导入：填着的表单会跟着重建。
    func testOwnSavesAreNotImports() async throws {
        let (container, coordinator) = try makeStore()
        let hosts = ModelQuery<ServerProfile>(container.mainContext), commands = ModelQuery<QuickCommand>(container.mainContext)
        hosts.items.first?.name = "mine"
        try container.mainContext.save()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(hosts.importRevision, 0)
        try await importChange(coordinator) { try Self.hosts($0).first?.setValue("theirs", forKey: "name") }
        for _ in 0..<40 where hosts.importRevision == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(hosts.importRevision, 0)
        XCTAssertEqual(hosts.items.map(\.name), ["theirs"])
        XCTAssertEqual(commands.importRevision, 0, "没导入到的模型不用重取")
    }

    /// 没有推送权限，App 开着时收不到「别的设备改了」，只在启动和切回前台时同步。
    func testBothAppsAskForPush() throws {
        for (path, key) in [("uTerm/uTerm.entitlements", "com.apple.developer.aps-environment"),
                            ("uTermMobile/uTermMobile.entitlements", "aps-environment")] {
            let data = try Data(contentsOf: testRepoRoot().appendingPathComponent(path))
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertNotNil(plist[key], path)
        }
    }

    /// 和界面一样：读一遍，读过的东西变了就在下一轮再读一遍。
    @MainActor private final class Drawn {
        private(set) var names: [String] = []
        private let model: WelcomeModel

        init(_ model: WelcomeModel) {
            self.model = model
            draw()
        }

        private func draw() {
            withObservationTracking {
                let entries = model.entries
                names = entries.map { ServerRowInfo($0.profile).name }
                // 搜索用的是抄下来的那份，也要跟着变。
                XCTAssertTrue(zip(entries, names).allSatisfy { $0.contains(HostSearchIndex.folded($1)) })
            } onChange: { [weak self] in
                Task { @MainActor in self?.draw() }
            }
        }
    }
}
