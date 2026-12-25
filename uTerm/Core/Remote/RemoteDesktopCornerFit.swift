import CoreGraphics

/// 画布四个角各自落在多大的圆角里（视图点）：手机屏幕的物理圆角、Mac 窗口的圆角。0 = 直角。
nonisolated struct RemoteDesktopCornerRadii: Equatable {
    var topLeft: CGFloat = 0
    var topRight: CGFloat = 0
    var bottomLeft: CGFloat = 0
    var bottomRight: CGFloat = 0

    static let square = RemoteDesktopCornerRadii()

    init(topLeft: CGFloat = 0, topRight: CGFloat = 0, bottomLeft: CGFloat = 0, bottomRight: CGFloat = 0) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomLeft = bottomLeft
        self.bottomRight = bottomRight
    }

    init(all radius: CGFloat) {
        self.init(topLeft: radius, topRight: radius, bottomLeft: radius, bottomRight: radius)
    }

    var max: CGFloat { Swift.max(topLeft, topRight, bottomLeft, bottomRight) }
}

/// 画面四角的圆角：同一个半径，只切在 `corners` 里的那几个角上（`CALayer.maskedCorners` 的形状）。
nonisolated struct RemoteDesktopPictureCorners: Equatable {
    var radius: CGFloat
    var topLeft = false
    var topRight = false
    var bottomLeft = false
    var bottomRight = false

    static let square = RemoteDesktopPictureCorners(radius: 0)

    var isSquare: Bool { radius <= 0 || !(topLeft || topRight || bottomLeft || bottomRight) }
}

