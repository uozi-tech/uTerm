import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 同一屏里的转圈要同步：先后出现、滚走再回来、重画之后，角度都一样。
@MainActor
final class SpinnerPhaseTests: XCTestCase {
    /// 此刻转到第几圈的哪里（0..<1）。
    private func phase(of view: NSView, at now: CFTimeInterval) throws -> Double {
        let (layer, spin) = try XCTUnwrap(spinning(in: try XCTUnwrap(view.layer)))
        let elapsed = try XCTUnwrap(layer.superlayer).convertTime(now, from: nil) - spin.beginTime
        XCTAssertGreaterThan(spin.beginTime, 0, "没有对齐：从加上去那一刻开始转")
        return (elapsed / spin.duration).truncatingRemainder(dividingBy: 1)
    }

    private func spinning(in layer: CALayer) -> (CALayer, CAAnimation)? {
        for key in layer.animationKeys() ?? [] {
            if let group = layer.animation(forKey: key) as? CAAnimationGroup,
               group.animations?.contains(where: { ($0 as? CABasicAnimation)?.keyPath == "transform.rotation.z" }) == true { return (layer, group) }
        }
        return layer.sublayers?.lazy.compactMap { self.spinning(in: $0) }.first
    }

    private func assertInPhase(_ views: [NSView], _ what: String, line: UInt = #line) throws {
        let now = CACurrentMediaTime(), phases = try views.map { try phase(of: $0, at: now) }
        for phase in phases {
            let gap = abs(phase - phases[0])
            XCTAssertLessThan(min(gap, 1 - gap), 0.001, "\(what)：\(phases)", line: line)
        }
    }

    func testSpinnersTurnTogether() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        root.wantsLayer = true
        window.contentView = root
        window.orderBack(nil)
        var views: [NSHostingView<AgentStatusIcon>] = []
        for index in 0..<3 {
            let view = NSHostingView(rootView: AgentStatusIcon(status: .running))
            view.frame = NSRect(x: index * 40, y: 0, width: 20, height: 20)
            root.addSubview(view)
            view.layoutSubtreeIfNeeded()
            views.append(view)
            try await Task.sleep(for: .milliseconds(130))
        }
        try assertInPhase(views, "先后出现")

        views[1].removeFromSuperview() // 滚走，过一会儿滚回来。
        try await Task.sleep(for: .milliseconds(170))
        root.addSubview(views[1])
        views[1].layoutSubtreeIfNeeded()
        try assertInPhase(views, "滚走再回来")

        views[2].rootView = AgentStatusIcon(status: .completed)
        views[2].layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(70))
        views[2].rootView = AgentStatusIcon(status: .running)
        views[2].layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        try assertInPhase(views, "换过状态再转")
    }

    func testTurnsStartOnTheSharedClock() {
        for now in [0.3, 12.34, 98_765.4321] {
            let start = CAMotionView.turnStart(before: now, duration: 0.9)
            XCTAssertLessThanOrEqual(start, now)
            XCTAssertNotEqual(start, 0)
        }
        XCTAssertEqual(CAMotionView.turnStart(before: 10, duration: 0.9), 9.9, accuracy: 0.0001)
    }
}
