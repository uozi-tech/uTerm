import CoreData
import SwiftData

/// 哪些模型被 iCloud 从别的设备带来的改动更新过。每个库一份，`ModelQuery` 建的时候接上。
///
/// 导入由系统写库，不经 `ModelContext`：没有 `didSave`，对象的属性变了也不发观察通知，界面不重取就要等重启才变。
/// 库文件每写一次都会发 `NSPersistentStoreRemoteChange`，自己保存也发，所以再查写入记录，只认 CloudKit 写的：
/// 自己每存一次都当成导入，正在填的表单会跟着重建。
@MainActor
@Observable
final class StoreImports {
    /// 有导入时先发这个（同步，`object` 是这一份），各查询重取完再给 `revision` 加一。
    nonisolated static let didImport = Notification.Name("uTerm.StoreImports.didImport")
    nonisolated static let entitiesKey = "entities"
    /// 系统写库时署的名（`NSCloudKitMirroringDelegate.import`、`.reset` 等）。
    private nonisolated static let author = "NSCloudKitMirroringDelegate."

    private var revisions: [String: Int] = [:]
    @ObservationIgnored private weak var container: ModelContainer?
    @ObservationIgnored private var token: DefaultHistoryToken?
    @ObservationIgnored private let startedAt = Date()
    @ObservationIgnored private var isScheduled = false
    @ObservationIgnored nonisolated(unsafe) private var observer: NSObjectProtocol?

    private nonisolated(unsafe) static let key = malloc(1)!

    static func of(_ container: ModelContainer) -> StoreImports {
        if let existing = objc_getAssociatedObject(container, key) as? StoreImports { return existing }
        let created = StoreImports(container)
        objc_setAssociatedObject(container, key, created, .OBJC_ASSOCIATION_RETAIN)
        return created
    }

    private init(_ container: ModelContainer) {
        self.container = container
        let stores = Set(container.configurations.map(\.url))
        observer = NotificationCenter.default.addObserver(forName: .NSPersistentStoreRemoteChange, object: nil, queue: .main) { [weak self] note in
            guard let store = note.userInfo?[NSPersistentStoreURLKey] as? URL, stores.contains(store) else { return }
            MainActor.assumeIsolated { self?.schedule() }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    /// 这种模型被导入更新过几次。对象还是原来那个、只是属性变了时，靠读它跟着重画。
    func revision<Model: PersistentModel>(of type: Model.Type) -> Int { revisions[Schema.entityName(for: type)] ?? 0 }

    /// 一次导入会连着响好几下，合成一次查。
    private func schedule() {
        guard !isScheduled else { return }
        isScheduled = true
        Task { [weak self] in
            self?.isScheduled = false
            self?.collect()
        }
    }

    private func collect() {
        guard let container else { return }
        let entities = importedEntities(in: container)
        guard !entities.isEmpty else { return }
        NotificationCenter.default.post(name: Self.didImport, object: self, userInfo: [Self.entitiesKey: entities])
        for entity in entities { revisions[entity, default: 0] += 1 }
    }

    private func importedEntities(in container: ModelContainer) -> Set<String> {
        var descriptor = HistoryDescriptor<DefaultHistoryTransaction>()
        if let token {
            descriptor.predicate = #Predicate { $0.token > token }
        } else {
            let start = startedAt
            descriptor.predicate = #Predicate { $0.timestamp >= start }
        }
        do {
            let transactions = try ModelContext(container).fetchHistory(descriptor)
            token = transactions.last?.token ?? token
            return Set(transactions.filter { $0.author?.hasPrefix(Self.author) == true }
                .flatMap(\.changes).map(\.changedPersistentIdentifier.entityName))
        } catch {
            // 记录被系统清掉、对不上了：当成都变过，多重画一次好过漏掉。
            AppLogger.warn("读取同步写入记录失败，全部重取：\(error.localizedDescription)", category: "sync")
            token = nil
            return Set(container.schema.entities.map(\.name))
        }
    }
}
