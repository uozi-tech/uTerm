import SwiftUI

/// Agent 命令卡片（移动端）：待确认、运行中的命令（头部 → `$ command` → 运行 / 跳过）。结束了的是对话文档里的一行
/// （`AgentChatFeed.item(for:)`）。
struct MToolCall: View {
    enum Status: Equatable {
        case pending
        case running
    }

    var label: String = String(localized: "运行命令")
    let command: String
    var status: Status = .pending
    /// 待确认态审批是否可点：仅在状态机真正「等待批准」时为 true——流式仍在进行（卡片虽已
    /// 渲染成 pending）时为 false，避免用户在流未结束时点「运行」触发状态机重入。
    var approvalEnabled: Bool = true
    var onRun: () -> Void = {}
    var onSkip: () -> Void = {}

    private var isRunning: Bool { status == .running }
    /// 审批按钮禁用：执行中，或调用方尚未进入「等待批准」。
    private var approvalsDisabled: Bool { isRunning || !approvalEnabled }

    private var statusText: String {
        switch status {
        case .pending: return String(localized: "待确认")
        case .running: return String(localized: "运行中", comment: "工具调用状态")
        }
    }
    /// 与底部「运行 / 跳过」钮同心：钮距卡片底边 8pt。
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: MRadius.concentric(MRadius.sm, inset: 8), style: .continuous)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            commandRow
            actions
        }
        .background { shape.fill(M.panel) }
        .clipShape(shape)
        .overlay { shape.strokeBorder(M.border, lineWidth: 1) }
        .padding(.vertical, 6)
    }

    private var header: some View {
        HStack(spacing: 7) {
            MIcon(name: "cmd", size: 12, color: M.text3)
            Text(label)
                .font(M.sans(11.5)).foregroundStyle(M.text2).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                Circle().fill(M.accentInk).frame(width: 5, height: 5)
                Text(statusText).font(M.sans(10.5)).foregroundStyle(M.text4)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(M.divider).frame(height: 1) }
    }

    private var commandRow: some View {
        HStack(alignment: .top, spacing: 7) {
            Text("$").foregroundStyle(M.accentInk)
            Text(command)
                .foregroundStyle(M.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .font(M.mono(12))
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        // 卡片内不再垫一块更亮的底：与头部之间已有 hairline（「线或底色差，二选一」）。
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button(action: onRun) {
                HStack(spacing: 6) {
                    if isRunning {
                        ProgressView().controlSize(.small).scaleEffect(0.8).frame(width: 14, height: 14)
                        Text("运行中").font(M.sans(12.5, weight: .semibold)).foregroundStyle(M.text3)
                    } else {
                        MIcon(name: "run", size: 11, color: approvalsDisabled ? M.text4 : M.actionInk)
                        Text("运行").font(M.sans(12.5, weight: .semibold))
                            .foregroundStyle(approvalsDisabled ? M.text4 : M.actionInk)
                    }
                }
                .padding(.horizontal, 14).frame(height: 34)
                .background {
                    RoundedRectangle(cornerRadius: MRadius.sm)
                        .fill(approvalsDisabled ? M.actionFillDisabled : M.actionFill)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(MPressStyle())
            .disabled(approvalsDisabled)

            Button(action: onSkip) {
                Text("跳过").font(M.sans(12.5)).foregroundStyle(approvalsDisabled ? M.text4 : M.text3)
                    .padding(.horizontal, 14).frame(height: 34)
                    .background { RoundedRectangle(cornerRadius: MRadius.sm).fill(M.button) }
                    .contentShape(Rectangle())
            }
            .buttonStyle(MPressStyle())
            .disabled(approvalsDisabled)

            Spacer(minLength: 0)

            Text(isRunning ? "命令运行中" : "运行前会请求确认")
                .font(M.sans(10)).foregroundStyle(M.text4)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .overlay(alignment: .top) { Rectangle().fill(M.divider).frame(height: 1) }
    }
}
