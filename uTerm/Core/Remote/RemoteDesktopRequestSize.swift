import CoreGraphics
import Foundation

/// 手机向 Mac 要多大的画面（`RemoteDesktopStartRequest.maxWidth` / `maxHeight`，与方向无关）。
///
/// 这个框有两个用处：接着显示器的 Mac 把屏幕等比套进去定视频尺寸；没接显示器的 Mac 按它的**宽高比**建虚拟屏
/// （`RemoteHeadlessDisplay`）。比例按横屏时的画布算，以免虚拟屏与画布比例不同而留黑边。
/// 手机横屏时工具栏浮在画面上，画布占满整个窗口，`barHeight` 和 `topInset` 都传 0。
///
/// **大小就是画布的像素数**（2026-11-18 起，`pixelExact`）。原先要的是「比例按画布、大小不小于整块屏幕的像素」，
/// 比画布实际显示的多出约 8%：接着显示器的 Mac 先把屏幕缩到这个尺寸，手机再缩一次才放进画布，后一次是显示层的
/// 双线性缩放，每个像素都被重新采样，字发软。按画布的像素数要，Mac 一次缩到位，手机一比一显示
/// （`RemoteDesktopViewport.nativeSize`）。放大后的清晰度不靠多要的这点余量：放大时 Mac 另按原生像素取看得见的
/// 那一块（`desktop-region`）。不支持取区域的老 Mac 照旧按原来的规则要。宽高取偶数：视频的宽高本来就是偶数；
/// 无显示器的 Mac 按「像素 ÷ 每点像素数」建虚拟屏，奇数会多出一个像素、整帧被缩一丝。
///
/// Mac 的屏总是横的，一律按横过来看时的画布算：竖着开的，转过来之后也正好铺满。
nonisolated struct RemoteDesktopRequestSize: Equatable, Sendable, Codable {
    var width: Int
    var height: Int

    /// 竖着开时估横过来的顶栏：顶边距里超出这个值的部分是竖握才有的（状态栏、灵动岛），横过来就没有了。
    static let landscapeTopInset: CGFloat = 16

    /// 横过来看时顶栏下面的画布（宽 ≥ 高）。
    /// - Parameters:
    ///   - screen: 整块屏幕（视图点，现在的方向）。
    ///   - barHeight: 顶栏现在的高度，含它的顶边距 `topInset`。
    static func landscapeCanvas(screen: CGSize, barHeight: CGFloat, topInset: CGFloat) -> CGSize {
        let long = max(screen.width, screen.height), short = min(screen.width, screen.height)
        let portrait = screen.height > screen.width
        let bar = portrait ? barHeight - topInset + min(topInset, landscapeTopInset) : barHeight
        return CGSize(width: long, height: max(0, short - max(0, bar)))
    }

    /// 报给 Mac 的「每个点几个像素」（`RemoteDesktopStartRequest.pointScale`）：无显示器的 Mac 拿画面的像素数除以它
    /// 定虚拟屏的点数。Mac 的虚拟屏每点最多渲染 2 个像素，3 倍屏的手机照实报 3 的话，虚拟屏只有画布三分之二的
    /// 像素，要放大 1.5 倍才铺满；报 2，虚拟屏的像素数正好是画布的像素数（屏上的东西是原来的三分之二大）。
    static func pointScale(displayScale: CGFloat) -> Double {
        min(Double(displayScale), RemoteDesktopWindowFit.macPixelsPerPoint)
    }

    /// - Parameters:
    ///   - scale: 屏幕的像素倍数。
    ///   - pixelExact: 按画布的像素数要（见类型注释）。false：老规则，比例按画布、大小不小于整块屏幕的像素和 1080p。
    static func fitting(screen: CGSize, scale: CGFloat, barHeight: CGFloat, topInset: CGFloat,
                        pixelExact: Bool = true) -> RemoteDesktopRequestSize {
        let long = max(screen.width, screen.height), short = min(screen.width, screen.height)
        let box = RemoteDesktopSession.requestedSize(longPixels: Int(long * scale), shortPixels: Int(short * scale))
        let canvas = landscapeCanvas(screen: screen, barHeight: barHeight, topInset: topInset)
        // 画布量不出来（还没排版）：退回整块屏幕的像素。
        guard canvas.width > 0, canvas.height > 0, canvas.width >= canvas.height else {
            return RemoteDesktopRequestSize(width: box.width, height: box.height)
        }
        if pixelExact {
            let width = Int((canvas.width * scale).rounded()) & ~1, height = Int((canvas.height * scale).rounded()) & ~1
            if width >= 2, height >= 2 { return RemoteDesktopRequestSize(width: width, height: height) }
        }
        // 比例取画布的，大小取能盖住 `box` 的最小一块。画布比屏幕扁，通常是短边不动、长边加长。
        let aspect = canvas.width / canvas.height
        let height = max(CGFloat(box.height), (CGFloat(box.width) / aspect).rounded(.up))
        return RemoteDesktopRequestSize(width: Int((height * aspect).rounded()), height: Int(height))
    }
}

