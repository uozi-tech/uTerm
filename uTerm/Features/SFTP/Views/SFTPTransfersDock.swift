import AppKit
import SwiftUI
import UDesignKit

/// 状态栏芯片要的全部计数，**一遍扫完**：每一次进度回调都会改传输队列，芯片跟着重算一次。
/// （`@MainActor` 而非 `nonisolated`：`TransferItem` 及其枚举都嵌在 `@MainActor` 的
/// `FileBrowserModel` 里，它们的 `Equatable` 一致性也带主 actor 隔离。）
@MainActor
struct SFTPTransfersDockSummary {
    /// 进行中（排队 + 活动）的条数。
    private(set) var activeCount = 0
    private(set) var doneCount = 0
    private(set) var failedCount = 0
    /// 进行中的全是上传（聚合芯片的文案在「上传」/「传输」之间切）。空集合视作 true。
    private(set) var allActiveAreUploads = true
    /// 仅活动态的速率之和（浮层底部的聚合速率）。排队中的不计。
    private(set) var aggregateSpeed: Double = 0
    /// 进行中条目的整体完成度 0…1。
    private(set) var aggregateFraction: Double = 0
    /// 恰好只有一条进行中时的那一条（状态栏内联进度那一档），否则 nil。
    private(set) var single: FileBrowserModel.TransferItem?

    init(_ transfers: [FileBrowserModel.TransferItem]) {
        var totalBytes: Int64 = 0
        var doneBytes: Int64 = 0
        for item in transfers {
            switch item.status {
            case .queued, .active:
                activeCount += 1
                if item.direction != .up { allActiveAreUploads = false }
                totalBytes += item.bytesTotal
                doneBytes += item.bytesDone
                if activeCount == 1 { single = item } else { single = nil }
                if item.status == .active { aggregateSpeed += item.speedBytesPerSec }
            case .done:
                doneCount += 1
            case .failed:
                failedCount += 1
            }
        }
        aggregateFraction = totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0
    }
}

/// 状态栏里的传输：正在传一个时直接显示进度和取消，几个时合成一条，都传完或有失败时说结果；点开是逐个的列表。
final class TransfersDock: SettingsSectionView {
    private let model: FileBrowserModel
    private let slot = SlotView()
    private var kind: Kind?
    private var update: ((SFTPTransfersDockSummary) -> Void)?
    private lazy var panel = UDDropdownPanel(width: 372, alignment: .trailing) { [model] _ in TransfersPanel(model: model) }

    private enum Kind: Equatable { case single(UUID), several, finished, idle }

    init(model: FileBrowserModel) {
        self.model = model
        super.init()
        slot.setHuggingPriority(.required, for: .horizontal)
        fill(with: slot)
        setContentHuggingPriority(.required, for: .horizontal)
        _ = pinned(height: 22)
        observe({ SFTPTransfersDockSummary(model.transfers) }, apply: { [weak self] in self?.show($0) })
    }

    /// 进度一秒变很多次：样子没换就只改数字和进度条。
    private func show(_ summary: SFTPTransfersDockSummary) {
        let kind: Kind = summary.single.map { .single($0.id) } ?? (summary.activeCount > 1 ? .several : summary.doneCount + summary.failedCount > 0 ? .finished : .idle)
        if kind != self.kind {
            self.kind = kind
            let (view, update) = make(kind)
            self.update = update
            slot.show(view)
        }
        update?(summary)
    }

