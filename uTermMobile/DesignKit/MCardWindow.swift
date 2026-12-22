import SwiftUI
import UIKit

/// 很多张等高卡片的网格，放在外层的 `ScrollView` 里：卡片仍是 SwiftUI 的，只有露出来的（上下各多一截）才建视图，
/// 滚走的收回来给别的卡片用。列数、间距、连成一整块的样子都同 `MCardGrid`。
///
/// 每张卡一样高，所以总高一开始就是准的。`MCardGrid` 懒加载要估高、滚动中不断修正，会把整块内容挪位（见
/// `MCardList.lazy`）；不懒加载又得把卡片全建出来，120 台主机打开一次 400 ms、滚一步 10 ms
///（`docs/scroll-perf-findings.md`）。
///
/// 辅助功能字号下名字会折行、不再等高，退回 `MCardGrid`；那时 `menu` 不管用，长按菜单由卡片自己挂。
struct MCardWindow<ID: Hashable, Card: View>: View {
    let ids: [ID]
    var minColumnWidth: CGFloat = M.cardMinColumnWidth
    /// 只排得下一列时连成一整块列表，同 `MCardGrid.joinsSingleColumn`。
    var joinsSingleColumn = false
    /// 长按第几张卡弹什么菜单，弹的时候才调。整个网格只挂一个长按交互：每张卡各挂一个 `.contextMenu` 时，滚动中换一张卡
    /// 要多花几毫秒。
    var menu: ((Int) -> [UIMenuElement])?
    @ViewBuilder let card: (Int) -> Card

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 退回 `MCardGrid` 时，不超过这么多张就不用懒加载。
    private static var eagerLimit: Int { 120 }

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            MCardGrid(minColumnWidth: minColumnWidth, lazy: ids.count > Self.eagerLimit, joinsSingleColumn: joinsSingleColumn) {
                ForEach(Array(ids.enumerated()), id: \.element) { index, _ in card(index) }
            }
        } else {
            MCardWindowGrid(ids: ids, minColumnWidth: minColumnWidth, joinsSingleColumn: joinsSingleColumn, menu: menu, card: card)
        }
    }
}

private struct MCardWindowGrid<ID: Hashable, Card: View>: UIViewRepresentable {
    let ids: [ID]
    let minColumnWidth: CGFloat
    let joinsSingleColumn: Bool
    let menu: ((Int) -> [UIMenuElement])?
    let card: (Int) -> Card

    func makeUIView(context: Context) -> MCardWindowView { MCardWindowView() }

    func updateUIView(_ view: MCardWindowView, context: Context) {
        let environment = context.environment.forHosting
        view.menu = menu
        view.update(count: ids.count, minColumnWidth: minColumnWidth, joinsSingleColumn: joinsSingleColumn,
                    textSize: environment.dynamicTypeSize,
                    isRightToLeft: environment.layoutDirection == .rightToLeft) { index, columns, joined in
            AnyView(MHostedContent(environment: environment) {
                card(index).environment(\.mCardGridColumns, columns).environment(\.mCardGridJoined, joined)
            }.id(ids[index]))
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MCardWindowView, context: Context) -> CGSize? {
        let width = min(max(proposal.width ?? 320, 0), 10_000)
        return CGSize(width: width, height: uiView.height(for: width))
    }
}

private final class MCardWindowView: UIView, UIContextMenuInteractionDelegate {
    private typealias Cell = UIView & UIContentView

    /// 视口外多建这么高：快滑时下一行已经在了，读屏往下划也有得念。
    private static let margin: CGFloat = 300

    private struct Grid: Equatable {
        let columns: Int
        let isJoined: Bool
        let spacing: CGFloat
        let card: CGSize
    }

    private var count = 0
    private var minColumnWidth: CGFloat = 0
    private var joinsSingleColumn = false
    private var textSize = DynamicTypeSize.large
    private var isRightToLeft = false
    private var card: (_ index: Int, _ columns: Int, _ joined: Bool) -> AnyView = { _, _, _ in AnyView(EmptyView()) }
    /// 建着的卡片是按哪种排法建的。
    private var placed: Grid?
    private var shown: [Int: Cell] = [:]
    private var spare: [Cell] = []
    private var measured: (width: CGFloat, joined: Bool, textSize: DynamicTypeSize, height: CGFloat)?
    private var offsetObservation: NSKeyValueObservation?

    var menu: ((Int) -> [UIMenuElement])? {
        didSet {
            if menu != nil, interactions.isEmpty { addInteraction(UIContextMenuInteraction(delegate: self)) }
        }
    }

    func update(count: Int, minColumnWidth: CGFloat, joinsSingleColumn: Bool, textSize: DynamicTypeSize, isRightToLeft: Bool,
                card: @escaping (_ index: Int, _ columns: Int, _ joined: Bool) -> AnyView) {
        self.count = count
        self.minColumnWidth = minColumnWidth
        self.joinsSingleColumn = joinsSingleColumn
        self.textSize = textSize
        self.isRightToLeft = isRightToLeft
        self.card = card
        if let placed { refill(placed) }
        setNeedsLayout()
    }

    func height(for width: CGFloat) -> CGFloat {
        guard count > 0, width > 0 else { return 0 }
        let grid = grid(width)
        let rows = (count + grid.columns - 1) / grid.columns
        return CGFloat(rows) * (grid.card.height + grid.spacing) - grid.spacing
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        var ancestor = superview
        while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
        offsetObservation = window == nil ? nil : (ancestor as? UIScrollView)?.observe(\.contentOffset) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.placeVisibleCards() }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeVisibleCards()
    }

