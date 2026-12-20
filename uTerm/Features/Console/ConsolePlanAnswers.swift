import Observation
import SwiftUI

/// 计划卡片里正在写的答复（「其他」），两端共用：哪几项的输入框展开着、写了什么、焦点在哪一项。
///
/// 不放在卡片的 `@State` 里：卡片是嵌在聊天文档里的槽，滚远了视图就拆掉，量高度用的还是另一份视图
/// （`MarkdownDocumentSlots`），两处都得看到同样的字和展开状态。
@MainActor
@Observable
final class ConsolePlanAnswers {
    /// 哪张卡片（聊天记录的 id）的哪一项。
    nonisolated struct ID: Hashable, Sendable {
        let itemID: String
        let key: String
    }

    private var opened: Set<ID> = []
    private var texts: [ID: String] = [:]
    private var sending: Set<ID> = []
    /// 焦点在哪一项的输入框里。
    private(set) var writing: ID?
    /// 展开着的输入框在槽里的位置。
    @ObservationIgnored private var areas: [ID: CGRect] = [:]
    /// 刚按了「其他」、输入框出来就要焦点的那一项。滚远了再建的不抢焦点（手机上会又弹出键盘）。
    @ObservationIgnored private var focusRequest: ID?

    func isOpen(_ id: ID) -> Bool { opened.contains(id) }
    func isSending(_ id: ID) -> Bool { sending.contains(id) }
    func canSubmit(_ id: ID) -> Bool { !isSending(id) && ConsoleWire.planAnswer(texts[id] ?? "") != nil }

    func text(_ id: ID) -> Binding<String> {
        Binding(get: { self.texts[id] ?? "" }, set: { self.texts[id] = $0 })
    }

    func open(_ id: ID) {
        focusRequest = id
        opened.insert(id)
    }

    /// 收起输入框。写了的字留着，再按「其他」接着写（Esc 按错了不丢）。
    func cancel(_ id: ID) {
        opened.remove(id)
        closed(id)
    }

    /// 交给 Claude。没收下（这一项刚被别处处理了、和 Mac 断了）就还展开着，字也在。
    func submit(_ id: ID, through send: @escaping @MainActor (String) async -> Bool) {
        guard canSubmit(id), let answer = ConsoleWire.planAnswer(texts[id] ?? "") else { return }
        sending.insert(id)
        Task {
            let accepted = await send(answer)
            sending.remove(id)
            guard accepted else { return }
            opened.remove(id)
            texts[id] = nil
            closed(id)
        }
    }

    /// 正在写的那一块在它的槽里的位置；没在写、还没排好为 nil。
    var writingArea: (id: ID, rect: CGRect)? {
        guard let writing, let rect = areas[writing] else { return nil }
        return (writing, rect)
    }

    private func closed(_ id: ID) {
        areas[id] = nil
        if focusRequest == id { focusRequest = nil }
        if writing == id { writing = nil }
    }

    fileprivate func takeFocusRequest(_ id: ID) -> Bool {
        guard focusRequest == id else { return false }
        focusRequest = nil
        return true
    }

    fileprivate func setArea(_ rect: CGRect, of id: ID) {
        guard opened.contains(id) else { return }
        areas[id] = rect
    }

    fileprivate func setWriting(_ id: ID, _ focused: Bool) {
        if focused {
            writing = id
        } else if writing == id {
            writing = nil
        }
    }
}

/// 卡片里那个输入框的焦点与位置，两端共用（样子各画各的）。
struct ConsolePlanAnswerTracking: ViewModifier {
    let id: ConsolePlanAnswers.ID
    let answers: ConsolePlanAnswers
    let focused: FocusState<Bool>.Binding
    /// 刚按了「其他」、该拿焦点了；nil = 直接给焦点。
    var takeFocus: (() -> Void)?
    @Environment(\.isMeasuringMarkdownSlot) private var isMeasuring

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(MarkdownSlotRoot.space)) }) { rect in
                if !isMeasuring { answers.setArea(rect, of: id) }
            }
            .onAppear {
                guard !isMeasuring, answers.takeFocusRequest(id) else { return }
                if let takeFocus { takeFocus() } else { focused.wrappedValue = true }
            }
            .onChange(of: focused.wrappedValue) { _, isFocused in
                if !isMeasuring { answers.setWriting(id, isFocused) }
            }
            .onDisappear {
                if !isMeasuring { answers.setWriting(id, false) }
            }
    }
}
