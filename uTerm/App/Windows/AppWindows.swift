import AppKit
import SwiftUI

/// 一种窗口：标题、初始大小、内容怎么建。登记在 `AppController+Windows.swift`。
struct AppWindowKind {
    /// 单实例窗口就是它的 id（`"welcome"`、`"settings"`…），多实例的是身份类型名（`"TerminalWindowID"`）。
    /// 记住位置的键、系统恢复窗口时的标识都由它来，**已有的值不要改**。
    let id: String
    /// 建好时的标题，之后由内容自己改（`WorkspaceWindowChrome` / `WindowTitleBinding`）。
    let title: String
    /// 内容区大小；内容的最小尺寸更大时以最小尺寸为准。
    var size = CGSize(width: 900, height: 450)
    /// 系统开着「重新打开窗口」时，下次启动把它开回来。会话由 holder 接回的窗口（终端、Code）不要：系统还原的身份可能已经没有会话。
    var isRestorable = true
    /// 窗口大小跟着内容走，用户不能拖。
    var fitsContent = false
    /// 单实例窗口。欢迎窗是主窗口，其余全屏时作辅助窗口叠在上面；都不进系统的窗口列表（菜单里有固定的一项）。
    fileprivate(set) var isSingle = false
}

/// 创建并持有 App 的全部普通窗口。同一个身份只开一扇：再开就把那扇带到前台。
///
/// 面板（配对审批、授权框、指示条等 `NSPanel`）不在这里，各自管自己。
@MainActor
final class AppWindows: NSObject {
    static let shared = AppWindows()

    /// 第一扇窗口上屏之前调用一次，见 `AppController.startForegroundServices`。
    var onFirstWindow: (() -> Void)?

    private struct Key: Hashable {
        let kind: String
        let value: AnyHashable
    }

    private struct Registration {
        let kind: AppWindowKind
        let makeContent: (AnyHashable, AppWindowState) -> AnyView
        let encode: (AnyHashable) -> Data?
        let decode: (Data) -> AnyHashable?
        /// 窗口建好、还没上屏。
        let onOpen: ((AnyHashable, NSWindow) -> Void)?
    }

    private var registrations: [String: Registration] = [:]
    /// 按登记先后，「窗口」菜单照这个顺序列。
    private(set) var singleWindowKinds: [AppWindowKind] = []
    private var controllers: [Key: AppWindowController] = [:]

    // MARK: - 登记

    /// 单实例窗口。
    func register(_ kind: AppWindowKind, @ViewBuilder content: @escaping (AppWindowState) -> some View) {
        var kind = kind
        kind.isSingle = true
        singleWindowKinds.append(kind)
        registrations[kind.id] = Registration(
            kind: kind, makeContent: { _, state in AnyView(content(state)) },
            encode: { _ in Data() }, decode: { [id = kind.id] _ in AnyHashable(id) }, onOpen: nil)
    }

    /// 多实例窗口，`Value` 是它的身份。
    func register<Value: Codable & Hashable>(
        _ type: Value.Type, _ kind: AppWindowKind, onOpen: ((Value, NSWindow) -> Void)? = nil,
        @ViewBuilder content: @escaping (Value, AppWindowState) -> some View
    ) {
        registrations[kind.id] = Registration(
            kind: kind,
            makeContent: { value, state in
                if let value = value.base as? Value { AnyView(content(value, state)) } else { AnyView(EmptyView()) }
            },
            encode: { ($0.base as? Value).flatMap { try? JSONEncoder().encode($0) } },
            decode: { data in (try? JSONDecoder().decode(Value.self, from: data)).map(AnyHashable.init) },
            onOpen: onOpen.map { onOpen in { value, window in
                if let value = value.base as? Value { onOpen(value, window) }
            } })
    }

    static func kindID<Value>(for type: Value.Type) -> String { String(describing: type) }

    // MARK: - 开关

    func open(id: String) { open(kind: id, value: AnyHashable(id)) }

    func open<Value: Codable & Hashable>(_ value: Value) {
        open(kind: Self.kindID(for: Value.self), value: AnyHashable(value))
    }

    func close(id: String) {
        controllers[Key(kind: id, value: AnyHashable(id))]?.window?.close()
    }

    /// 开着的窗口（含最小化、转入后台时藏起来的）。
    var isEmpty: Bool { controllers.isEmpty }

    func window(id: String) -> NSWindow? { controllers[Key(kind: id, value: AnyHashable(id))]?.window }

    func window<Value: Codable & Hashable>(for value: Value) -> NSWindow? {
        controllers[Key(kind: Self.kindID(for: Value.self), value: AnyHashable(value))]?.window
    }

    private func open(kind: String, value: AnyHashable) {
        let window: NSWindow?
        if let existing = controllers[Key(kind: kind, value: value)] {
            window = existing.window
        } else {
            window = make(kind: kind, value: value)?.window
        }
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    private func make(kind: String, value: AnyHashable) -> AppWindowController? {
        guard let registration = registrations[kind] else {
            assertionFailure("没有登记的窗口：\(kind)")
            return nil
        }
        onFirstWindow?()
        onFirstWindow = nil
        let key = Key(kind: kind, value: value)
        let siblings = controllers.filter { $0.key.kind == kind }.values
        let slot = (1...).first { slot in !siblings.contains { $0.slot == slot } } ?? 1
        let controller = AppWindowController(
            kind: registration.kind, slot: slot,
            neighbor: siblings.compactMap(\.window).first { $0.isMainWindow } ?? siblings.first?.window,
            restoration: registration.encode(value)
        ) { registration.makeContent(value, $0) }
        controller.onClose = { [weak self] in self?.controllers[key] = nil }
        controllers[key] = controller
        if let window = controller.window { registration.onOpen?(value, window) }
        return controller
    }
}

/// 系统开着「重新打开窗口」时，把上次的窗口开回来。
extension AppWindows: NSWindowRestoration {
    static func restoreWindow(
        withIdentifier identifier: NSUserInterfaceItemIdentifier, state: NSCoder,
        completionHandler: @escaping (NSWindow?, (any Error)?) -> Void
    ) {
        completionHandler(shared.restore(kind: identifier.rawValue, state: state), nil)
    }

    private func restore(kind: String, state: NSCoder) -> NSWindow? {
        // 后台唤起时没有人在看；测试宿主和正式版共用一份状态，也不接。
        guard !BackgroundLaunchMode.shouldStartHidden, !BackgroundLaunchMode.isRunningInTestHost,
              let registration = registrations[kind], registration.kind.isRestorable,
              let data = state.decodeObject(of: NSData.self, forKey: AppWindowController.restorationKey) as Data?,
              let value = registration.decode(data) else { return nil }
        return controllers[Key(kind: kind, value: value)]?.window ?? make(kind: kind, value: value)?.window
    }
}

/// 开窗口的入口，视图里写 `private let openWindow = AppWindowOpener()`，用法和 SwiftUI 的 `openWindow` 一样。
struct AppWindowOpener {
    @MainActor func callAsFunction(id: String) { AppWindows.shared.open(id: id) }
    @MainActor func callAsFunction<Value: Codable & Hashable>(value: Value) { AppWindows.shared.open(value) }
}

extension EnvironmentValues {
    /// 关掉所在的窗口（弹窗里关弹窗仍用 `dismiss`）。
    @Entry var closeWindow: @MainActor () -> Void = {}
}
