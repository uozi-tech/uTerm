import CoreGraphics
import Foundation

/// 图片预览的缩放规则：适应格子的比例、上下限、步进档位、双击切换目标。
/// 纯几何计算，不依赖 AppKit / UIKit。
nonisolated enum ImagePreviewZoom {
    /// 最大放大倍数（800%）。
    static let maxScale: CGFloat = 8
    /// 常规最小缩小倍数（10%）；大图适应格子时比 10% 还小则放宽到适应比例。
    static let floorScale: CGFloat = 0.1

    /// 适应格子时的四周留白：横边留呼吸，上下避开右上角的关闭钮与底部的浮动缩放条。
    static let horizontalInset: CGFloat = 16
    static let verticalInset: CGFloat = 48

    /// 步进按钮（`−` / `+`）走的标准档位。
    private static let presetStops: [CGFloat] = [
        0.1, 0.15, 0.2, 0.25, 0.33, 0.5, 0.67, 0.75,
        1.0, 1.25, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0,
    ]

    /// 相邻档位至少拉开 8%，避免当前比例紧挨某一档时点一下几乎看不出变化。
    private static let stepThreshold: CGFloat = 1.08

    /// 图片在给定视口里「适应窗口」的比例：大图等比缩小到留白内，小图保持 1:1（不默认拉糊）。
    /// 视口或图片尺寸还没量出来时回退到 `1`。
    static func fitScale(imageSize: CGSize,
                         viewportSize: CGSize,
                         horizontalInset: CGFloat = Self.horizontalInset,
                         verticalInset: CGFloat = Self.verticalInset) -> CGFloat {
        guard imageSize.width > 0, imageSize.height > 0,
              viewportSize.width > 0, viewportSize.height > 0 else {
            return 1
        }
        // 格子被拖得很窄很矮时按比例收紧留白，保证可用区域恒为正。
        let hMargin = min(horizontalInset, viewportSize.width * 0.1)
        let vMargin = min(verticalInset, viewportSize.height * 0.15)
        let availableWidth = max(1, viewportSize.width - hMargin * 2)
        let availableHeight = max(1, viewportSize.height - vMargin * 2)
        let raw = min(availableWidth / imageSize.width, availableHeight / imageSize.height)
        return max(0.01, min(1, raw))
    }

    /// 当前图片与视口允许的最小比例：至少能缩到 10%，超大图适应比例更小时跟着放宽。
    static func minScale(fitScale: CGFloat) -> CGFloat {
        max(0.01, min(floorScale, fitScale))
    }

    /// 把任意比例夹在合法范围内。
    static func clamp(_ scale: CGFloat, fitScale: CGFloat) -> CGFloat {
        min(maxScale, max(minScale(fitScale: fitScale), scale))
    }

    /// 含 `fitScale` 在内的有序档位表（`fitScale` 与既有档位相差超过 5% 时并入，方便步进路过适应档）。
    static func stops(fitScale: CGFloat) -> [CGFloat] {
        let lower = minScale(fitScale: fitScale)
        var list = presetStops.filter { $0 >= lower - 0.0001 && $0 <= maxScale + 0.0001 }
        let clampedFit = clamp(fitScale, fitScale: fitScale)
        let nearExisting = list.contains { abs($0 - clampedFit) / max(clampedFit, 0.01) < 0.05 }
        if !nearExisting {
            list.append(clampedFit)
        }
        if list.first.map({ $0 > lower + 0.0001 }) ?? true {
            list.append(lower)
        }
        list.sort()
        return list
    }

    /// 点「放大」去的下一档。
    static func stepIn(from current: CGFloat, fitScale: CGFloat) -> CGFloat {
        let clamped = clamp(current, fitScale: fitScale)
        for stop in stops(fitScale: fitScale) where stop > clamped * stepThreshold {
            return min(maxScale, stop)
        }
        return maxScale
    }

    /// 点「缩小」去的上一档。
    static func stepOut(from current: CGFloat, fitScale: CGFloat) -> CGFloat {
        let clamped = clamp(current, fitScale: fitScale)
        for stop in stops(fitScale: fitScale).reversed() where stop < clamped / stepThreshold {
            return max(minScale(fitScale: fitScale), stop)
        }
        return minScale(fitScale: fitScale)
    }

    /// 双击画面的切换目标：
    /// - 大图（`fitScale < 1`）：适应态 ↔ 1:1（100%）；手动缩放到别处时先回适应态。
    /// - 小图（本身在 100% 就装得下）：100% ↔ 200%。
    static func doubleClickTarget(current: CGFloat, isFitting: Bool, fitScale: CGFloat) -> (scale: CGFloat, fits: Bool) {
        if fitScale < 0.99 {
            if isFitting || abs(current - fitScale) <= 0.01 {
                return (1.0, false)
            }
            return (fitScale, true)
        } else {
            if isFitting || abs(current - 1.0) <= 0.01 {
                return (min(maxScale, 2.0), false)
            }
            return (1.0, true)
        }
    }

    /// 百分比读数（四舍五入到整数，最小 1%）。
    static func percent(for scale: CGFloat) -> Int {
        max(1, Int((scale * 100).rounded()))
    }
}
