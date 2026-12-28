import AppKit
import Observation
import SwiftUI

/// 一个偏好键，AppKit 界面里顶替 `@AppStorage`：读进 `UDObservation` 就跟着刷新，别处（菜单、另一扇窗口、同步）改了也收得到。
@MainActor
@Observable
final class Preference<Value: Equatable> {
    private(set) var stored: Value
    @ObservationIgnored private let read: () -> Value
    @ObservationIgnored private let write: (Value) -> Void
    @ObservationIgnored nonisolated(unsafe) private var observer: NSObjectProtocol?

    var value: Value {
        get { stored }
        set {
            guard newValue != stored else { return }
            stored = newValue
            write(newValue)
        }
    }

    private init(store: UserDefaults, read: @escaping () -> Value, write: @escaping (Value) -> Void) {
        self.read = read
        self.write = write
        stored = read()
        // 写入可能来自后台线程，回到主线程再读。
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: store, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let value = self.read()
                if value != self.stored { self.stored = value }
            }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    /// `Bool` / `Int` / `String`。
    convenience init(_ key: String, default fallback: Value, store: UserDefaults) {
        self.init(store: store, read: { store.object(forKey: key) as? Value ?? fallback }, write: { store.set($0, forKey: key) })
    }
}

extension Preference where Value: RawRepresentable, Value.RawValue == String {
    /// 存原始字符串的枚举；认不得的值按 `fallback`。
    convenience init(_ key: String, default fallback: Value, store: UserDefaults) {
        self.init(store: store, read: { store.string(forKey: key).flatMap(Value.init(rawValue:)) ?? fallback },
                  write: { store.set($0.rawValue, forKey: key) })
    }
}

extension EnvironmentValues {
    /// 界面读写偏好用的那份存储。测试与画廊注入一次性的，要和 `.defaultAppStorage` 一起换（用 `preferencesStore(_:)`）。
    @Entry var preferencesStore: UserDefaults = .standard
}

extension View {
    func preferencesStore(_ store: UserDefaults) -> some View {
        defaultAppStorage(store).environment(\.preferencesStore, store)
    }
}
