import CoreGraphics
import Foundation

/// 快捷面板上的功能怎么排、手指选中了哪个：从上到下一列，中间几个离手指远一点、两头近一点，像绕着拇指展开。
nonisolated struct RemoteQuickPanelLayout: Equatable {
    /// 手指在哪儿呼出的。
    let origin: CGPoint
    /// 往哪边展开：1 往右（手指在左边），-1 往左。
    let direction: CGFloat
    /// 每一项靠手指那一端的中点（图标的位置），从上到下。
    let anchors: [CGPoint]
    /// 每一项多宽、多高。
    let itemSize: CGSize

    static let maxWidth: CGFloat = 190
    static let spacing: CGFloat = 58
    static let minSpacing: CGFloat = 40
    static let maxHeight: CGFloat = 48
    /// 上下两项之间留的缝。
    static let gap: CGFloat = 6

    /// 这么高最多放得下几项。
    static func capacity(height: CGFloat) -> Int { max(1, Int((height + gap) / minSpacing)) }

    /// 手指走不到这么远不算选（也是「滑回原处取消」的范围）。
    static let deadZone: CGFloat = 26
    private static let near: CGFloat = 44
    private static let bulge: CGFloat = 30

    /// - Parameter bounds: 可以放的范围（让开安全区、键盘条）。
    init(origin: CGPoint, direction: CGFloat, count: Int, in bounds: CGRect) {
        self.origin = origin
        self.direction = direction
        guard count > 0 else {
            anchors = []
            itemSize = .zero
            return
        }
        let step = count > 1 ? min(Self.spacing, max(Self.minSpacing, (bounds.height + Self.gap) / CGFloat(count))) : 0
        let height = min(Self.maxHeight, step > 0 ? step - Self.gap : Self.maxHeight)
        let span = step * CGFloat(count - 1)
        let top = min(max(origin.y - span / 2, bounds.minY + height / 2), bounds.maxY - height / 2 - span)
        let start = origin.x + direction * (Self.near + Self.bulge)
        let end = direction > 0 ? bounds.maxX : bounds.minX
        let width = min(Self.maxWidth, max(60, (end - start) * direction - Self.gap))
        itemSize = CGSize(width: width, height: height)
        anchors = (0..<count).map { index in
            let t = count > 1 ? CGFloat(index) / CGFloat(count - 1) * 2 - 1 : 0
            return CGPoint(x: origin.x + direction * (Self.near + Self.bulge * (1 - t * t)), y: top + step * CGFloat(index))
        }
    }

    func frame(_ index: Int) -> CGRect {
        let anchor = anchors[index]
        return CGRect(x: direction > 0 ? anchor.x : anchor.x - itemSize.width, y: anchor.y - itemSize.height / 2,
                      width: itemSize.width, height: itemSize.height)
    }

    /// 手指在 `point` 时选中的是第几项；还在原处附近、或往屏幕边上推回去了，是 nil。
    func selection(at point: CGPoint) -> Int? {
        let dx = (point.x - origin.x) * direction, dy = point.y - origin.y
        guard dx > -Self.deadZone, hypot(dx, dy) >= Self.deadZone else { return nil }
        // 只看上下离哪一项近。
        return anchors.indices.min { abs(anchors[$0].y - point.y) < abs(anchors[$1].y - point.y) }
    }
}