    private func chip(_ views: [NSView], spacing: CGFloat = 8) -> HoverRow {
        let chip = HoverRow("") { [weak self] in if let self { panel.toggle(from: self) } }
        chip.radius = 5
        views.forEach { $0.setAccessibilityElement(false) }
        chip.fill(with: UDDialogStack.row(views, spacing: spacing), insets: NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8))
        chip.setContentHuggingPriority(.required, for: .horizontal)
        chip.setAccessibilityHelp(String(localized: "展开传输列表"))
        return chip.pinned(height: 22)
    }

    private func make(_ kind: Kind) -> (NSView, (SFTPTransfersDockSummary) -> Void) {
        let label = UDLabel(style: .label, color: UDNSColor.text2, lines: 1), percent = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1).pinned(width: 34)
        percent.alignment = .right
        let bar = UDLinearBarView(height: 5)
        let arrow = UDSymbolView("chevron.down", size: 8, weight: .semibold, color: UDNSColor.text3)
        switch kind {
        case .single(let id):
            let name = UDLabel(style: .metric, color: UDNSColor.text2, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
            name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            name.widthAnchor.constraint(lessThanOrEqualToConstant: 168).isActive = true
            let rate = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1), direction = SlotView()
            let chip = chip([direction, name, bar.pinned(width: 96), percent, rate])
            let cancel = UDIconButtonView(systemImage: "xmark", side: 20, style: .danger) { [model] in model.cancelTransfer(id) }
            return (UDDialogStack.row([chip, cancel], spacing: 4), { summary in
                guard let item = summary.single else { return }
                let isQueued = item.status == .queued, fraction = UTermFormat.progressFraction(done: item.bytesDone, total: item.bytesTotal)
                let file = RemoteName.isolated(item.fileName)
                direction.show(UDSymbolView(item.direction == .up ? "arrow.up" : "arrow.down", size: 11, weight: .medium, color: UDNSColor.accentInk))
                name.text = item.fileName
                bar.progress = isQueued ? 0 : fraction
                percent.text = isQueued ? String(localized: "排队", comment: "传输状态：排队等待") : UTermFormat.progress(fraction)
                rate.text = UTermFormat.transferRate(item.speedBytesPerSec)
                chip.setAccessibilityLabel(item.direction == .up ? String(localized: "上传 \(file)") : String(localized: "下载 \(file)"))
                chip.setAccessibilityValue(isQueued ? String(localized: "排队中") : percent.text)
                cancel.accessibilityName = String(localized: "取消传输 \(file)")
                cancel.toolTip = cancel.accessibilityName
            })
        case .several:
            let chip = chip([UDSymbolView("arrow.up", size: 11, weight: .medium, color: UDNSColor.accentInk), label, bar.pinned(width: 72), percent, arrow])
            return (chip, { summary in
                label.text = summary.allActiveAreUploads ? String(localized: "正在上传 \(summary.activeCount) 个文件") : String(localized: "正在传输 \(summary.activeCount) 个文件")
                bar.progress = summary.aggregateFraction
                percent.text = UTermFormat.progress(summary.aggregateFraction)
                chip.setAccessibilityLabel(label.text)
                chip.setAccessibilityValue(percent.text)
            })
        case .finished:
            let mark = SlotView(), chip = chip([mark, label, arrow])
            return (chip, { summary in
                let failed = summary.failedCount
                mark.show(failed > 0 ? UDStatusDotView(color: UDNSColor.danger, diameter: 7) : UDSymbolView("checkmark", size: 9, weight: .bold, color: UDNSColor.success))
                label.text = failed > 0 ? String(localized: "\(failed) 个传输失败") : String(localized: "传输完成")
                chip.setAccessibilityLabel(label.text)
            })
        case .idle:
            label.text = String(localized: "无进行中的传输")
            label.color = UDNSColor.text3
            let chip = chip([UDSymbolView("arrow.up", size: 11, color: UDNSColor.text4), label])
            chip.setAccessibilityLabel(label.text)
            return (chip, { _ in })
        }
    }
}

/// 点开的传输列表：正在传的在前，然后是排队、失败、传完的。
final class TransfersPanel: SettingsSectionView {
    typealias Item = FileBrowserModel.TransferItem
    private static let rowHeight: CGFloat = 58

    init(model: FileBrowserModel) {
        super.init()
        let count = UDBadgeView(chip: ""), slot = SlotView()
        slot.setHuggingPriority(.required, for: .horizontal)
        let title = UDLabel(String(localized: "传输"), style: .emphasis, lines: 1)
        let header = NSView().pinned(height: 40)
        header.fill(with: UDDialogStack.row([title, count, UDDialogStack.spacer(), slot], spacing: 9), insets: NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 10))

        let table = ListTable<Item, TransferRow>(rowHeight: Self.rowHeight, make: {
            TransferRow(onCancel: { model.cancelTransfer($0) }, onRetry: { model.retryTransfer($0) })
        }, configure: { $0.show($1) })
        let height = table.heightAnchor.constraint(equalToConstant: 0)
        height.isActive = true
        let none = UDLabel(String(localized: "没有传输任务"), style: .note, color: UDNSColor.text3)
        none.alignment = .center
        let empty = NSView()
        empty.fill(with: none, insets: NSEdgeInsets(top: 34, left: 12, bottom: 34, right: 12))
        let speed = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
        speed.alignment = .right
        let footer = NSView().pinned(height: 32)
        footer.fill(with: speed, insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12))

        observe {
            let rows = Self.sorted(model.transfers)
            table.show(rows)
            table.isHidden = rows.isEmpty
            empty.isHidden = !rows.isEmpty
            height.constant = min(CGFloat(rows.count) * Self.rowHeight, 290)
        }
        var shownAction: Bool?
        observe({ SFTPTransfersDockSummary(model.transfers) }, apply: { summary in
            let isActive = summary.activeCount > 0
            count.text = isActive ? String(localized: "\(summary.activeCount) 个进行中") : String(localized: "\(summary.doneCount) 个已完成")
            speed.text = summary.aggregateSpeed > 0 ? "↑ \(UTermFormat.transferRate(summary.aggregateSpeed))" : ""
            let action: Bool? = isActive ? true : summary.doneCount > 0 ? false : nil
            guard action != shownAction else { return }
            shownAction = action
            slot.show(action.map { isCancel in
                isCancel ? UDButtonView(String(localized: "全部取消"), style: .danger, height: 24) { model.cancelAllActiveTransfers() }
                         : UDButtonView(String(localized: "清除已完成"), style: .secondary, height: 24) { model.clearFinishedTransfers() }
            })
        })
        fill(with: UDDialogStack.group([header, FillView.hairline(), table, empty, FillView.hairline(), footer], spacing: 0))
    }

    private static func sorted(_ items: [Item]) -> [Item] {
        func rank(_ item: Item) -> Int {
            switch item.status {
            case .active: 0
            case .queued: 1
            case .failed: 2
            case .done: 3
            }
        }
        // `sorted` 不保证同级保持原来的先后。
        return items.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }
}

