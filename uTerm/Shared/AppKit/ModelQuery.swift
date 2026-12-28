import Foundation
import SwiftData

/// AppKit 界面里顶替 `@Query`：一次取好的结果，本机每次保存（含后台同步写入）后重取，读进 `UDObservation` 就跟着刷新。
///
/// 对象自己的属性变化由 SwiftData 模型的观察负责，这里只管增删与排序。
@MainActor
@Observable
final class ModelQuery<Model: PersistentModel> {
    private(set) var items: [Model] = []
    @ObservationIgnored private let context: ModelContext
    /// 库没了还去取会直接崩，留住它。
    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let descriptor: FetchDescriptor<Model>
    @ObservationIgnored nonisolated(unsafe) private var observer: NSObjectProtocol?

    convenience init(_ context: ModelContext, sortBy: [SortDescriptor<Model>] = [], filter: Predicate<Model>? = nil) {
        self.init(context, FetchDescriptor(predicate: filter, sortBy: sortBy))
    }

    init(_ context: ModelContext, _ descriptor: FetchDescriptor<Model>) {
        self.context = context
        container = context.container
        self.descriptor = descriptor
        reload()
        observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { [weak self] note in
            // 只认自己这个库的保存。
            let saved = (note.object as? ModelContext)?.container
            MainActor.assumeIsolated {
                guard let self, saved == nil || saved === self.container else { return }
                self.reload()
            }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    /// 还没保存的增删也算（主上下文里插入后立刻要看到时调用）。取不出来就保留上一次的。
    func reload() {
        guard let latest = try? context.fetch(descriptor) else { return }
        // 顺序或成员没变就不通知：同步期间会连着保存很多次。
        if latest.map(\.persistentModelID) != items.map(\.persistentModelID) { items = latest }
    }
}
