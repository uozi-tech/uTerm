import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// 一条快捷命令的详情：目标主机、命令（AI 命令是自然语言指令）、元信息、AI 开关、近 30 天的执行日志，底部固定运行 / 编辑 / 删除。
final class QuickCommandDetail: SettingsSectionView {
    init(command: QuickCommand, model: WelcomeModel, onEdit: @escaping () -> Void, onRun: @escaping () -> Void, onDelete: @escaping () -> Void) {
        super.init()
        let id = command.id, cutoff = QuickCommandStore.expiryCutoff()
        let runs = ModelQuery<QuickCommandRun>(model.context, sortBy: [SortDescriptor(\.startedAt, order: .reverse)],
                                               filter: #Predicate { $0.commandID == id && $0.startedAt >= cutoff })
        let runner = model.runner

        // MARK: 标题
        let glyph = PromptGlyph(size: 30)
        let name = UDLabel(style: FormParts.pageTitle, yieldsWidth: true)
        let badges = SlotView()
        let header = UDDialogStack.row([glyph, UDDialogStack.group([name, badges], spacing: 4)], spacing: 10)
        header.alignment = .top

        // MARK: 目标主机
        let parallel = QuickCommandTint.chip(StrokeIcon.parallel(size: 10), String(localized: "并行执行"), UDNSColor.success)
        let count = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
        let targets = SlotView()
        let targetSection = UDDialogStack.group([
            UDDialogStack.row([Self.caption(String(localized: "目标主机")), parallel, UDDialogStack.spacer(), count], spacing: 8), targets,
        ], spacing: 8)

        observe {
            let resolved = QuickCommandTargets.resolve(command.serverIDs, in: model.hosts), isAI = command.aiAssisted
            glyph.isAI = isAI
            name.text = command.name
            let marks = [QuickCommandTint.hostsBadge(count: command.serverIDs.count, firstName: resolved.first?.name), isAI ? QuickCommandTint.aiBadge() : nil]
            badges.show(UDDialogStack.row(marks.compactMap { $0 } + [UDDialogStack.spacer()], spacing: 7))
            parallel.isHidden = command.serverIDs.count <= 1
            count.text = String(localized: "\(command.serverIDs.count) 台")
            let phases = runner.phases(for: id)
            targets.show(UDDialogStack.group(resolved.map { Self.targetRow($0, phase: phases[$0.id]) }, spacing: 6))
        }

        // MARK: 命令
        let region = SlotView()
        observe({ (command.aiAssisted, command.name, command.intent, command.command) }, apply: { isAI, name, intent, text in
            region.show(isAI ? IntentBlock(QuickCommandLogic.aiIntentText(name: name, intent: intent), command: text) : CommandBlock(text, tint: UDNSColor.accentInk))
        })

        // MARK: 元信息
        let way = DetailMeta(String(localized: "执行方式")), last = DetailMeta(String(localized: "上次运行"))
        let times = DetailMeta(String(localized: "运行次数"), isMonospaced: true), ai = DetailMeta(String(localized: "AI 介入"))
        observe {
            let hosts = command.serverIDs.count
            way.show(hosts > 1 ? String(localized: "并行 · \(hosts) 台") : String(localized: "单台", comment: "执行方式：只在一台主机上执行"))
            last.show(UTermFormat.relative(command.lastRunAt))
            times.show("\(command.runCount)")
            ai.show(command.aiAssisted ? String(localized: "已开启") : String(localized: "已关闭"), color: command.aiAssisted ? QuickCommandTint.ai : UDNSColor.text)
        }

        // MARK: AI 开关
        let store = QuickCommandStore(context: model.context)
        let toggle = toggle(get: { command.aiAssisted }, set: { store.setAIAssisted(command, $0) })
        toggle.tint = QuickCommandTint.ai
        toggle.setAccessibilityLabel(String(localized: "AI 介入"))
        let aiRow = QuickCommandTint.toggleRow(UDDialogStack.group([
            UDLabel(String(localized: "AI 介入"), style: UDTextStyle(size: 13, line: 18, weight: .medium), yieldsWidth: true),
            UDLabel(String(localized: "运行后把命令与输出交给 AI 助手诊断、续接下一步"), style: .label, color: UDNSColor.text3, yieldsWidth: true),
        ], spacing: 1), toggle: toggle)
        observe { aiRow.show(command.aiAssisted) }

        let top = UDDialogStack.group([header, targetSection, region, DetailMeta.grid([way, last, times, ai], spacing: 14), aiRow.view], spacing: 18)
        let log = QuickCommandRunLog(header: top)
        observe({ runs.items }, apply: { log.show($0) })

        // MARK: 底部
        let run = DetailButton("", hint: "↵", onPress: onRun)
        run.keyEquivalent = "\r"
        observe {
            let isAI = command.aiAssisted, isRunning = runner.isRunning(id)
            run.fill = isAI ? QuickCommandTint.ai : NSColor(UD.accent)
            run.isRunning = isRunning
            run.show(title: isRunning ? String(localized: "运行中…") : QuickCommandLogic.runLabel(serverCount: command.serverIDs.count, ai: isAI),
                     symbol: isAI && !isRunning ? "sparkles" : nil, hint: isRunning ? "" : "↵")
        }
        let edit = UDIconButtonView(systemImage: "pencil", side: DetailButton.height, accessibilityName: String(localized: "编辑"), onPress: onEdit)
        edit.toolTip = String(localized: "编辑")
        let remove = UDIconButtonView(systemImage: "trash", side: DetailButton.height, style: .danger, accessibilityName: String(localized: "删除"), onPress: onDelete)
        remove.toolTip = String(localized: "删除")
        let bar = NSView()
        bar.fill(with: UDDialogStack.row([run, BorderedBox(edit, radius: 9), BorderedBox(remove, radius: 9)], spacing: DetailButton.spacing), insets: NSEdgeInsets(top: 12, left: 18, bottom: 16, right: 18))
        fill(with: UDDialogStack.group([log, FillView.hairline(), bar], spacing: 0))
    }

    static func caption(_ text: String) -> UDLabel {
        let label = UDLabel(text, style: .label, color: UDNSColor.text3, lines: 1)
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        return label
    }

    /// 已删除的主机仍占一行。
    private static func targetRow(_ target: QuickCommandTargets.Resolved, phase: QuickCommandRunner.ServerPhase?) -> NSView {
        var texts: [NSView] = [UDLabel(target.name, style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1, yieldsWidth: true)]
        if let endpoint = target.endpoint {
            texts.append(UDLabel(endpoint, style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true))
        }
        let status: (NSColor, String?, NSColor) = switch phase {
        case nil: (UDNSColor.success, nil, UDNSColor.text3)
        case .running: (UDNSColor.accentInk, String(localized: "运行中…"), UDNSColor.text3)
        case .done(let ok, let code, let milliseconds):
            (ok ? UDNSColor.success : UDNSColor.danger, QuickCommandRunLog.outcome(code: code, milliseconds: milliseconds), ok ? UDNSColor.text3 : UDNSColor.danger)
        }
        let dot = UDStatusDotView(color: status.0, diameter: 6, pulses: phase == .running)
        let row = UDDialogStack.row([dot, UDDialogStack.group(texts, spacing: 1)] + (status.1.map { [UDLabel($0, style: .metric, color: status.2, lines: 1)] } ?? []), spacing: 9)
        return BorderedBox(row, insets: NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10))
    }
}

