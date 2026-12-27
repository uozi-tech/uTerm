import AppKit
import SwiftData
import XCTest
@testable import uTerm

/// 欢迎窗口各页的测试夹具：内存库里的一批主机，加一扇屏外窗口。
@MainActor
enum WelcomeFixture {
    /// 上下文不留住容器，容器先走上下文就悬空了。
    private static var containers: [ModelContainer] = []

    static func context(hosts: [ServerProfile] = [], groups: [String] = []) throws -> ModelContext {
        let container = try ModelContainer(for: Schema(ModelRegistry.types),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        containers.append(container)
        let context = container.mainContext
        for (index, name) in groups.enumerated() {
            context.insert(ServerGroup(name: name, colorHex: ServerGroup.palette[index % ServerGroup.palette.count], sortOrder: index))
        }
        hosts.forEach(context.insert)
        try context.save()
        return context
    }

    static func model(hosts: [ServerProfile] = [], groups: [String] = [], pane: WelcomePane = .hosts) throws -> WelcomeModel {
        WelcomeModel(context: try context(hosts: hosts, groups: groups), pane: pane)
    }

    static func model(hosts count: Int, groups: Int = 0) throws -> WelcomeModel {
        try model(hosts: WelcomeServerListCostTests.makeProfiles(count: count, groups: groups), groups: WelcomeServerListCostTests.groupNames(groups))
    }

    /// 屏外窗口，用例结束时拆掉。
    static func mount(_ view: NSView, size: NSSize, _ test: XCTestCase) -> NSWindow {
        let rect = NSRect(origin: .zero, size: size)
        let root = NSView(frame: rect)
        view.frame = rect
        view.autoresizingMask = [.width, .height]
        view.translatesAutoresizingMaskIntoConstraints = true
        root.addSubview(view)
        let window = ProbeWindow.make(contentRect: rect, styleMask: [.titled], contentView: root, key: true, placement: .offScreen)
        test.addTeardownBlock { @MainActor in
            window.contentView = NSView()
            window.orderOut(nil)
        }
        settle(window)
        return window
    }

    /// 观察到的变化推到下一轮才刷新，跑几轮再布局。
    static func settle(_ window: NSWindow) {
        for _ in 0..<6 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        window.displayIfNeeded()
    }

    static func views<View: NSView>(_ type: View.Type, in root: NSView) -> [View] {
        DropLayerTesting.descendants(of: root).compactMap { $0 as? View }
    }

    /// 看得见的主机行，从上到下。
    static func rows(in root: NSView) -> [ServerRow] {
        views(ServerRow.self, in: root).filter { !$0.isHiddenOrHasHiddenAncestor && $0.window != nil }
            .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
    }

    static func mouse(_ type: NSEvent.EventType, _ view: NSView, clickCount: Int = 1, dx: CGFloat = 0) throws -> NSEvent {
        let point = view.convert(NSPoint(x: view.bounds.midX + dx, y: view.bounds.midY), to: nil)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clickCount, pressure: 1))
    }

    static func key(_ code: UInt16, _ characters: String = "", _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }
}
