import UDesignKit
import SwiftUI

/// AI 视图：不堆 shell 输出，Agent 用自然语言逐台汇报（只报「成功 / 失败」，不单列自愈），
/// 失败台被自动诊断并修复；末尾一段跨服务器 AI 汇总。居中收窄内容列（≈720）。
struct ParallelAgentView: View {
    let commandName: String
    let aiAssisted: Bool
    let states: [ParallelServerState]
    let synthesis: String
    let allDone: Bool
    /// 某台「主机指纹未信任」时，用户点泳道内「信任并重试」的回调（serverID）。
    let onTrustAndRetry: (UUID) -> Void

    @State private var followsTail = true
    @State private var tailScroll = TailScrollCoalescer()

    private var total: Int { states.count }
    private var resolvedAll: Bool { states.allSatisfy { $0.tone != .running } }
    /// 仍在执行/诊断中，或 AI 命令已落定但跨台汇总尚未回来——都显示「汇总中」指示。
    private var showProgress: Bool {
        !resolvedAll || (aiAssisted && allDone && synthesis.isEmpty)
    }

    /// 自动跟随到底部的锚点 id。
    private static let bottomAnchor = "par-agent-bottom"

    /// 内容增长的指纹：泳道落定 / 摘要 / 步骤数 / 汇总 / 进度指示变化即触发跟随滚动。
    /// 不含步骤展开态（stepsOpen 属泳道局部、用户手动），避免完成后展开步骤被甩回底部。
    private var scrollKey: String {
        states.map { "\($0.tone == .running ? 0 : 1):\($0.summary.count):\($0.steps.count)" }
            .joined(separator: "|") + "#\(synthesis.count)#\(showProgress ? 1 : 0)"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    opening
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(states) { ParallelAILane(state: $0, onTrustAndRetry: onTrustAndRetry) }
                    }
                    .padding(.leading, 32)

                    if allDone && !synthesis.isEmpty {
                        synthesisCard
                    }
                    if showProgress {
                        HStack(spacing: 9) {
                            ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 12, height: 12)
                            Text(resolvedAll ? "正在生成跨主机汇总…" : "正在并行执行并汇总…")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(UD.text3)
                        }
                        .padding(.leading, 32)
                    }
                    // 跟随锚点（置于内容末，scrollTo 对齐到视口底）。
                    Color.clear.frame(height: 1).id(Self.bottomAnchor)
                }
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(EdgeInsets(top: 20, leading: 24, bottom: 24, trailing: 24))
            }
            .background(UD.bg)
            .onScrollPhaseChange { _, phase, context in
                if phase == .tracking || phase == .interacting {
                    followsTail = false
                    cancelPendingTailScroll()
                }
                if phase == .idle {
                    followsTail = AgentScrollPolicy.isNearBottom(
                        visibleMaxY: context.geometry.visibleRect.maxY,
                        contentHeight: context.geometry.contentSize.height)
                }
            }
            .onChange(of: scrollKey) { _, _ in
                scheduleTailScroll(proxy)
            }
            // 切换屏幕（AI↔Shell 切回）后贴底：切走时累积的汇报，切回应看最新。
            .onAppear {
                Task { @MainActor in
                    proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
                }
            }
            .onDisappear { cancelPendingTailScroll() }
        }
    }

    private func scheduleTailScroll(_ proxy: ScrollViewProxy) {
        guard followsTail else { return }
        tailScroll.schedule { proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
    }

    private func cancelPendingTailScroll() {
        tailScroll.cancel()
    }

    /// 「N 台」加粗强调，其余继承正文。用 AttributedString 避免 Text `+`（macOS 26 弃用）。
    private var openingText: AttributedString {
        // 整句一个键（译者能调语序），再把其中的「N 台」那段找出来加粗。
        let count = String(localized: "\(total) 台", comment: "并行执行开场白里加粗的主机数")
        let sentence = String(localized: "正在 \(count)主机上并行执行「\(commandName)」。每台都会完成操作并验证结果，遇到异常时自动诊断并尝试修复；下面逐台给出简要结论，无需查看 shell 输出。",
                              comment: "第一个参数是加粗的「N 台」，第二个是命令名")
        var text = AttributedString(sentence)
        if let range = text.range(of: count) {
            text[range].font = .system(size: 13, weight: .semibold)
        }
        return text
    }

    private var opening: some View {
        HStack(alignment: .top, spacing: 10) {
            ParAgentAvatar()
            Text(openingText)
                .font(.system(size: 13))
                .foregroundStyle(UD.text)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
    }

    private var synthesisCard: some View {
        HStack(alignment: .top, spacing: 10) {
            ParAgentAvatar()
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Image(systemName: "sparkles").font(.system(size: 12)).foregroundStyle(UD.aiAccent)
                    Text("并行结果汇总").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(UD.aiAccent)
                }
                Text(synthesis)
                    .font(.system(size: 13))
                    .foregroundStyle(UD.text)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { RoundedRectangle(cornerRadius: 11, style: .continuous).fill(UD.aiAccent.opacity(0.08)) }
        }
        .transition(.opacity)
    }
}