/// AI 命令以自然语言为主，等效的 shell 命令收着，点开才看；留空让 AI 自己决定时没有这一段。
private final class IntentBlock: NSView {
    init(_ intent: String, command: String) {
        super.init(frame: .zero)
        let title = UDLabel(String(localized: "AI 指令 · 自然语言"), style: UDTextStyle(size: 11, line: 15, weight: .semibold), color: QuickCommandTint.ai, lines: 1, yieldsWidth: true)
        let text = UDLabel(intent, style: UDTextStyle(size: 13, line: 20), yieldsWidth: true)
        text.isSelectable = true
        var rows: [NSView] = [UDDialogStack.row([UDSymbolView("sparkles", size: 12, color: QuickCommandTint.ai), title], spacing: 7), text]
        if !command.isEmpty {
            let block = CommandBlock(command, tint: QuickCommandTint.ai)
            block.isHidden = true
            let toggle = UDButtonView(String(localized: "查看等效命令"), style: .secondary, systemImage: "chevron.down", height: 24)
            toggle.onPress = { [weak toggle] in
                block.isHidden.toggle()
                toggle?.title = block.isHidden ? String(localized: "查看等效命令") : String(localized: "隐藏等效命令")
                toggle?.systemImage = block.isHidden ? "chevron.down" : "chevron.up"
            }
            rows += [UDDialogStack.row([toggle, UDDialogStack.spacer()]), block]
        }
        fill(with: TintBox(UDDialogStack.group(rows, spacing: 9), QuickCommandTint.ai.withAlphaComponent(0.08), radius: 9,
                           insets: NSEdgeInsets(top: 11, left: 12, bottom: 12, right: 12)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// `$ 命令` 加右上角的「拷贝」。按终端的方向排，从右到左的界面语言下 `$` 仍在命令前。
private final class CommandBlock: NSView {
    init(_ command: String, tint: NSColor) {
        super.init(frame: .zero)
        let text = UDLabel("$ \(command)", style: .code, yieldsWidth: true)
        text.isSelectable = true
        text.tint("$", tint)
        let copy = UDButtonView.copy { command }
        copy.visualHeight = 22
        let row = UDDialogStack.row([text, copy], spacing: 8)
        row.alignment = .top
        row.userInterfaceLayoutDirection = .leftToRight
        fill(with: BorderedBox(row, insets: NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 9), radius: 9))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