/// 「适配屏幕」躲开屏幕 / 窗口的圆角。
///
/// 画布铺满整屏（手机）或铺到窗口底边（Mac），四角落在屏幕 / 窗口的圆角里。普通的等比适配下画面的角
/// 如果落进了圆角弧线，按顺序试两种办法：
///
/// 1. **挪进黑边**：画面在某个方向比画布小（等比适配留下的黑边），就在这个方向上把画面往离圆角远的那头挪，
///    让两头的角各自躲开弧线，大小不变、角还是直角。尽量居中，只挪到刚好躲开为止。典型是 Duo 内屏上看 16:9
///    的外接屏：画布只有下面两个角是屏幕圆角，上下各有 ~50pt 黑边，画面往上挪一点就整块铺满宽度。
/// 2. **同心圆角**（iOS 26 的同心原则）：黑边不够挪，画面就离画布四边留一圈一样宽的窄边（`gap`）铺满，
///    自己的角切成同心圆角：半径 = 外面的圆角 − 画面角离画布两边较远的那个距离。两个圆心重合（四边都
///    只留 `gap` 时）或画面的圆心更靠里，画面的弧线就整个在外面的弧线以内。
///
/// 普通适配下角本来就在弧线外（另一个方向留着宽黑边）就照旧居中铺满，离外圆角比半径还远的角是直角。
///
/// 第 2 种只有 Mac 窗口用。手机上（`RemoteDesktopViewport.bleedsIntoCorners`）挪不开就贴边铺满、直角，
/// 落进屏幕圆角的那一点由屏幕自己切掉，不留那圈窄边。
nonisolated enum RemoteDesktopCornerFit {
    /// 画面离画布四边的窄边宽度（视图点）：与 `MBottomPanel` 离屏幕边的距离一致。
    static let gap: CGFloat = 8
    /// 判断画面的角在不在弧线里时，系统圆角是连续曲率（比同半径的圆弧更早开始弯），按放大的圆弧算。
    static let continuousAllowance: CGFloat = 1.2

    /// 直角的内容一角离视图两边分别为 `dx`、`dy` 时，是否完全在半径 `radius` 的（连续曲率）圆角之外。
    static func clears(dx: CGFloat, dy: CGFloat, radius: CGFloat) -> Bool {
        guard radius > 0 else { return true }
        let r = radius * continuousAllowance + 1
        if dx >= r || dy >= r { return true }
        let ox = r - dx, oy = r - dy
        return ox * ox + oy * oy <= r * r
    }

    /// 一个角在某个方向上至少要离边多远，才整个在（连续曲率）圆弧之外；它在另一个方向上离边 `other`。
    /// 和 `clears` 是同一个圆：`clears(other, 结果)` 正好成立。另一个方向出了视图（放大后）按贴边算：
    /// 角虽然出去了，画面那条边靠角的一段仍会被弧线切掉；也让放大时画面不在超出的那一刻跳回居中。
    static func clearance(other: CGFloat, radius: CGFloat) -> CGFloat {
        guard radius > 0 else { return 0 }
        let other = max(0, other)
        let r = radius * continuousAllowance + 1
        guard other < r else { return 0 }
        let o = r - other
        return r - (r * r - o * o).squareRoot()
    }

    /// 某个方向上画面离起点那条边多远：`slack` 是两头空余的总和，两头的角各要离边 `low` / `high` 才躲得开
    /// 圆弧。尽量居中，躲不开就往空的那头挪；两头加起来都不够时按要求的比例分（挪不开的角由同心圆角兜底）。
    static func offset(slack: CGFloat, low: CGFloat, high: CGFloat) -> CGFloat {
        guard slack > 0, low + high > 0 else { return slack / 2 }
        if low + high <= slack { return min(max(slack / 2, low), slack - high) }
        return slack * low / (low + high)
    }

    /// 尺寸为 `size` 的画面在视图里的左上角（只对比视图小的方向有意义，大的方向由视口按拖动位置定）。
    /// `shifts` 为 false 时居中（同心圆角那种适配：四边一样宽）。
    static func origin(size: CGSize, view: CGSize, corners: RemoteDesktopCornerRadii, shifts: Bool) -> CGPoint {
        let sx = view.width - size.width, sy = view.height - size.height
        guard shifts, corners.max > 0 else { return CGPoint(x: sx / 2, y: sy / 2) }
        // 算一个方向时，另一个方向按居中量离边多远（适配时那个方向贴边或比视图大，居中就是它的实际位置）。
        let dx = sx / 2, dy = sy / 2
        let top = max(clearance(other: dx, radius: corners.topLeft), clearance(other: dx, radius: corners.topRight))
        let bottom = max(clearance(other: dx, radius: corners.bottomLeft), clearance(other: dx, radius: corners.bottomRight))
        let left = max(clearance(other: dy, radius: corners.topLeft), clearance(other: dy, radius: corners.bottomLeft))
        let right = max(clearance(other: dy, radius: corners.topRight), clearance(other: dy, radius: corners.bottomRight))
        return CGPoint(x: offset(slack: sx, low: left, high: right), y: offset(slack: sy, low: top, high: bottom))
    }

    /// 画面（`frame`，视图坐标）的四个直角是否都在各自的外圆弧之外。
    static func clearsAll(frame: CGRect, view: CGSize, corners: RemoteDesktopCornerRadii) -> Bool {
        let left = frame.minX, right = view.width - frame.maxX, top = frame.minY, bottom = view.height - frame.maxY
        return clears(dx: left, dy: top, radius: corners.topLeft) && clears(dx: right, dy: top, radius: corners.topRight)
            && clears(dx: left, dy: bottom, radius: corners.bottomLeft)
            && clears(dx: right, dy: bottom, radius: corners.bottomRight)
    }

    /// 适配时画面四边留的窄边：普通等比适配下画面的角落进了外圆角的弧线、在黑边里挪也躲不开时才留，否则 0。
    static func margin(content: CGSize, view: CGSize, corners: RemoteDesktopCornerRadii) -> CGFloat {
        guard corners.max > 0, content.width > 0, content.height > 0 else { return 0 }
        let full = min(view.width / content.width, view.height / content.height)
        let size = CGSize(width: content.width * full, height: content.height * full)
        let placed = CGRect(origin: origin(size: size, view: view, corners: corners, shifts: true), size: size)
        return clearsAll(frame: placed, view: view, corners: corners) ? 0 : gap
    }

    /// 适配比例（每个内容点占多少视图点）：等比放进四边各让出 `margin` 的视图。
    static func scale(content: CGSize, view: CGSize, corners: RemoteDesktopCornerRadii) -> CGFloat {
        guard content.width > 0, content.height > 0, view.width > 0, view.height > 0 else { return 1 }
        let margin = margin(content: content, view: view, corners: corners)
        let full = min(view.width / content.width, view.height / content.height)
        let inset = min(max(0, view.width - margin * 2) / content.width, max(0, view.height - margin * 2) / content.height)
        return inset > 0 ? inset : full
    }

    /// 画面（`frame`，视图坐标）四角的同心圆角。画面放大出了画布的角在屏幕外，不切；挪进黑边后离边够远的
    /// 角（每个角按它自己离两条边的距离算）也不切。
    static func pictureCorners(frame: CGRect, view: CGSize, corners: RemoteDesktopCornerRadii) -> RemoteDesktopPictureCorners {
        let left = frame.minX, right = view.width - frame.maxX, top = frame.minY, bottom = view.height - frame.maxY
        guard min(left, right) >= -0.5, min(top, bottom) >= -0.5 else { return .square }
        func cut(_ outer: CGFloat, _ dx: CGFloat, _ dy: CGFloat) -> CGFloat { outer - max(0, dx, dy) }
        let radii = [cut(corners.topLeft, left, top), cut(corners.topRight, right, top),
                     cut(corners.bottomLeft, left, bottom), cut(corners.bottomRight, right, bottom)]
        // CALayer 只有一个半径：取最大的那个。同一个框，半径越大切得越多、形状越往里收，所以对每个角
        // 都不会超出外面的弧线（取小的反而会让外圆角更大的那个角戳出去）。
        let positive = radii.filter { $0 > 0.5 }
        guard let radius = positive.max() else { return .square }
        return RemoteDesktopPictureCorners(radius: radius, topLeft: radii[0] > 0.5, topRight: radii[1] > 0.5,
                                           bottomLeft: radii[2] > 0.5, bottomRight: radii[3] > 0.5)
    }
}

