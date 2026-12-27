import Foundation
import Observation

/// 内嵌 Tolo 的后台作为一个程序：在不在跑、手上有什么、停下它。设置页用；窗口和登录在 `ToloHost`。
@MainActor
@Observable
final class ToloDaemon {
    /// 手上有什么。
    nonisolated struct Work: Equatable, Sendable, Decodable {
        nonisolated struct Background: Equatable, Sendable, Decodable { var schedules = 0, channels = 0 }
        /// 正在做、等批准的会话。
        var active: [String] = []
        /// 不用人打开就会自己开始的：定时任务、聊天渠道。
        var background = Background()

        var startsByItself: Bool { background.schedules + background.channels > 0 }
    }

    struct Environment {
        var status: @MainActor () async throws -> ToloReport
        var work: @MainActor (ToloLogin.Server) async throws -> Work
        var willStop: @MainActor () -> Void
        var stop: @MainActor (_ uninstalls: Bool) async throws -> Void

        static var live: Environment {
            let client = LocalShellService.shared.client
            return Environment(status: { try await client.toloStatus() }, work: { try await ToloDaemon.fetchWork($0) },
                               willStop: { ToloHost.shared.willStop() }, stop: { try await client.stopTolo(uninstalls: $0) })
        }
    }

    /// uTerm 启动时要不要为定时任务、聊天渠道拉起它。
    static var startsByItself: Bool { UserDefaults.standard.object(forKey: DefaultsKey.toloStartsByItself) as? Bool ?? true }

    static let shared = ToloDaemon(environment: .live)

    private(set) var report = ToloReport()
    /// nil = 在跑，但问不到。
    private(set) var work: Work?
    var isRunning: Bool { report.pid != nil }
    private(set) var isStopping = false
    private(set) var failure: String?
    @ObservationIgnored private let environment: Environment

    init(environment: Environment) { self.environment = environment }

    func refresh() async {
        let report = (try? await environment.status()) ?? ToloReport()
        var work: Work?
        if let server = ToloLogin.Server(report) { work = try? await environment.work(server) }
        if self.report != report { self.report = report }
        if self.work != work { self.work = work }
    }

    /// 要停之前重新看一眼：有会话在做、有定时任务或聊天渠道、问不到时都要先问用户。
    func needsConfirmation() async -> Bool {
        await refresh()
        guard isRunning else { return false }
        guard let work else { return true }
        return !work.active.isEmpty || work.startsByItself
    }

    func stop(uninstalls: Bool = false) async {
        guard !isStopping else { return }
        isStopping = true
        failure = nil
        environment.willStop()
        do { try await environment.stop(uninstalls) } catch { failure = error.localizedDescription }
        isStopping = false
        await refresh()
    }

    /// 设置里那一行说明。
    var detail: String {
        guard isRunning else { return String(localized: "没有在运行", comment: "后台程序的状态") }
        let count = work?.active.count ?? 0
        var lines = [count == 0 ? String(localized: "正在运行，空闲", comment: "后台程序的状态") : String(localized: "正在运行，\(count) 个会话在工作", comment: "后台程序的状态")]
        if work == nil { lines = [String(localized: "正在运行，暂时问不到在做什么", comment: "内嵌 Tolo 后台的状态")] }
        if work?.startsByItself == true { lines.append(String(localized: "有定时任务或聊天渠道开着，空闲时不会退出，约占 170 MB 内存。", comment: "内嵌 Tolo 后台的状态")) }
        if report.isOutdated { lines.append(String(localized: "有新版本，等手上的事做完后自动换上。", comment: "后台程序的状态：App 更新过，旧的后台程序还在忙")) }
        if !report.isDetached { lines.append(String(localized: "强制退出 uTerm 会连它一起结束。请确认「登录项与扩展」里没有关掉 uTerm。")) }
        return lines.joined(separator: "\n")
    }

    /// 停之前的确认框里写的。
    var warning: String {
        var parts = [String(localized: "会话记录都留着，下次打开 Tolo 时接着用。", comment: "停止内嵌 Tolo 后台的确认框")]
        let interrupted = AgentdDaemon.interruptions(work?.active ?? [], bots: [])
        if !interrupted.isEmpty { parts.append(interrupted) }
        if work == nil { parts.append(String(localized: "现在问不到它在做什么，正在进行的会话会中断。", comment: "停止内嵌 Tolo 后台的确认框")) }
        if work?.startsByItself == true { parts.append(String(localized: "停下后，定时任务不会触发，聊天渠道不会回复，直到再打开 Tolo。", comment: "停止内嵌 Tolo 后台的确认框")) }
        return parts.joined(separator: "\n\n")
    }

    private nonisolated static func fetchWork(_ server: ToloLogin.Server) async throws -> Work {
        var request = URLRequest(url: server.origin.appending(path: "/api/auth/local/work"), timeoutInterval: 5)
        request.setValue("Bearer " + server.key, forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Work.self, from: data)
    }
}
