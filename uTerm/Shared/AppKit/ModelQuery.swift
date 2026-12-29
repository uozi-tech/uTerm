import Foundation
import SwiftData

/// AppKit 界面里顶替 `@Query`：一次取好的结果，本机每次保存、iCloud 每次导入后重取，读进 `UDObservation` 就跟着刷新。
///
/// 本机改对象的属性由 SwiftData 模型的观察负责，这里只管增删与排序；导入进来的属性变化见 `StoreImports`。
@MainActor
@Observable
final class ModelQuery<Model: PersistentModel> {
    var items: [Model] {
        _ = importRevision
        return stored
    }
    /// 导入更新过这种模型就加一。读 `items` 已经带上了；另存着一份属性值的（`HostSearchIndex`）靠它知道要重抄。
    var importRevision: Int { imports.revision(of: Model.self) }
    let imports: StoreImports
    private var stored: [Model] = []
    @ObservationIgnored private let context: ModelContext
    /// 库没了还去取会直接崩，留住它。
    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let descriptor: FetchDescriptor<Model>
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    convenience init(_ context: ModelContext, sortBy: [SortDescriptor<Model>] = [], filter: Predicate<Model>? = nil) {
        self.init(context, FetchDescriptor(predicate: filter, sortBy: sortBy))
    }

    init(_ context: ModelContext, _ descriptor: FetchDescriptor<Model>) {
        self.context = context
        container = context.container
        self.descriptor = descriptor
        imports = .of(context.container)
        reload()
        observers.append(NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { [weak self] note in
            // 只认自己这个库的保存。
            let saved = (note.object as? ModelContext)?.container
            MainActor.assumeIsolated {
                guard let self, saved == nil || saved === self.container else { return }
                self.reload()
            }
        })
        let entity = Schema.entityName(for: Model.self)
        observers.append(NotificationCenter.default.addObserver(forName: StoreImports.didImport, object: imports, queue: nil) { [weak self] note in
            guard (note.userInfo?[StoreImports.entitiesKey] as? Set<String>)?.contains(entity) == true else { return }
            MainActor.assumeIsolated { self?.reload() }
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// 还没保存的增删也算（主上下文里插入后立刻要看到时调用）。取不出来就保留上一次的。
    func reload() {
        guard let latest = try? context.fetch(descriptor) else { return }
        // 顺序或成员没变就不通知：同步期间会连着保存很多次。
        if latest.map(\.persistentModelID) != stored.map(\.persistentModelID) { stored = latest }
    }
}
