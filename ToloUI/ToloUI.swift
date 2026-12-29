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
    let container: NSView = { let view = NSView(); view.wantsLayer = true; return view }()
    private var ui: OpaquePointer?
    private var owner: NSXPCConnection?
    private var saving: [@Sendable () -> Void] = []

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
        all["params"] = (all["params"] as? [String: Any] ?? [:]).merging(["origin": all["origin"] ?? ""]) { $1 }
        guard let text = try? JSONSerialization.data(withJSONObject: all) else { return }
        var view: UnsafeMutableRawPointer?
        ui = toloui_open(String(decoding: text, as: UTF8.self), { context, id, name, data in
            // 在界面自己的线程上来的。
            guard let context, let name else { return }
            let interface = Unmanaged<Interface>.fromOpaque(context).takeUnretainedValue(), asked = String(cString: name), data = data.map { String(cString: $0) } ?? "null"
            Task { @MainActor in interface.asked(id, asked, data) }
        }, Unmanaged.passRetained(self).toOpaque(), &view) // 界面一直在，直到进程结束；uTerm 先走了也不能放掉。
        guard ui != nil, let view else {
            FileHandle.standardError.write(Data("ToloUI: 界面没有起来\n".utf8))
            exit(1) // uTerm 看到扩展退出，会重试，再不行就说明。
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

    private func asked(_ id: UInt64, _ name: String, _ data: String) {
        if name == "saved" {
            answer(id, nil)
            saving.forEach { $0() }
            saving = []
            return
        }
        guard let owner = owner?.remoteObjectProxyWithErrorHandler({ _ in Task { @MainActor in self.answer(id, nil) } }) as? ToloUIOwner else { return answer(id, nil) }
        if name == "signIn" { return owner.signIn { cookie in Task { @MainActor in self.answer(id, cookie) } } }
        owner.call(name, data: Data(data.utf8)) { done in Task { @MainActor in self.answer(id, done) } }
    }

    private func answer(_ id: UInt64, _ value: Any?) {
        guard let ui else { return }
        let text = value.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }.map { String(decoding: $0, as: UTF8.self) }
        toloui_answer(ui, id, text)
    }

    fileprivate func set(_ name: String, _ value: String?) { if let ui { toloui_set(ui, name, value) } }

    fileprivate func openSession(_ id: String) { send("openSession", ["id": id]) }
    fileprivate func openDirectory(_ path: String) { send("openDirectory", ["path": path]) }

    fileprivate func tell(_ event: String, _ data: Data) { if let ui { toloui_send(ui, event, String(decoding: data, as: UTF8.self)) } }
    fileprivate func showServers(_ list: Data) { if let ui { toloui_send(ui, "servers", String(decoding: list, as: UTF8.self)) } }

    private func send(_ name: String, _ values: [String: String]) {
        guard let ui, let text = try? JSONSerialization.data(withJSONObject: values) else { return }
        toloui_send(ui, name, String(decoding: text, as: UTF8.self))
    }

    fileprivate func save(_ reply: @escaping @Sendable () -> Void) {
        guard let ui else { return reply() }
        saving.append(reply)
        toloui_send(ui, "save", "null")
    }
}

extension Interface {
    /// 缩小了画一遍，只有一种颜色就是空白。
    fileprivate var isDrawn: Bool {
        let size = container.bounds.size, side = 96
        guard ui != nil, let layer = container.layer, size.width > 1, size.height > 1,
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let pixels = context.data else { return false }
        context.scaleBy(x: CGFloat(side) / size.width, y: CGFloat(side) / size.height)
        layer.render(in: context)
        let all = UnsafeBufferPointer(start: pixels.assumingMemoryBound(to: UInt32.self), count: side * side)
        return all.contains { $0 != all[0] }
    }
}

