import UDesignKit
import SwiftUI

/// Shell 视图：每台一个迷你终端窗格的网格。N≤3 → N 列；N≥4 → 2 列。
/// 同一条命令在各台并行下发，窗格各自独立展示输出 + 退出码。
struct ParallelShellGrid: View {
    let states: [ParallelServerState]
    /// 某台「主机指纹未信任」时，用户点窗格内「信任并重试」的回调（serverID）。
    var onTrustAndRetry: (UUID) -> Void = { _ in }

    private var columns: Int { states.count <= 3 ? max(1, states.count) : 2 }

    var body: some View {
        GeometryReader { geo in
            let cols = columns
            let rows = Int(ceil(Double(states.count) / Double(cols)))
            let cellW = geo.size.width / CGFloat(cols)
            let cellH = rows > 0 ? geo.size.height / CGFloat(rows) : geo.size.height
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: cols), spacing: 0) {
                ForEach(Array(states.enumerated()), id: \.element.id) { index, state in
                    ParallelShellPane(state: state,
                                      edgeRight: index % cols != cols - 1,
                                      edgeBottom: index < states.count - cols,
                                      onTrustAndRetry: onTrustAndRetry)
                        .frame(width: cellW, height: cellH)
                }
            }
        }
        .background(ParTermSurface.bg)
    }
}

/// 单台迷你终端窗格：顶部 2px 状态色条 + header（状态点 / 名 / endpoint / 退出码或运行中）
/// + 等宽逐行输出。
struct ParallelShellPane: View {
    let state: ParallelServerState
    let edgeRight: Bool
    let edgeBottom: Bool
    var onTrustAndRetry: (UUID) -> Void = { _ in }

    private var running: Bool { state.status == .running }
    private var failed: Bool { state.status == .failed }
    private var stateTint: Color {
        running ? UD.accentInk : (failed ? UD.danger : UD.success)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            body_
        }
        // 运行中顶条用淡化强调色，完成后才满饱和（对齐原型「运行=淡条 / 完成=实条」层次）。
        .overlay(alignment: .top) { Rectangle().fill(running ? stateTint.opacity(0.6) : stateTint).frame(height: 2) }
        .overlay(alignment: .trailing) { if edgeRight { Rectangle().fill(UD.border).frame(width: 1) } }
        .overlay(alignment: .bottom) { if edgeBottom { Rectangle().fill(UD.border).frame(height: 1) } }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle().fill(stateTint).frame(width: 7, height: 7)
            Text(state.name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(UD.text)
                .lineLimit(1)
            Text(state.endpointDisplay)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(UD.text4)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if running {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10)
                    Text("运行中").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(UD.text3)
                }
            } else {
                // 有单条退出码（非 AI / AI 带初始命令）就显退出码；intent-only AI 无单一退出码 → 显成功/失败。
                Text(state.exitCode.map { String(localized: "退出码 \(String($0)) · \(durationText)") }
                     ?? (failed ? String(localized: "失败 · \(durationText)", comment: "并行执行：单台结果 · 耗时")
                                : String(localized: "成功 · \(durationText)", comment: "并行执行：单台结果 · 耗时")))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(failed ? UD.danger : UD.text4)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(UD.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1) }
    }

    @ViewBuilder
    private var body_: some View {
        if case .hostKeyUntrusted(let challenge) = state.failure {
            // 主机指纹未信任：命令没跑起来，只有一两行，下面接指纹卡 +「信任并重试」。
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ParallelOutputView(lines: state.lines, sizing: .fitsContent)
                    HostKeyRetryCard(challenge: challenge) { onTrustAndRetry(state.id) }
                }
                .padding(EdgeInsets(top: 8, leading: 11, bottom: 8, trailing: 11))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ParallelOutputView(lines: state.lines, showsCaret: running, sizing: .scrolls,
                               inset: NSSize(width: 11, height: 8))
        }
    }

    private var durationText: String {
        guard let ms = state.durationMs else { return UFormat.placeholder }
        return UFormat.duration(milliseconds: Double(ms))
    }
}