/// 单台自然语言泳道卡。执行/诊断中显 spinner；落定后显结论 + （自愈时）处理步骤。
struct ParallelAILane: View {
    let state: ParallelServerState
    var onTrustAndRetry: (UUID) -> Void = { _ in }
    @State private var stepsOpen = false
    @State private var rawOpen = false

    private var resolved: Bool { state.tone != .running }
    private var tint: Color {
        switch state.tone {
        case .running: return UD.aiAccent
        case .ok:      return UD.success
        case .failed:  return UD.danger
        }
    }
    private var emphasised: Bool { state.tone == .failed }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if resolved {
                body_
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(emphasised ? tint.opacity(0.14) : UD.fillFaint)
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            Circle().fill(tint).frame(width: 7, height: 7)
            Text(state.name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(UD.text)
            Text(state.endpointDisplay)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(UD.text4)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            statusBadge
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) { if resolved { Rectangle().fill(UD.border).frame(height: 1) } }
    }

    private var statusBadge: some View {
        HStack(spacing: 5) {
            if !resolved {
                ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10)
            }
            Text(badgeText)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(tint)
                .padding(.horizontal, resolved ? 8 : 0)
                .frame(height: resolved ? 20 : nil)
                .background {
                    if resolved {
                        Capsule().fill(tint.opacity(0.14))
                    }
                }
        }
    }

    private var badgeText: String {
        switch state.tone {
        case .running: return state.laneStatusText
        case .ok:      return String(localized: "✓ 成功")
        case .failed:  return String(localized: "✕ 失败")
        }
    }

    private var body_: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(state.summary)
                .font(.system(size: 12.5))
                .foregroundStyle(UD.text2)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            // 主机指纹未信任：内联展示指纹 +「信任并重试」。
            if case .hostKeyUntrusted(let challenge) = state.failure {
                HostKeyRetryCard(challenge: challenge) { onTrustAndRetry(state.id) }
            }

            if !state.steps.isEmpty {
                stepsDisclosure
            }
            // 原始命令 + 原始输出（说人话之外，给用户看真实下发的命令与 shell 输出）。
            if !state.lines.isEmpty {
                rawDisclosure
            }
        }
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 11, trailing: 12))
    }

    private var rawDisclosure: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.easeOut(duration: 0.15)) { rawOpen.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(UD.text3)
                        .disclosureChevronRotation(rawOpen)
                    Image(systemName: "terminal").font(.system(size: 10)).foregroundStyle(UD.text3)
                    Text(rawOpen ? "收起原始命令与输出" : "查看原始命令与输出")
                        .font(.system(size: 11))
                        .foregroundStyle(UD.text3)
                }
                .padding(.leading, 7)
                .padding(.trailing, 9)
                .frame(height: 24)
                .background { RoundedRectangle(cornerRadius: 7, style: .continuous).fill(UD.fillFaint) }
                .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)

            if rawOpen {
                ParallelOutputView(lines: state.lines, sizing: .fitsContent)
                    .padding(EdgeInsets(top: 9, leading: 11, bottom: 9, trailing: 11))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ParTermSurface.bg) }
            }
        }
    }

    private var stepsDisclosure: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.easeOut(duration: 0.15)) { stepsOpen.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(UD.text3)
                        .disclosureChevronRotation(stepsOpen)
                    Text(stepsOpen ? "收起处理过程" : "查看处理过程 · \(state.steps.count) 步")
                        .font(.system(size: 11))
                        .foregroundStyle(UD.text3)
                }
                .padding(.leading, 7)
                .padding(.trailing, 9)
                .frame(height: 24)
                .background { RoundedRectangle(cornerRadius: 7, style: .continuous).fill(UD.fillFaint) }
                .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)

            if stepsOpen {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(state.steps.enumerated()), id: \.offset) { idx, step in
                        HStack(alignment: .top, spacing: 9) {
                            Text("\(idx + 1)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(UD.aiAccent)
                                .frame(width: 16, height: 16)
                                .background { Circle().fill(UD.aiAccent.opacity(0.15)) }
                            Text(step)
                                .font(.system(size: 12))
                                .foregroundStyle(UD.text3)
                                .lineSpacing(3)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }
}