#if canImport(QuartzCore)
import QuartzCore

extension CALayer {
    /// 把画面的同心圆角套到显示层上（两端的画布都是 y 向下：iOS 天生如此，Mac 的根层 `isGeometryFlipped`）。
    func applyRemoteDesktopCorners(_ corners: RemoteDesktopPictureCorners) {
        guard !corners.isSquare else {
            if cornerRadius != 0 { cornerRadius = 0 }
            if masksToBounds { masksToBounds = false }
            return
        }
        var mask: CACornerMask = []
        if corners.topLeft { mask.insert(.layerMinXMinYCorner) }
        if corners.topRight { mask.insert(.layerMaxXMinYCorner) }
        if corners.bottomLeft { mask.insert(.layerMinXMaxYCorner) }
        if corners.bottomRight { mask.insert(.layerMaxXMaxYCorner) }
        if cornerRadius != corners.radius { cornerRadius = corners.radius }
        if maskedCorners != mask { maskedCorners = mask }
        if cornerCurve != .continuous { cornerCurve = .continuous }
        if !masksToBounds { masksToBounds = true }
    }
}
#endif

/// 贴边铺满时，Mac 菜单栏那一条单独横向收窄，两端让出屏幕圆角：苹果菜单和时钟不被切掉，画面其余部分不动、不留黑边。
///
/// 只有画面上角真的落进屏幕圆角时才收（没接显示器的 Mac 按手机比例建虚拟屏、手机横握看整块屏幕）；画面上下有黑边、
/// 上面有顶栏时角本来就在圆弧外。按菜单栏里文字上沿那个高度算圆弧切进来多深，不是按屏幕最顶边：顶边切得深得多，
/// 但那里没有字。两端空出来的地方由菜单栏自己的边缘（`edgeSample`）拉开补上，下沿淡出到原画面，见
/// `RemoteDesktopMenuBarStage`。
///
/// 数值都是占画面（`RemoteDesktopViewport.displayedFrame`）的比例，指针换算与图层摆放共用。
nonisolated struct RemoteDesktopMenuBarFit: Equatable {
    /// 菜单栏占画面高度的比例。
    var height: CGFloat
    /// 左右两端各让出画面宽度的多少。
    var left: CGFloat
    var right: CGFloat
    /// 画面最边上这么宽（占画面宽度的比例）拉开去补空出来的两端：这一截里没有图标，只有菜单栏的底色。
    var edgeSample: CGFloat

    /// 菜单栏里文字、图标的上沿在它高度的哪儿（30 点高的菜单栏里 13 点的字约从 8.5 点起）。
    static let glyphTop: CGFloat = 0.28
    /// 苹果图标、时钟自己离屏幕边至少这么多（Mac 的点），这一截不用再让。
    static let builtInMargin: CGFloat = 10
    /// 让开后字离圆弧再留这么多（视图点）。
    static let clearance: CGFloat = 2
    /// 要让的不到这么多（视图点）就不收：16:10 的真显示器上只差 1–3 点，图标本来就没碰到圆弧。
    static let minimumInset: CGFloat = 4
    /// 拉开去补两端的那一截（Mac 的点）。
    static let edgeSamplePoints: CGFloat = 4

    /// 半径 `radius` 的圆角在离顶边 `y` 处从侧边切进来多深。系统圆角是连续曲率，比正圆弧早一点开始弯，但这个高度上
    /// 两者只差约 1 点，`clearance` 盖得住。
    static func cut(radius: CGFloat, y: CGFloat) -> CGFloat {
        guard radius > 0 else { return 0 }
        let y = max(0, y)
        guard y < radius else { return 0 }
        return radius - (radius * radius - (radius - y) * (radius - y)).squareRoot()
    }

    /// `picture`：适配屏幕（不放大）时画面在视图里的位置；`menuBarHeight`、`display` 是 Mac 的点。不用收时返回 nil。
    init?(picture: CGRect, view: CGSize, corners: RemoteDesktopCornerRadii, menuBarHeight: CGFloat, display: CGSize) {
        guard menuBarHeight > 0, display.width > 0, display.height > menuBarHeight,
              picture.width > 0, picture.height > 0 else { return nil }
        let bar = menuBarHeight / display.height
        let y = max(0, picture.minY) + bar * picture.height * Self.glyphTop
        let margin = Self.builtInMargin * picture.width / display.width
        func inset(_ radius: CGFloat, gap: CGFloat) -> CGFloat {
            let cut = Self.cut(radius: radius, y: y)
            guard cut > 0 else { return 0 }
            let needed = cut + Self.clearance - max(0, gap) - margin
            return needed >= Self.minimumInset ? needed : 0
        }
        let left = inset(corners.topLeft, gap: picture.minX) / picture.width
        let right = inset(corners.topRight, gap: view.width - picture.maxX) / picture.width
        guard left + right > 0, left + right < 0.4 else { return nil }
        self.init(height: bar, left: left, right: right, edgeSample: Self.edgeSamplePoints / display.width)
    }

    init(height: CGFloat, left: CGFloat, right: CGFloat, edgeSample: CGFloat) {
        self.height = height
        self.left = left
        self.right = right
        self.edgeSample = edgeSample
    }

    /// 收到一半（动画中间）：`amount` 从 0（原样）到 1（收到位）。
    func scaled(by amount: CGFloat) -> RemoteDesktopMenuBarFit {
        RemoteDesktopMenuBarFit(height: height, left: left * amount, right: right * amount, edgeSample: edgeSample)
    }

    /// Mac 上的一点（归一化坐标）画在画面的哪儿（占画面的比例）。
    func displayed(_ point: CGPoint) -> CGPoint {
        guard point.y >= 0, point.y < height else { return point }
        return CGPoint(x: left + point.x * (1 - left - right), y: point.y)
    }

    /// 画面上的一点（占画面的比例）对应 Mac 上的哪儿；落在两端补出来的地方算菜单栏的头 / 尾。
    func source(_ point: CGPoint) -> CGPoint {
        guard point.y >= 0, point.y < height else { return point }
        return CGPoint(x: min(1, max(0, (point.x - left) / (1 - left - right))), y: point.y)
    }

    /// 某一段在图层里怎么摆：`clip` 露出哪一块，`picture` 是整张画面要拉成多大、放在哪儿（都是画面坐标，相对 `clip` 的
    /// 父层）。中间是整条菜单栏压窄，两端各是画面最边上那一截拉开。
    struct Piece: Equatable {
        var clip: CGRect
        var picture: CGRect
    }

    /// 左端、中间、右端。`size` 是画面此刻的大小（视图点）。两端往中间多盖 `overlap`，接缝处不漏一条细线（中间那段画在
    /// 上面）。
    func pieces(in size: CGSize, overlap: CGFloat = 1) -> [Piece] {
        let bar = height * size.height
        let left = left * size.width, right = right * size.width
        func edge(_ width: CGFloat) -> CGFloat { width / edgeSample }
        let leftWidth = left + overlap, rightWidth = right + overlap
        return [
            Piece(clip: CGRect(x: 0, y: 0, width: leftWidth, height: bar),
                  picture: CGRect(x: 0, y: 0, width: edge(leftWidth), height: size.height)),
            Piece(clip: CGRect(x: left, y: 0, width: size.width - left - right, height: bar),
                  picture: CGRect(x: left, y: 0, width: size.width - left - right, height: size.height)),
            Piece(clip: CGRect(x: size.width - rightWidth, y: 0, width: rightWidth, height: bar),
                  picture: CGRect(x: size.width - edge(rightWidth), y: 0, width: edge(rightWidth), height: size.height)),
        ]
    }
}

