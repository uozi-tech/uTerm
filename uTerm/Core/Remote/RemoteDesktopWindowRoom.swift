import CoreGraphics

/// 手机上只看一个窗口时（窗口模式），窗口在屏幕长边的两端各让出一截：窗口的四个角不进屏幕圆角，也不被摄像头开孔压住。
///
/// 竖握收上下，左右照旧铺满（本来就窄）；横握收左右，上下也各让一小截（2026-12-28 user：先定只收长边，Duo 上看过之后
/// 「上下也得补」）。让出来的地方用窗口边缘的颜色补满（`RemoteDesktopWindowEdgeFill`），不留黑边；窗口按收短后的大小请
/// Mac 去调，不缩放画面，「最清晰」仍是一比一。
nonisolated enum RemoteDesktopWindowRoom {
    /// 窗口自己的角也是圆的（带工具栏的窗口 26 点，按「最清晰」画到手机上约 17 点），角尖那一点空白不用让。
    /// 圆角小一些的窗口，被切掉的也只有角尖最外面不到 2 点。
    static let windowCorner: CGFloat = 17
    /// 圆角小到让出来不足这么多就不让：iPad 这类小圆角只切得到窗口自己的圆角，碰不到里面的东西。
    static let minimum: CGFloat = 20
    /// 横握时上下各让这么多：贴着屏幕上下沿时标题栏、状态栏顶到边框上，和让开了一截的左右不相称。
    static let landscapeMargin: CGFloat = 14
    /// 灵动岛那一头最多让这么多（iPhone 16/17/18 Pro 静止时是 62pt）：岛上有活动时系统报的区域会变大，跟着变就得一次次请
    /// Mac 重调窗口。
    static let islandLimit: CGFloat = 62
    /// 圆形开孔（Duo 外屏的摄像头，到 66pt）最多让这么多：同一处系统还会报一块放状态图标的方框，比孔大得多。
    static let holeLimit: CGFloat = 68
    /// 长不到宽的这么多倍就算圆形开孔。
    static let holeShape: CGFloat = 1.8

    /// 窗口的一头贴着半径 `radius` 的屏幕圆角、短边又铺满时，至少要往里收多少。
    static func clearance(radius: CGFloat) -> CGFloat {
        let needed = (radius * RemoteDesktopWindowCornerRoom.curveAllowance - windowCorner).rounded(.up)
        return needed >= minimum ? needed : 0
    }

    /// 四条边各让多少：长边的两端让开圆角和开孔，横握时上下再让 `landscapeMargin`。
    /// - Parameters:
    ///   - screen: 画布（整块屏幕）的大小。
    ///   - corners: 画布四个角各落在多大的屏幕圆角里。
    ///   - cutouts: 摄像头开孔从各条边伸进来多深（见 `cutouts`），短边上的不理会。
    static func insets(screen: CGSize, corners: RemoteDesktopCornerRadii,
                       cutouts: RemoteDesktopEdgeInsets = .zero) -> RemoteDesktopEdgeInsets {
        guard screen.width > 0, screen.height > 0 else { return .zero }
        func end(_ a: CGFloat, _ b: CGFloat, _ cutout: CGFloat) -> CGFloat {
            max(clearance(radius: max(a, b)), cutout).rounded(.up)
        }
        var insets = RemoteDesktopEdgeInsets.zero
        if screen.height >= screen.width {
            insets.top = end(corners.topLeft, corners.topRight, cutouts.top)
            insets.bottom = end(corners.bottomLeft, corners.bottomRight, cutouts.bottom)
        } else {
            insets.left = end(corners.topLeft, corners.bottomLeft, cutouts.left)
            insets.right = end(corners.topRight, corners.bottomRight, cutouts.right)
            if insets != .zero { insets.top = landscapeMargin; insets.bottom = landscapeMargin }
        }
        // 分屏时画布可能很扁：让掉一大半还不如照旧铺满。
        guard insets.left + insets.right < screen.width * 0.3, insets.top + insets.bottom < screen.height * 0.3 else { return .zero }
        return insets
    }

    /// 摄像头开孔从各条边伸进来多深。
    /// - Parameters:
    ///   - holes: 系统报的开孔（iOS 27.1 起的「遮挡」保留区，画布坐标）。
    ///   - safe: 没有上面那份时按安全区猜（调用方已去掉不是开孔的部分）。横握时两边一样宽，不知道岛在哪头，两头都让。
    static func cutouts(screen: CGSize, holes: [CGRect], safe: RemoteDesktopEdgeInsets) -> RemoteDesktopEdgeInsets {
        guard !holes.isEmpty else {
            return RemoteDesktopEdgeInsets(left: min(islandLimit, safe.left), top: min(islandLimit, safe.top),
                                           right: min(islandLimit, safe.right), bottom: 0)
        }
        var result = RemoteDesktopEdgeInsets.zero
        for hole in holes where hole.width > 0 && hole.height > 0 {
            let long = max(hole.width, hole.height), short = min(hole.width, hole.height)
            let limit = long < short * holeShape ? holeLimit : islandLimit
            if screen.height >= screen.width {
                if hole.midY < screen.height / 4 { result.top = max(result.top, min(limit, hole.maxY)) }
                if hole.midY > screen.height * 3 / 4 { result.bottom = max(result.bottom, min(limit, screen.height - hole.minY)) }
            } else {
                if hole.midX < screen.width / 4 { result.left = max(result.left, min(limit, hole.maxX)) }
                if hole.midX > screen.width * 3 / 4 { result.right = max(result.right, min(limit, screen.width - hole.minX)) }
            }
        }
        return result
    }

    /// 画布去掉两端让出来的之后，窗口能占多大。
    static func room(_ screen: CGSize, insets: RemoteDesktopEdgeInsets) -> CGSize {
        CGSize(width: max(0, screen.width - insets.left - insets.right),
               height: max(0, screen.height - insets.top - insets.bottom))
    }
}

