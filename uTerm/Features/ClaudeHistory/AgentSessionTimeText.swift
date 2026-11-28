import Observation
import SwiftUI

/// 全局共享的相对时间节拍器：整个应用同一时刻最多跑 1 个定时任务，只在有可见行或时间文本订阅时运转。
///
/// 以前每条会话行都各自套一个 `TimelineView`，滚动 100 行就要挂 100 个独立定时器且整行连同布局一起重算；
/// 现在所有行共享这一拍，只刷新轻量文本 / 悬停 / 无障碍提示叶子修饰，零每行 `TimelineView` 开销。
@MainActor
@Observable
final class AgentSessionTimeClock {
    static let shared = AgentSessionTimeClock()

    /// 每次对齐到间隔边界时加一。
    private(set) var tick: UInt64 = 0

    @ObservationIgnored private var subscribers = 0
    @ObservationIgnored private var loopTask: Task<Void, Never>?

    private init() {}

    func acquire() {
        subscribers += 1
        if subscribers == 1 { startLoop() }
    }

    func release() {
        subscribers = max(0, subscribers - 1)
        if subscribers == 0 {
            loopTask?.cancel()
            loopTask = nil
        }
    }

    func intervalDidChange() {
        guard subscribers > 0 else { return }
        startLoop()
    }

    private func startLoop() {
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                let step = max(AgentSessionTimeText.refreshInterval, 0.01)
                let now = Date().timeIntervalSinceReferenceDate
                let remainder = now.truncatingRemainder(dividingBy: step)
                let delay = remainder >= 0 ? (step - remainder) : -remainder
                let sleepSeconds = delay < 0.005 ? step : delay
                do {
                    try await Task.sleep(for: .seconds(sleepSeconds))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                self.tick &+= 1
            }
        }
    }
}

/// 会话列表（和搜索结果里一个会话那一组）的第二行，开头是「多久以前」。两端共用，字体与颜色由外面给。
///
/// 时间是列表记的文件修改时间（后台重列时跟着变）；看过这个会话、读到了更新的内容（实时跟随接上的）时换成那个
/// 更新的时间，和对话顶栏的「最后活动」对得上。
///
/// 订阅共享的 `AgentSessionTimeClock` 按整分钟重算：重算的只是这一个 `Text`，列表不跟着重排。
struct AgentSessionTimeText: View {
    let history: AgentHistoryModel
    let file: AgentHistorySessionFile
    /// 这一行的字；参数是更新的时间，没有为 nil。
    let text: (Date?) -> String

    /// 隔多久重算一次（秒，测试换成短的）。
    static var refreshInterval: TimeInterval = 60 {
        didSet {
            if refreshInterval != oldValue {
                AgentSessionTimeClock.shared.intervalDidChange()
            }
        }
    }

    var body: some View {
        let _ = AgentSessionTimeClock.shared.tick
        let activity = history.liveActivity(of: file)
        Text(text(activity))
            .onAppear { AgentSessionTimeClock.shared.acquire() }
            .onDisappear { AgentSessionTimeClock.shared.release() }
    }
}

/// 保留旧的日程类型（供任何外部引用兼容）。
nonisolated struct AgentSessionTimeSchedule: TimelineSchedule {
    let interval: TimeInterval

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        let step = max(interval, 0.01)
        let start = (startDate.timeIntervalSinceReferenceDate / step).rounded(.down) * step
        return Entries(upcoming: start, step: step)
    }

    struct Entries: Sequence, IteratorProtocol {
        var upcoming: TimeInterval
        let step: TimeInterval

        mutating func next() -> Date? {
            defer { upcoming += step }
            return Date(timeIntervalSinceReferenceDate: upcoming)
        }
    }
}
