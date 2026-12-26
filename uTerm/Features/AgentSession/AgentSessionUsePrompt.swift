import Observation
import SwiftUI

/// 只是可能有人在用时，问用户要不要继续。问的时候发送停在那里，字留在输入框里。
@MainActor
@Observable
final class AgentSessionUsePrompt {
    private(set) var message: String?
    @ObservationIgnored private var waiter: CheckedContinuation<Bool, Never>?

    func ask(_ message: String) async -> Bool {
        answer(false)
        return await withCheckedContinuation {
            waiter = $0
            self.message = message
        }
    }

    func answer(_ goesOn: Bool) {
        message = nil
        waiter?.resume(returning: goesOn)
        waiter = nil
    }
}

extension View {
    func confirmsSessionUse(_ prompt: AgentSessionUsePrompt) -> some View {
        alert(Text("这个会话可能正在别处使用"), isPresented: Binding(get: { prompt.message != nil }, set: { if !$0 { prompt.answer(false) } })) {
            Button("仍要继续", role: .destructive) { prompt.answer(true) }
            Button("取消", role: .cancel) { prompt.answer(false) }
        } message: {
            Text(verbatim: prompt.message ?? "")
        }
    }
}