// MARK: - Mac 上的窗口让开圆角

/// 主控端 → Mac（`desktopCorners`，桌面通道）：看整块屏时，画面的四个角各被屏幕圆角切掉多大（那块显示器的点，按圆角半径
/// 报，0 = 没切到）。Mac 把落在里面的窗口挪开，没人看了再放回去（`RemoteWindowCornerKeeper`）。
nonisolated struct RemoteDesktopCornerCuts: Codable, Equatable, Sendable {
    var topLeft: Double = 0
    var topRight: Double = 0
    var bottomLeft: Double = 0
    var bottomRight: Double = 0

    var isEmpty: Bool { max(topLeft, topRight, bottomLeft, bottomRight) <= 0 }

    /// 对端报来的值不可信：不是数、负数当没有，大得离谱的收住（圆角再大也不会超过这么多）。
    static let limit: Double = 200

    func sanitized() -> RemoteDesktopCornerCuts {
        func clean(_ value: Double) -> Double { value.isFinite ? min(Self.limit, max(0, value)) : 0 }
        return RemoteDesktopCornerCuts(topLeft: clean(topLeft), topRight: clean(topRight),
                                       bottomLeft: clean(bottomLeft), bottomRight: clean(bottomRight))
    }

    /// 几路画面同时看着一块屏：每个角取切得最多的。
    func union(_ other: RemoteDesktopCornerCuts) -> RemoteDesktopCornerCuts {
        RemoteDesktopCornerCuts(topLeft: max(topLeft, other.topLeft), topRight: max(topRight, other.topRight),
                                bottomLeft: max(bottomLeft, other.bottomLeft), bottomRight: max(bottomRight, other.bottomRight))
    }
}

