import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 大屏并行执行：一页四格一起刷输出时主线程忙多少。读数是主线程 CPU 时间占墙钟的比例，含写入、排版、贴底、提交。
@MainActor
final class ParallelGridStreamProbeTests: XCTestCase {

    @Observable final class Store { var states: [PServerState] = [] }

    private struct Grid: View {
        let store: Store
        var body: some View {
            VStack(spacing: 10) {
                ForEach(0..<2, id: \.self) { row in
                    HStack(spacing: 10) {
                        ForEach(0..<2, id: \.self) { column in
                            ParShellPane(state: store.states[row * 2 + column], accent: .blue, fillsCell: true) {}
                        }
                    }
                }
            }
            .padding(10)
        }
    }

    func testFourPanesStreaming() async throws {
        defer { MobileProbeWindow.closeAll() }
        for backlog in [0, 1_200] {
            let store = Store()
            store.states = (0..<4).map { index in
                PServerState(id: UUID(), name: "web-\(index)", endpoint: "ops@10.0.0.\(index):22",
                             endpointDisplay: "ops@10.0.0.\(index)")
            }
            func lines(_ count: Int, _ from: Int) -> [PLine] {
                (from..<(from + count)).map { PLine(kind: .out, text: "Dec 22 10:\($0 % 60) web-01 nginx[\($0)]: GET /api/v1/items/\($0) 200 0.0\($0 % 10)s") }
            }
            for index in 0..<4 { store.states[index].lines = lines(backlog, 0) }
            let rig = MobileProbeRig(label: "par-grid-\(backlog)", size: CGSize(width: 1000, height: 700))
            rig.mount(Grid(store: store))
            try await Task.sleep(for: .milliseconds(500))
            let wall = CACurrentMediaTime()
            let cpu = ProbeMetrics.threadCPUSeconds()
            var next = backlog
            while CACurrentMediaTime() - wall < 4 {
                for index in 0..<4 { store.states[index].lines += lines(2, next) }
                next += 2
                try await Task.sleep(for: .milliseconds(16))
            }
            let busy = (ProbeMetrics.threadCPUSeconds() - cpu) / (CACurrentMediaTime() - wall) * 100
            print(String(format: "[par-grid] panes=4 backlog=%d lines/pane=%d main-thread=%.0f%%", backlog, next, busy))
            await rig.close()
        }
    }
}
