import SwiftUI
import UDesignKit

private let style = AgentTranscriptStyle.platform

/// 一个后台命令、工作流：命令、什么时候开始、跑了多久、最近的输出。
struct AgentRunOutputView: View {
    let run: AgentRun
    let model: AgentRunOutputModel
    let state: AgentProcessState


    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Text(verbatim: facts).lineLimit(2)
                if run.startedAt != nil { AgentElapsed(start: run.startedAt, end: run.status.isActive ? nil : run.completedAt ?? run.startedAt, size: 11.5) }
            }
            .font(style.font(12)).foregroundStyle(UD.text3)
            AgentRunCommandText(model: model, state: state)
            if !run.summary.isEmpty { Text(verbatim: run.summary).font(style.font(12)).foregroundStyle(run.status == .failed ? UD.danger : UD.text2).textSelection(.enabled) }
            AgentRunOutputBody(model: model)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var facts: String {
        let start = run.startedAt.map { date in
            let time = date.formatted(Calendar.current.isDateInToday(date) ? .dateTime.hour().minute() : .dateTime.month().day().hour().minute())
            return String(localized: "开始于 \(time)", comment: "右侧面板里的后台命令；占位是时间")
        }
        return [run.status.label, start].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct AgentRunCommandText: View {
    let model: AgentRunOutputModel
    let state: AgentProcessState

    var body: some View {
        if let command = model.command {
            AgentStepText(id: "output.command", text: command, state: state)
                .padding(.horizontal, 10).padding(.vertical, 3)
                .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(UD.border, lineWidth: 1) }
        }
    }
}

/// 输出来得勤，单独一块：来了新的只重画这里。
private struct AgentRunOutputBody: View {
    let model: AgentRunOutputModel

    var body: some View {
        switch model.output {
        case .loading: note(String(localized: "正在读取…"))
        case .empty: note(String(localized: "还没有输出", comment: "右侧面板里的后台命令"))
        case .unavailable(let why): note(why)
        case .text(let text, let isClipped):
            VStack(alignment: .leading, spacing: 6) {
                if isClipped { note(String(localized: "只显示最后一段输出", comment: "右侧面板里的后台命令：输出太长")) }
                Text(verbatim: text)
                    .font(.scaledSystem(size: 11 + style.textBump, design: .monospaced)).foregroundStyle(UD.text2)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func note(_ text: String) -> some View { Text(verbatim: text).font(style.font(12)).foregroundStyle(UD.text3) }
}