private final class TransferRow: NSView {
    private let onCancel: (UUID) -> Void
    private let onRetry: (UUID) -> Void
    private let icon = FileIconView(size: 16)
    private let name = UDLabel(lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private let percent = UDLabel(style: .metric, color: UDNSColor.accentInk, lines: 1)
    private let bar = UDLinearBarView(height: 4)
    private let detail = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private let retry = UDIconButtonView(systemImage: "arrow.clockwise", side: 24, accessibilityName: String(localized: "重试"))
    private let cancel = UDIconButtonView(systemImage: "xmark", side: 24)
    private let done = UDSymbolView("checkmark", size: 10, weight: .bold, color: UDNSColor.success)
    private var id: UUID?

    init(onCancel: @escaping (UUID) -> Void, onRetry: @escaping (UUID) -> Void) {
        self.onCancel = onCancel
        self.onRetry = onRetry
        super.init(frame: .zero)
        retry.toolTip = String(localized: "重试")
        retry.onPress = { [weak self] in if let self, let id { self.onRetry(id) } }
        cancel.onPress = { [weak self] in if let self, let id { self.onCancel(id) } }
        let texts = UDDialogStack.group([UDDialogStack.row([name, percent], spacing: 8), bar, detail], spacing: 4)
        texts.setHuggingPriority(.init(1), for: .horizontal)
        let row = UDDialogStack.row([icon, texts, retry, cancel, done], spacing: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                                     row.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ item: TransfersPanel.Item) {
        id = item.id
        let fraction = UTermFormat.progressFraction(done: item.bytesDone, total: item.bytesTotal), total = UFormat.bytes(item.bytesTotal)
        let isActive = item.status == .active, isPending = isActive || item.status == .queued, isUpload = item.direction == .up
        icon.kind = BrowserFileKind.from(name: item.fileName, isDirectory: false)
        name.text = item.fileName
        name.toolTip = item.fileName
        name.color = item.status == .done ? UDNSColor.text2 : UDNSColor.text
        percent.isHidden = !isActive
        percent.text = UTermFormat.progress(fraction)
        bar.isHidden = !isPending
        bar.progress = isActive ? fraction : 0
        detail.color = item.status == .failed ? UDNSColor.danger : UDNSColor.text3
        switch item.status {
        case .active:
            let bytes = item.bytesTotal > 0 ? "\(UFormat.bytes(item.bytesDone)) / \(total)" : UFormat.bytes(item.bytesDone)
            let left = UTermFormat.eta(remainingBytes: item.bytesTotal - item.bytesDone, bytesPerSecond: item.speedBytesPerSec)
            detail.text = "\(bytes) · \(UTermFormat.transferRate(item.speedBytesPerSec)) · \(left)"
        case .queued: detail.text = String(localized: "排队中 · \(total)")
        case .done: detail.text = String(localized: "已完成 · \(total)")
        case .failed: detail.text = isUpload ? String(localized: "上传失败 · 点击重试") : String(localized: "下载失败")
        }
        retry.isHidden = item.status != .failed || !isUpload
        cancel.isHidden = item.status == .done
        cancel.accessibilityName = isPending ? String(localized: "取消传输") : String(localized: "移除", comment: "从传输列表移除")
        cancel.toolTip = cancel.accessibilityName
        done.isHidden = item.status != .done
    }
}

/// 工作区状态栏还是 SwiftUI，从这里放进去。
struct SFTPTransfersDock: View {
    let model: FileBrowserModel
    var body: some View { AppKitInlineHost { TransfersDock(model: model) } }
}