#if DEBUG
/// 自检：和真的按键走同一条路。只有给自检编的才带（scripts/build-tolo-ui.sh，TOLO_UI_CHECK=1）。
extension Interface {
    fileprivate func inspect(typing text: String?, sends: Bool) -> (Bool, Int, Data?) {
        var didType = false
        if let text, let field = Self.field(in: container), let window = field.window, window.makeFirstResponder(field), let input = field as? NSTextInputClient {
            input.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            didType = true
            if sends { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                    characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) { NSApp.sendEvent(event) }
                }
            } }
        }
        let size = container.bounds.size
        guard let layer = container.layer, size.width > 1, size.height > 1,
              let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: Int(size.width) * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let pixels = context.data else { return (didType, 0, nil) }
        if container.isFlipped { context.translateBy(x: 0, y: size.height); context.scaleBy(x: 1, y: -1) }
        layer.render(in: context)
        let all = UnsafeBufferPointer(start: pixels.assumingMemoryBound(to: UInt32.self), count: Int(size.width) * Int(size.height))
        return (didType, Set(all).count, context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) })
    }

    /// 输入框里的字。没有光标时是画上去的，从读屏那边取。
    fileprivate var typed: String { (Self.field(in: container) as? NSTextView).map(\.string).flatMap { $0.isEmpty ? nil : $0 } ?? Self.values(container, 0).joined(separator: "|") }

    private static func values(_ element: Any, _ depth: Int) -> [String] {
        guard depth < 26, let element = element as? NSAccessibilityProtocol else { return [] }
        let own = element.accessibilityRole() == .textArea || element.accessibilityRole() == .textField ? element.accessibilityValue() as? String : nil
        return (own.map { $0.isEmpty ? [] : [$0] } ?? []) + (element.accessibilityChildren() ?? []).flatMap { values($0, depth + 1) }
    }

    fileprivate func press(_ label: String?) -> (Bool, [String], [String]) {
        let buttons: Set<NSAccessibility.Role> = [.button, .menuItem, .checkBox, .popUpButton, .menuButton, .radioButton, .link]
        var texts: [String] = [], pressable: [(String, any NSAccessibilityProtocol)] = []
        func walk(_ element: Any, _ depth: Int) {
            guard depth < 40, let element = element as? NSAccessibilityProtocol else { return }
            let name = element.accessibilityLabel() ?? "", value = element.accessibilityValue() as? String ?? ""
            for text in Set([name, value]) where !text.isEmpty { texts.append(text) }
            if let role = element.accessibilityRole(), buttons.contains(role), !name.isEmpty, element.isAccessibilityEnabled() { pressable.append((name, element)) }
            for child in element.accessibilityChildren() ?? [] { walk(child, depth + 1) }
        }
        // 弹出的菜单、对话框在后面，先按它们的。
        walk(container, 0)
        for window in NSApp.windows where window.isVisible && window !== container.window { if let view = window.contentView { walk(view, 0) } }
        let hit = label.flatMap { label in pressable.last { $0.0 == label } }
        return (hit?.1.accessibilityPerformPress() ?? false, texts, pressable.map(\.0))
    }

    private static func field(in view: NSView) -> NSView? {
        if view is NSTextView, !view.isHiddenOrHasHiddenAncestor { return view }
        for child in view.subviews { if let found = field(in: child) { return found } }
        return nil
    }
}
#endif

/// XPC 从别的线程来。
private nonisolated final class Incoming: NSObject, ToloUIRemote, Sendable {
    private let interface: Interface
    init(interface: Interface) { self.interface = interface }
    func start(options: Data) { Task { @MainActor in interface.start(options) } }
    func set(_ name: String, value: String?) { Task { @MainActor in interface.set(name, value) } }
    func openSession(_ id: String) { Task { @MainActor in interface.openSession(id) } }
    func openDirectory(_ path: String) { Task { @MainActor in interface.openDirectory(path) } }
    func tell(_ event: String, data: Data) { Task { @MainActor in interface.tell(event, data) } }
    func showServers(_ list: Data) { Task { @MainActor in interface.showServers(list) } }
    func save(reply: @escaping @Sendable () -> Void) { Task { @MainActor in interface.save(reply) } }
    func location(reply: @escaping @Sendable (String) -> Void) { reply(Bundle.main.bundlePath) }
    func isDrawn(reply: @escaping @Sendable (Bool) -> Void) { Task { @MainActor in reply(interface.isDrawn) } }
    #if DEBUG
    func inspect(typing text: String?, sends: Bool, reply: @escaping @Sendable (Bool, Int, Data?, String) -> Void) {
        Task { @MainActor in
            let (didType, colors, picture) = interface.inspect(typing: text, sends: sends)
            reply(didType, colors, picture, interface.typed)
        }
    }
    func press(_ label: String?, reply: @escaping @Sendable (Bool, [String], [String]) -> Void) { Task { @MainActor in let found = interface.press(label); reply(found.0, found.1, found.2) } }
    #endif
}