    /// 读屏按显示顺序念，不按建出来的先后。
    override var accessibilityElements: [Any]? {
        get { shown.sorted { $0.key < $1.key }.map(\.value) }
        set {}
    }

    // MARK: 长按菜单

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let menu, let index = shown.first(where: { $0.value.frame.contains(location) })?.key else { return nil }
        let items = menu(index)
        return UIContextMenuConfiguration(identifier: index as NSNumber, previewProvider: nil) { _ in UIMenu(children: items) }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        preview(identifier)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                dismissalPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        preview(identifier)
    }

    /// 浮起来的那块是卡片的圆角。连成一整块时行自己没有底，补上。
    private func preview(_ identifier: any NSCopying) -> UITargetedPreview? {
        guard let index = (identifier as? NSNumber)?.intValue, let cell = shown[index], cell.window != nil else { return nil }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = placed?.isJoined == true ? UIColor(M.card) : .clear
        parameters.visiblePath = UIBezierPath(cgPath: RoundedRectangle(cornerRadius: MRadius.card).path(in: cell.bounds).cgPath)
        return UITargetedPreview(view: cell, parameters: parameters)
    }

    // MARK: 排布

    private func grid(_ width: CGFloat) -> Grid {
        let columns = mCardColumns(for: width, minColumnWidth: minColumnWidth)
        let joined = joinsSingleColumn && columns == 1
        let spacing = joined ? 0 : mCardSpacing(for: width)
        let cardWidth = max(0, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        return Grid(columns: columns, isJoined: joined, spacing: spacing,
                    card: CGSize(width: cardWidth, height: cardHeight(width: cardWidth, columns: columns, joined: joined)))
    }

    private func cardHeight(width: CGFloat, columns: Int, joined: Bool) -> CGFloat {
        if let measured, measured.width == width, measured.joined == joined, measured.textSize == textSize { return measured.height }
        let sample = configuration(0, columns: columns, joined: joined).makeContentView()
        let height = sample.systemLayoutSizeFitting(CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                                                    withHorizontalFittingPriority: .required,
                                                    verticalFittingPriority: .fittingSizeLevel).height
        measured = (width, joined, textSize, height)
        return height
    }

    private func configuration(_ index: Int, columns: Int, joined: Bool) -> some UIContentConfiguration {
        let content = card(index, columns, joined)
        return UIHostingConfiguration { content }.margins(.all, 0).minSize(width: 0, height: 0)
    }

    private func refill(_ grid: Grid) {
        for (index, cell) in shown where index < count {
            cell.configuration = configuration(index, columns: grid.columns, joined: grid.isJoined)
        }
    }

    private func placeVisibleCards() {
        guard window != nil, bounds.width > 0, count > 0 else { return shrink(to: 0..<0) }
        let grid = grid(bounds.width)
        if placed != grid {
            if placed?.columns != grid.columns || placed?.isJoined != grid.isJoined { refill(grid) }
            placed = grid
            // 连成一整块时底和圆角画在网格上，行自己透明。
            backgroundColor = grid.isJoined ? UIColor(M.card) : .clear
            layer.cornerRadius = grid.isJoined ? MRadius.card : 0
            layer.cornerCurve = .continuous
            clipsToBounds = grid.isJoined
        }
        let stride = grid.card.height + grid.spacing
        var ancestor = superview
        while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
        let visible = (ancestor.map { convert($0.bounds, from: $0) } ?? bounds).insetBy(dx: 0, dy: -Self.margin)
        let firstRow = max(0, Int((visible.minY / stride).rounded(.down)))
        let lastRow = max(firstRow, Int((visible.maxY / stride).rounded(.up)))
        let first = min(count, firstRow * grid.columns)
        let range = first..<min(count, max(first, lastRow * grid.columns))
        shrink(to: range)
        for index in range {
            let cell = shown[index] ?? makeCell(index, grid)
            let column = isRightToLeft ? grid.columns - 1 - index % grid.columns : index % grid.columns
            let frame = CGRect(x: CGFloat(column) * (grid.card.width + grid.spacing),
                               y: CGFloat(index / grid.columns) * stride,
                               width: grid.card.width, height: grid.card.height)
            if cell.frame != frame { cell.frame = frame }
        }
    }

    private func shrink(to range: Range<Int>) {
        for (index, cell) in shown where !range.contains(index) {
            shown[index] = nil
            cell.removeFromSuperview()
            spare.append(cell)
        }
    }

    private func makeCell(_ index: Int, _ grid: Grid) -> Cell {
        let configuration = configuration(index, columns: grid.columns, joined: grid.isJoined)
        let cell: Cell
        if let reused = spare.popLast() {
            cell = reused
            cell.configuration = configuration
        } else {
            cell = configuration.makeContentView()
        }
        addSubview(cell)
        shown[index] = cell
        return cell
    }
}

/// 另起的宿主（网格里的一张卡片）里的 SwiftUI 内容：用外层整份环境，外观除外，外观用宿主自己此刻的。
///
/// 切换深浅色时外层的环境和宿主的外观分两步到。外观也照外层的抄，里面的字会停在旧的颜色上（黑底黑字）；
/// 用宿主自己的，两样同时变。
///
/// `content` 在这里的 `body` 里求，读到的 `@Observable` 由这一份内容自己订阅。
struct MHostedContent<Content: View>: View {
    let environment: EnvironmentValues
    @ViewBuilder let content: () -> Content

    @Environment(\.colorScheme) private var hostScheme

    var body: some View {
        content().environment(\.self, hosted)
    }

    private var hosted: EnvironmentValues {
        var values = environment
        values.colorScheme = hostScheme
        return values
    }
}
