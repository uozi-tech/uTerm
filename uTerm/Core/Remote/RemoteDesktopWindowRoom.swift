import CoreGraphics

/// 手机上只看一个窗口时（窗口模式），窗口在屏幕长边的两端各让出一截：窗口的四个角不进屏幕圆角，也不被摄像头开孔压住。
///
/// 竖握收上下，左右照旧铺满（本来就窄）；横握收左右，上下也各让一小截（2026-12-28 user：先定只收长边，Duo 上看过之后
/// 「上下也得补」）。让出来的地方铺一层窗口边缘颜色的毛玻璃（`RemoteDesktopWindowEdgeFill`），不留黑边；窗口按收短后的大小请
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

/// 窗口四周让出来的地方怎么补：垫一层毛玻璃，颜色取自窗口最边上那一圈，沿着边揉匀，看起来窗口一直伸到屏幕边。
///
/// 先前是把最边上 4 点直接拉开，边上正好是文字时会拉成长条（2026-12-29 user：「文字都变形了」，改成玻璃效果）。
///
/// 这里只算几何，画在 `RemoteDesktopWindowEdgeGlass`。取色的那几圈（`ring`）是窗口往里收一点的圆角矩形，屏幕上每一处取离它
/// 最近的一点：直边上就是垂直过去的那一点，角上绕着圆弧走，所以取不到窗口圆角外面的黑色（采集的是不透明的画面），角上也
/// 没有接缝。画面自己收掉最外圈的描边、切成圆角（`visible`、`cornerRadius`），盖在玻璃上面，不变糊也不被挡住。
nonisolated struct RemoteDesktopWindowEdgeFill: Equatable {
    /// 整个窗口此刻画在哪（视图坐标，可能放大着）。
    var picture: CGRect
    /// 画面露出来的部分：空出来的那几边收掉描边，没空出来的照旧。
    var visible: CGRect
    /// 画面自己的圆角（视图点）。
    var cornerRadius: CGFloat
    /// Mac 的一点在视图里多长。
    var scale: CGFloat

    // 以下都是 Mac 的点。
    /// 从离窗口边多深的地方取色，和各占多少：最外 3 点是描边和它的抗锯齿；取得深一点，才分得清哪是底色、哪是滚过边缘的文字，
    /// 又不能深到越过一条状态栏（约 22 点）。
    static let rings: [(depth: CGFloat, weight: CGFloat)] = [(3.5, 9), (5.5, 8), (7.5, 7), (9.5, 6), (11.5, 5), (13.5, 4), (15.5, 3), (17.5, 2), (19.5, 1)]
    /// 按系统里最大的窗口圆角（26 点）避开角上的黑色；圆角小的窗口只是取得再靠里一点。
    static let windowRadius: CGFloat = 26
    /// 画面切多大的圆角：比最大的窗口圆角再大一点，描边也一起切掉，不留一道弧线。再大就会切到没有工具栏的小标题栏里的关闭按钮。
    static let pictureRadius: CGFloat = 28
    /// 收掉的描边多宽。
    static let border: CGFloat = 2

    /// - Parameters:
    ///   - picture: 画面此刻在视图里的位置（可能放大着）。
    ///   - content: 窗口多大（Mac 的点）。
    init?(picture: CGRect, content: CGSize, view: CGSize) {
        guard min(content.width, content.height) > Self.pictureRadius * 4, picture.width > 0, picture.height > 0 else { return nil }
        func open(_ gap: CGFloat) -> Bool { gap > 0.5 }
        let left = open(picture.minX), top = open(picture.minY)
        let right = open(view.width - picture.maxX), bottom = open(view.height - picture.maxY)
        guard left || top || right || bottom else { return nil }
        self.picture = picture
        scale = picture.width / content.width
        cornerRadius = Self.pictureRadius * scale
        let border = Self.border * scale
        visible = CGRect(x: picture.minX + (left ? border : 0), y: picture.minY + (top ? border : 0),
                         width: picture.width - (left ? border : 0) - (right ? border : 0),
                         height: picture.height - (top ? border : 0) - (bottom ? border : 0))
    }

    /// 往里收 `depth`（Mac 点）的那一圈：圆角矩形的外框和圆角（视图点）。
    func ring(depth: CGFloat) -> (rect: CGRect, radius: CGFloat) {
        (picture.insetBy(dx: depth * scale, dy: depth * scale), (Self.windowRadius - depth) * scale)
    }

    /// 视图里的 `point` 从那一圈上的哪一点取色。着色器里是同一个算法（`RemoteDesktopWindowEdgeGlass`）。
    func source(of point: CGPoint, depth: CGFloat) -> CGPoint {
        let (rect, radius) = ring(depth: depth)
        let core = rect.insetBy(dx: radius, dy: radius)
        let near = CGPoint(x: min(max(point.x, core.minX), core.maxX), y: min(max(point.y, core.minY), core.maxY))
        let dx = point.x - near.x, dy = point.y - near.y, length = hypot(dx, dy)
        if length > 0.001 { return CGPoint(x: near.x + dx / length * radius, y: near.y + dy / length * radius) }
        // 在里面：走到最近的那条边。
        let sides = [point.x - rect.minX, rect.maxX - point.x, point.y - rect.minY, rect.maxY - point.y]
        switch sides.indices.min(by: { sides[$0] < sides[$1] }) {
        case 0: return CGPoint(x: rect.minX, y: point.y)
        case 1: return CGPoint(x: rect.maxX, y: point.y)
        case 2: return CGPoint(x: point.x, y: rect.minY)
        default: return CGPoint(x: point.x, y: rect.maxY)
        }
    }
}