/// 上次开屏实际要的画面尺寸，按这台设备的屏幕（视图点、现在的方向、像素倍数）记。
///
/// 记下全屏页排版稳定后的请求尺寸，下次点「查看并控制屏幕」时就能和界面动画同时开流。
nonisolated enum RemoteDesktopRequestSizeMemory {
    private static let limit = 8

    /// 横屏工具栏改为悬浮，旧尺寸扣过顶栏高度，不能再用来提前开流。
    static func key(screen: CGSize, scale: CGFloat) -> String {
        "\(Int(screen.width.rounded()))x\(Int(screen.height.rounded()))@\(Int((scale * 100).rounded()))#3"
    }

    static func load(screen: CGSize, scale: CGFloat,
                     defaults: UserDefaults = RemoteLocalState.defaults) -> RemoteDesktopRequestSize? {
        all(defaults)[key(screen: screen, scale: scale)]
    }

    static func save(_ size: RemoteDesktopRequestSize, screen: CGSize, scale: CGFloat,
                     defaults: UserDefaults = RemoteLocalState.defaults) {
        var sizes = all(defaults)
        let key = key(screen: screen, scale: scale)
        guard sizes[key] != size else { return }
        sizes[key] = size
        // 一台设备只有几种屏幕（Duo 内外屏、横竖），留几条就够。
        if sizes.count > limit { sizes = Dictionary(uniqueKeysWithValues: sizes.sorted { $0.key < $1.key }.suffix(limit)) }
        if let data = try? JSONEncoder().encode(sizes) { defaults.set(data, forKey: DefaultsKey.remoteDesktopRequestSizes) }
    }

    private static func all(_ defaults: UserDefaults) -> [String: RemoteDesktopRequestSize] {
        guard let data = defaults.data(forKey: DefaultsKey.remoteDesktopRequestSizes) else { return [:] }
        return (try? JSONDecoder().decode([String: RemoteDesktopRequestSize].self, from: data)) ?? [:]
    }
}

/// 整屏远程桌面的原生 HiDPI 界面/文字缩放档位（驱动被控无头 Mac 的 2× 虚拟屏逻辑点数）。
nonisolated enum RemoteDesktopTextScale {
    static let standard = 1.0
    static let large = 1.25
    static let extraLarge = 1.5
    static let presets: [Double] = [standard, large, extraLarge]

    static func normalized(_ raw: Double) -> Double {
        guard raw.isFinite, raw > 0 else { return standard }
        return presets.min(by: { abs($0 - raw) < abs($1 - raw) }) ?? standard
    }

    static func stored(defaults: UserDefaults = RemoteLocalState.defaults) -> Double {
        let raw = defaults.double(forKey: DefaultsKey.remoteDesktopTextScale)
        return raw > 0 ? normalized(raw) : standard
    }
}