/// 窗口怎么让开屏幕圆角（纯规则，全局坐标，点）：能挪就只挪、大小不变；挪不开（铺满屏幕、占满半边）才缩到刚好让开。
nonisolated enum RemoteDesktopWindowCornerRoom {
    /// 窗口自己的角也是圆的，至少有这么大的半径：不当直角算，少让几点。
    static let windowRadius: CGFloat = 10
    /// 让开后离圆弧再留这么多。
    static let clearance: CGFloat = 2
    /// 系统圆角是连续曲率，沿对角线比同半径的正圆弧多切一点。
    static let curveAllowance: CGFloat = 1.05
    /// 缩到比这还小就不动它。
    static let minimumSize = CGSize(width: 320, height: 240)

    /// 窗口的一个角离屏幕两边 `dx`、`dy`，还要往里挪多少才整个在圆弧以内（朝圆心挪，路最短）。角本来就在屏幕外的不管：
    /// 那是人自己拖出去的。
    static func push(dx: CGFloat, dy: CGFloat, radius: CGFloat) -> CGSize {
        guard radius > 0, dx > -2, dy > -2 else { return .zero }
        let outer = radius * curveAllowance
        let inner = min(windowRadius, outer)
        let vx = outer - max(0, dx) - inner, vy = outer - max(0, dy) - inner
        guard vx > 0, vy > 0 else { return .zero }
        let distance = hypot(vx, vy), reach = max(0, outer - inner - clearance)
        guard distance > reach + 0.01 else { return .zero }
        let share = 1 - reach / distance
        return CGSize(width: (vx * share).rounded(.up), height: (vy * share).rounded(.up))
    }

    /// 四条边各要往里让多少。
    static func insets(of frame: CGRect, on screen: CGRect, cuts: RemoteDesktopCornerCuts) -> RemoteDesktopEdgeInsets {
        let left = frame.minX - screen.minX, right = screen.maxX - frame.maxX
        let top = frame.minY - screen.minY, bottom = screen.maxY - frame.maxY
        let topLeft = push(dx: left, dy: top, radius: cuts.topLeft), topRight = push(dx: right, dy: top, radius: cuts.topRight)
        let bottomLeft = push(dx: left, dy: bottom, radius: cuts.bottomLeft)
        let bottomRight = push(dx: right, dy: bottom, radius: cuts.bottomRight)
        return RemoteDesktopEdgeInsets(left: max(topLeft.width, bottomLeft.width), top: max(topLeft.height, topRight.height),
                                       right: max(topRight.width, bottomRight.width),
                                       bottom: max(bottomLeft.height, bottomRight.height))
    }

    /// 窗口该换到哪儿；本来就没被切到、让不开时返回 nil。`usable` 是去掉菜单栏和程序坞后能放窗口的范围。
    static func adjusted(_ frame: CGRect, on screen: CGRect, usable: CGRect, cuts: RemoteDesktopCornerCuts) -> CGRect? {
        // 连菜单栏那一条都盖住的是全屏的窗口，挪不动。
        guard !cuts.isEmpty, !frame.insetBy(dx: -1, dy: -1).contains(screen) else { return nil }
        let need = insets(of: frame, on: screen, cuts: cuts)
        guard need != .zero else { return nil }
        // 只挪：两头不能同时要让；挪过去不能更伸出能放窗口的范围，也不能碰到别的角。
        if min(need.left, need.right) <= 0, min(need.top, need.bottom) <= 0 {
            let moved = frame.offsetBy(dx: need.left - need.right, dy: need.top - need.bottom)
            if moved.minX >= min(usable.minX, frame.minX), moved.maxX <= max(usable.maxX, frame.maxX),
               moved.minY >= min(usable.minY, frame.minY), moved.maxY <= max(usable.maxY, frame.maxY),
               insets(of: moved, on: screen, cuts: cuts) == .zero {
                return moved
            }
        }
        let shrunk = CGRect(x: frame.minX + need.left, y: frame.minY + need.top,
                            width: frame.width - need.left - need.right, height: frame.height - need.top - need.bottom)
        guard shrunk.width >= minimumSize.width, shrunk.height >= minimumSize.height else { return nil }
        return shrunk
    }
}
