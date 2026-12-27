import Foundation
import Observation

/// 右侧（手机上是弹出的一页）看着的一个后台命令、工作流：命令只找一次，在跑的隔两秒读一次输出的末尾，变了才换。
@MainActor
@Observable
final class AgentRunOutputModel {
    enum Output: Equatable {
        case loading
        /// 还什么都没写。
        case empty
        case text(String, isClipped: Bool)
        /// 拿不到，为什么。
        case unavailable(String)
    }

    private(set) var command: AgentClippedText?
    private(set) var output = Output.loading
    @ObservationIgnored private var record: AgentRunLaunch?
    @ObservationIgnored private var runID: String?
    /// 上次读到的大小和内容：没变就不动界面。
    @ObservationIgnored private var last: (size: UInt64, data: Data)?

    static let interval = Duration.seconds(2)

    init() {}

    /// 画廊、预览用。
    init(command: String, output: Output) {
        self.command = AgentClippedText(command, limit: AgentTranscriptLimits.toolResultCharacters)
        self.output = output
    }

    /// 看着的时候一直跑；`isActive` 为 false 时读一次就完。
    func follow(runID: String, isActive: Bool, tool: AgentHistoryTool, path: String?, provider: (any SFTPProviding)?, interval: Duration = interval) async {
        if self.runID != runID { (self.runID, record, last, command, output) = (runID, nil, nil, nil, .loading) }
        guard tool == .claude else { return output = .unavailable(String(localized: "\(tool.displayName) 不提供后台命令的输出", comment: "右侧面板里的后台命令；占位是编码工具的名字")) }
        guard let provider, let path else { return output = .unavailable(Self.notFound) }
        // 刚派出时记录可能还没写到：多找几次。找一次可能要读几十 MB，不一直找。
        var searches = 0
        repeat {
            do {
                if record == nil && searches < Self.searches || record?.outputPath == nil && searches == 0 {
                    searches += 1
                    record = try await AgentRunLaunch.find(runID: runID, in: path, provider: provider) ?? record
                    if let text = record?.command, !text.isEmpty { command = AgentClippedText(AgentSecretMask.mask(text), limit: AgentTranscriptLimits.toolResultCharacters) }
                }
                if let file = record?.outputPath {
                    await read(file, provider)
                } else if record?.isWorkflow == true {
                    // 工作流做完才写输出。
                    set(isActive ? .empty : .unavailable(Self.gone))
                } else { set(.unavailable(Self.notFound)) }
            } catch {
                if Task.isCancelled { return }
                if last == nil { set(.unavailable(Self.notFound)) }
            }
            guard isActive else { return }
            try? await Task.sleep(for: interval)
        } while !Task.isCancelled
    }

    private func read(_ path: String, _ provider: any SFTPProviding) async {
        let isWorkflow = record?.isWorkflow == true
        guard let tail = try? await provider.readTail(path, maxLength: isWorkflow ? 1024 * 1024 : AgentRunOutputText.bytes) else {
            if !Task.isCancelled, last == nil { set(.unavailable(Self.gone)) }
            return
        }
        if let last, last.size == tail.size, last.data == tail.data { return }
        last = (tail.size, tail.data)
        if isWorkflow, let text = AgentRunOutputText.workflow(tail.data) { return set(text.isEmpty ? .empty : .text(String(text.suffix(AgentRunOutputText.bytes)), isClipped: text.count > AgentRunOutputText.bytes)) }
        let shown = AgentRunOutputText.tail(tail.data, isWhole: UInt64(tail.data.count) >= tail.size)
        set(shown.text.isEmpty ? .empty : .text(shown.text, isClipped: shown.isClipped))
    }

    private func set(_ value: Output) { if output != value { output = value } }

    private static let searches = 5
    private static var gone: String { String(localized: "输出文件已经不在了", comment: "右侧面板里的后台命令：Claude Code 清理掉了") }
    private static var notFound: String { String(localized: "没有在会话记录里找到它的命令和输出", comment: "右侧面板里的后台命令") }
}

extension AgentHistoryModel {
    /// 看这个会话里的一个后台命令、工作流。
    func follow(_ output: AgentRunOutputModel, run: AgentRun, sessionIDs: Set<String>, tool: AgentHistoryTool) async {
        let mine = files.filter { file in sessionIDs.contains { $0.lowercased() == file.sessionID.lowercased() } }.max { $0.modifiedAt < $1.modifiedAt }
        await output.follow(runID: run.id, isActive: run.status.isActive, tool: tool, path: mine?.path, provider: (source(for: .claude) as? ClaudeHistorySource)?.provider)
    }
}
