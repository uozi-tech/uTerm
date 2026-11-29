import SwiftUI
import Synchronization
#if os(iOS)
import UIKit
#endif

/// 界面字号跟着系统「文字大小」（Dynamic Type）走（iOS）。Mac 没有这个设置，一律按给的字号。
///
/// 为什么不直接用系统的：`Font.system(size:)` 是定死的；`Font.custom(_:size:relativeTo:)` 取不到字体时回落的
/// 系统字体不带字重和光学尺寸（量过，字宽对不上）。所以字号自己按 `UIFontMetrics` 放大，档位记在这一份里：
/// 根视图从环境同步（iOS 的 `mTracksDynamicType()`），视图在 body 里建字体时读了它，档位一变就跟着重画。
/// 局部的 `.dynamicTypeSize(...)` 管不到这里：定高的栏（标签条、分段、工具栏）要封顶，就在建字体时传 `upTo:`。
///
/// 两端共用的样式（Claude 历史、对话记录）也走它（`Font.scaledSystem`），它们的字号函数是 nonisolated 的，
/// 所以这里不绑主线程：档位用锁护着，观察靠 `ObservationRegistrar`。
nonisolated final class AppTextScale: Observable, @unchecked Sendable {
    static let shared = AppTextScale()

    private let registrar = ObservationRegistrar()
    private struct CacheKey: Hashable {
        var size: CGFloat
        var type: DynamicTypeSize
    }
    private struct State {
        var size: DynamicTypeSize = .large
        var cache: [CacheKey: CGFloat] = [:]
    }
    private let state = Mutex(State())

    var dynamicTypeSize: DynamicTypeSize {
        get {
            registrar.access(self, keyPath: \.dynamicTypeSize)
            return state.withLock { $0.size }
        }
        set {
            guard state.withLock({ $0.size }) != newValue else { return }
            registrar.withMutation(of: self, keyPath: \.dynamicTypeSize) {
                state.withLock { $0 = State(size: newValue) }
            }
        }
    }

    /// 默认档（「大」）下是 `size` 的字号，在此刻的档位下有多大；档位最多算到 `limit`
    /// （定高的栏放不下辅助功能档时封顶，那一档往上不再变大）。
    func scaled(_ size: CGFloat, upTo limit: DynamicTypeSize = .accessibility5) -> CGFloat {
        #if os(iOS)
        let type = min(dynamicTypeSize, limit)
        guard type != .large else { return size }
        let key = CacheKey(size: size, type: type)
        if let hit = state.withLock({ $0.cache[key] }) { return hit }
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(type))
        let value = UIFontMetrics(forTextStyle: AppTextStyle.nearest(to: size))
            .scaledValue(for: size, compatibleWith: traits)
        state.withLock { $0.cache[key] = value }
        return value
        #else
        return size
        #endif
    }
}

#if os(iOS)
/// 字号缩放跟哪个文本样式：取默认字号最接近的那个（各样式在大字号档放大的比例不同，小字放得少一些）。
nonisolated enum AppTextStyle {
    /// 各样式在默认档（「大」）下的字号，见 HIG 的 Dynamic Type 字号表。
    static let defaults: [(style: UIFont.TextStyle, size: CGFloat)] = [
        (.caption2, 11), (.caption1, 12), (.footnote, 13), (.subheadline, 15),
        (.callout, 16), (.body, 17), (.title3, 20), (.title2, 22), (.title1, 28), (.largeTitle, 34),
    ]

    static func nearest(to size: CGFloat) -> UIFont.TextStyle {
        defaults.min { abs($0.size - size) < abs($1.size - size) }?.style ?? .body
    }
}
#endif

extension Font {
    /// 系统字体，字号跟着「文字大小」缩放（见 `AppTextScale`）；默认档与 `.system(size:weight:design:)` 逐点相同，
    /// Mac 上就是它。定尺寸的格子里的字（键帽、头像缩写、图标）别用。
    /// `upTo` 是放大的上限档位（见 `AppTextScale.scaled(_:upTo:)`）。
    nonisolated static func scaledSystem(size: CGFloat, weight: Font.Weight = .regular,
                                         design: Font.Design = .default,
                                         upTo limit: DynamicTypeSize = .accessibility5) -> Font {
        .system(size: AppTextScale.shared.scaled(size, upTo: limit), weight: weight, design: design)
    }
}
