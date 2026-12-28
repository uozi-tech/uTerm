import AppKit
import ExtensionFoundation
import ExtensionKit
import SwiftUI

/// tolo 的原生界面，跑在自己的进程里，画面由系统放进 uTerm 的窗口（docs/tolo-native-plan.md）。
/// 这里只把 `libtoloui`（tolo 的 `client/embed`）的视图交出去，再和 uTerm 传几句话。
@main
struct ToloUI: AppExtension {
    var configuration: AppExtensionSceneConfiguration { AppExtensionSceneConfiguration(ToloScene()) }
}

struct ToloScene: AppExtensionScene {
    private let interface = Interface()

    var body: some AppExtensionScene {
        PrimitiveAppExtensionScene(id: "main") { InterfaceView(interface: interface).ignoresSafeArea() } onConnection: { interface.accept($0) }
    }
}

private struct InterfaceView: NSViewRepresentable {
    let interface: Interface
    func makeNSView(context: Context) -> NSView { interface.container }
    func updateNSView(_ view: NSView, context: Context) {}
}

@MainActor
final class Interface: NSObject {
    let container = NSView()
    private var ui: OpaquePointer?
    private var owner: NSXPCConnection?

    /// 系统在哪个线程上调没有说；要在主线程做的先排上，`start` 排在它后面。
    nonisolated func accept(_ connection: NSXPCConnection) -> Bool {
        nonisolated(unsafe) let connection = connection
        connection.exportedInterface = NSXPCInterface(with: ToloUIRemote.self)
        connection.exportedObject = Incoming(interface: self)
        connection.remoteObjectInterface = NSXPCInterface(with: ToloUIOwner.self)
        Task { @MainActor in owner = connection }
        connection.resume()
        return true
    }

    fileprivate func start(_ options: Data) {
        guard ui == nil, var all = try? JSONSerialization.jsonObject(with: options) as? [String: Any], let resources = Bundle.main.resourceURL else { return }
        let data = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Tolo")
        try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        all["resources"] = resources.appending(path: "tolo").path
        all["data"] = data.path
        all["params"] = ["origin": all["origin"]]
        guard let text = try? JSONSerialization.data(withJSONObject: all) else { return }
        var view: UnsafeMutableRawPointer?
        ui = toloui_open(String(decoding: text, as: UTF8.self), { context, id, name, _ in
            // 在界面自己的线程上来的。
            guard let context, let name else { return }
            let interface = Unmanaged<Interface>.fromOpaque(context).takeUnretainedValue(), asked = String(cString: name)
            Task { @MainActor in interface.asked(id, asked) }
        }, Unmanaged.passUnretained(self).toOpaque(), &view)
        guard ui != nil, let view else {
            FileHandle.standardError.write(Data("ToloUI: 界面没有起来\n".utf8))
            exit(1) // uTerm 看到扩展退出，会重试或改用网页。
        }
        let shown = Unmanaged<NSView>.fromOpaque(view).takeUnretainedValue()
        shown.frame = container.bounds
        shown.autoresizingMask = [.width, .height]
        container.addSubview(shown)
        // 焦点在这里时，键盘事件由系统直接送进这个进程，uTerm 看不到：它的快捷键在交给界面之前先挑出来。
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let keys = event.charactersIgnoringModifiers, ToloShortcut.owner(keys, event.modifierFlags) == .uTerm,
                  let owner = self.owner?.remoteObjectProxyWithErrorHandler({ _ in }) as? ToloUIOwner else { return event }
            owner.pressed(keys, modifiers: event.modifierFlags.rawValue, keyCode: event.keyCode)
            return nil
        }
    }

    private func asked(_ id: UInt64, _ name: String) {
        guard name == "signIn", let owner = owner?.remoteObjectProxyWithErrorHandler({ _ in Task { @MainActor in self.answer(id, nil) } }) as? ToloUIOwner else { return answer(id, nil) }
        owner.signIn { cookie in Task { @MainActor in self.answer(id, cookie) } }
    }

    private func answer(_ id: UInt64, _ value: String?) {
        guard let ui else { return }
        let text = value.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }.map { String(decoding: $0, as: UTF8.self) }
        toloui_answer(ui, id, text)
    }

    fileprivate func set(_ name: String, _ value: String?) { if let ui { toloui_set(ui, name, value) } }

    fileprivate func openSession(_ id: String) {
        guard let ui, let text = try? JSONSerialization.data(withJSONObject: ["id": id]) else { return }
        toloui_send(ui, "openSession", String(decoding: text, as: UTF8.self))
    }
}

/// XPC 从别的线程来。
private nonisolated final class Incoming: NSObject, ToloUIRemote, Sendable {
    private let interface: Interface
    init(interface: Interface) { self.interface = interface }
    func start(options: Data) { Task { @MainActor in interface.start(options) } }
    func set(_ name: String, value: String?) { Task { @MainActor in interface.set(name, value) } }
    func openSession(_ id: String) { Task { @MainActor in interface.openSession(id) } }
}