/// 窗口四周让出来的地方怎么补：把画面最边上那一截拉开，盖满空出来的部分，看起来窗口一直伸到屏幕边。
///
/// 几何都是视图坐标。每一段都是「露出 `clip` 这一块，整张画面拉成 `picture` 那么大」，和菜单栏收窄（`RemoteDesktopMenuBarFit`）
/// 同一种画法。窗口的四个角在画面里是黑的（采集的是不透明的画面，圆角外面没有东西），所以：
///
/// - 画面自己切成圆角（`cornerRadius`），露出垫在下面的 `corners`；
/// - `corners` 四块取的是离角 `cornerBlock` 远的颜色，不取角上那点黑；
/// - `edges` 四段取中间那一长截，盖在画面上面、压住画面边缘一点点（窗口最外圈有一道细线）。
nonisolated struct RemoteDesktopWindowEdgeFill: Equatable {
    struct Piece: Equatable {
        var clip: CGRect
        var picture: CGRect

        static let none = Piece(clip: .zero, picture: .zero)
    }

    /// 左、上、右、下。没空出来的那边 `clip` 是空的。
    var edges: [Piece]
    /// 左上、右上、左下、右下。挨着的两边都没空出来的那个是空的。
    var corners: [Piece]
    /// 画面自己的圆角（视图点）。
    var cornerRadius: CGFloat

    // 以下都是 Mac 的点。
    /// 从离画面边这么远的地方开始取色：最外圈是窗口的描边。
    static let sampleStart: CGFloat = 3
    /// 取这么宽的一截拉开。
    static let sampleLength: CGFloat = 4
    /// 取色的那一截上，离角这么近还可能是黑的（窗口圆角 26 点，离边 3 点处黑到约 15 点）。
    static let cornerBlock: CGFloat = 16
    /// 画面切多大的圆角：比系统里最大的窗口圆角（26 点）再大一点，窗口最外圈的描边也一起切掉，不留一道弧线。再大就会切到
    /// 没有工具栏的小标题栏里的关闭按钮。圆角小的窗口多切掉的一点由垫在下面的颜色补上。
    static let windowRadius: CGFloat = 30
    /// 补的颜色压住画面边缘多少。
    static let overlap: CGFloat = 2

    /// 一个方向上的一段：从 `clip` 起露出 `size` 长，整张画面从 `picture` 起拉成 `total` 长。
    private struct Span {
        var clip: CGFloat, size: CGFloat, picture: CGFloat, total: CGFloat
    }

    /// 一个方向（横或竖）上画面在视图里的位置，和它在 Mac 上有多长。
    private struct Axis {
        var start: CGFloat, length: CGFloat, points: CGFloat, view: CGFloat
        var scale: CGFloat { length / points }
        var end: CGFloat { start + length }
        func gap(low: Bool) -> CGFloat { low ? start : view - end }

        /// 露出来的 [clip, clip + size] 正好是画面上从 `sample`（Mac 点）起 `sampleLength` 那一截。
        private func stretched(clip: CGFloat, size: CGFloat, sample: CGFloat) -> Span {
            let factor = size / sampleLength
            return Span(clip: clip, size: size, picture: clip - sample * factor, total: points * factor)
        }

        /// 从视图边（没空出来就从画面边）盖到画面里 `inside` 点深，颜色取离边 `sample` 点的那一截。
        func outside(low: Bool, inside: CGFloat, sample: CGFloat) -> Span {
            let size = max(0, gap(low: low)) + inside * scale
            return stretched(clip: low ? min(start, 0) : end - inside * scale, size: size,
                             sample: low ? sample : points - sample - sampleLength)
        }

        /// 去掉两头各 `cornerBlock`，中间不拉伸：分隔线、标题栏的下沿接得上。
        var middle: Span {
            Span(clip: start + cornerBlock * scale, size: length - 2 * cornerBlock * scale, picture: start, total: length)
        }
    }

    /// - Parameters:
    ///   - picture: 画面此刻在视图里的位置（可能放大着）。
    ///   - content: 窗口多大（Mac 的点）。
    init?(picture: CGRect, content: CGSize, view: CGSize) {
        guard min(content.width, content.height) > Self.windowRadius * 4, picture.width > 0, picture.height > 0 else { return nil }
        let x = Axis(start: picture.minX, length: picture.width, points: content.width, view: view.width)
        let y = Axis(start: picture.minY, length: picture.height, points: content.height, view: view.height)
        func piece(_ x: Span, _ y: Span) -> Piece {
            Piece(clip: CGRect(x: x.clip, y: y.clip, width: x.size, height: y.size),
                  picture: CGRect(x: x.picture, y: y.picture, width: x.total, height: y.total))
        }
        func open(_ axis: Axis, _ low: Bool) -> Bool { axis.gap(low: low) > 0.5 }
        func edge(_ axis: Axis, _ low: Bool) -> Span { axis.outside(low: low, inside: Self.overlap, sample: Self.sampleStart) }
        edges = [open(x, true) ? piece(edge(x, true), y.middle) : .none,
                 open(y, true) ? piece(x.middle, edge(y, true)) : .none,
                 open(x, false) ? piece(edge(x, false), y.middle) : .none,
                 open(y, false) ? piece(x.middle, edge(y, false)) : .none]
        guard edges.contains(where: { $0 != .none }) else { return nil }
        // 角上的颜色横着取得离边近、竖着取得离角远：多半是标题栏、状态栏自己的底色。
        corners = [(true, true), (false, true), (true, false), (false, false)].map { left, top in
            guard open(x, left) || open(y, top) else { return .none }
            return piece(x.outside(low: left, inside: Self.windowRadius, sample: Self.sampleStart),
                         y.outside(low: top, inside: Self.windowRadius, sample: Self.cornerBlock))
        }
        cornerRadius = Self.windowRadius * x.scale
    }
}
