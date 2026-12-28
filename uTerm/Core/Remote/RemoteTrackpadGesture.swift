import CoreGraphics
import Foundation

/// 一根手指此刻的位置。`id` 在手指按下到抬起之间不变。
nonisolated struct RemoteTrackpadTouch: Equatable {
    let id: Int
    let location: CGPoint
}

/// 手势判定的结果，由画布落到指针、滚动和视口上。
nonisolated enum RemoteTrackpadAction: Equatable {
    case movePointer(CGSize, speed: CGFloat)
    case click(RemoteMouseButton)
    case dragBegan
    /// 两指按住到点：按下右键。之后和拖拽一样用 `dragMoved` / `pointerJumped` 移动，`dragEnded` 抬起。
    case rightPressBegan
    case dragMoved(CGSize, speed: CGFloat, location: CGPoint)
    case dragEnded
    case scrollBegan
    case scrollMoved(CGSize)
    case scrollEnded(velocity: CGPoint)
    case zoomed(by: CGFloat, anchor: CGPoint)
    case panned(CGSize)
    /// 三指扫了一下（手指走的方向），一次接触只发一次。
    case swiped(RemoteSwipeDirection)
    /// 四指扫了一下，一次接触只发一次。
    case fourFingerSwiped(RemoteSwipeDirection)
    /// 三指轻点了一下。
    case threeFingerTapped
    /// 触摸屏模式：把指针放到手指所在的位置（视图坐标）。紧跟在后面的点击 / 拖拽 / 滚动 / 悬停就落在这里。
    case pointerJumped(to: CGPoint)
    /// 触摸屏模式：按住不动到点了，指针停在手指下面，没按键。
    case hoverBegan
}

/// 一次按键的按下或抬起。
nonisolated struct RemoteKeyStroke: Equatable {
    var code: UInt16
    var down: Bool
    var modifiers: RemoteKeyModifiers
}

/// 三指、四指扫动的方向（手指走的方向）。
nonisolated enum RemoteSwipeDirection: Equatable {
    case left, right, up, down

    /// Mac 触控板三指扫动对应的系统快捷键：左右切换桌面（内容跟着手指走：手指往左是去右边那个桌面）、
    /// 上是调度中心、下是应用程序窗口。都是「系统设置 › 键盘 › 键盘快捷键 › 调度中心」里的默认键，
    /// 用户在那里改过就不灵。
    var shortcut: (code: UInt16, modifiers: RemoteKeyModifiers) {
        switch self {
        case .left: return (RemoteKeyMap.Key.right, .control)
        case .right: return (RemoteKeyMap.Key.left, .control)
        case .up: return (RemoteKeyMap.Key.up, .control)
        case .down: return (RemoteKeyMap.Key.down, .control)
        }
    }

    /// 四指扫动按哪几下键：左右回到上一个 App（⌘Tab）、上是聚焦搜索（⌘空格）、下是显示桌面（F11）。同样是系统的默认键。
    var fourFingerStrokes: [RemoteKeyStroke] {
        func press(_ code: UInt16, _ modifiers: RemoteKeyModifiers) -> [RemoteKeyStroke] {
            [RemoteKeyStroke(code: code, down: true, modifiers: modifiers),
             RemoteKeyStroke(code: code, down: false, modifiers: modifiers)]
        }
        switch self {
        case .left, .right:
            // App 切换器等 ⌘ 松开才切过去：⌘ 自己也要按下、抬起，只在 Tab 上带标志的话切换器会停在屏幕上。
            return [RemoteKeyStroke(code: RemoteKeyMap.Key.command, down: true, modifiers: .command)]
                + press(RemoteKeyMap.Key.tab, .command)
                + [RemoteKeyStroke(code: RemoteKeyMap.Key.command, down: false, modifiers: [])]
        case .up:
            return press(RemoteKeyMap.Key.space, .command)
        case .down:
            return press(RemoteKeyMap.Key.function[10], [])
        }
    }
}

/// 把触摸序列判定成触控板手势。
///
/// 一次触摸只有一个意图，判定后锁定到抬手，不会中途改变。触控板模式照 MacBook 触控板的规矩来；手机屏量不到按压力度，
/// 改用长按和「轻点两下拖移」按下左键：
/// - 单指：移动超过 `moveThreshold` 走光标；不动地按住 `holdDuration` 按下左键（之后移动就是拖拽，抬手松开）；
///   在那之前不动就抬起是单击（2026-12-24 user 定：接触面积识别下按不灵敏，改回长按）。
/// - 轻点之后在原处再按下、停住 `tapDragDwell`，接着移动也是拖拽（系统的「轻点两下拖移」），不用等满 `holdDuration`；
///   停住了没动、在 `holdDuration` 之前抬起仍是第二下单击，双击照旧，继续按满 `holdDuration` 照样按下左键。
///   **一落下就滑走的仍然是移动光标**：点完马上接着滑是常见的操作，以前不看停没停，真机上屡屡变成意外的拖拽、把窗口拖走。
/// - 左键按着时：手指晃动不超过 `moveThreshold` 不算拖；另一根手指滑动也能接着拖，同在 MacBook 上一指按住、另一指移动。
/// - 双指：不动就抬起是右键；不动地按住 `twoFingerPressDelay` 就按下右键，菜单按着时就弹出来，滑动时指针跟着走，
///   任一根抬起就松开——同触控板上两指按下（2026-12-22 user）。动了就看每根手指的方向选定滚动或捏合（规则见 `twoFingerIntent`）。
/// - 三指、四指：一起走过 `swipeThreshold` 判成扫动，按主方向发一次 `swiped` / `fourFingerSwiped`，之后到全部抬起都不再有动作。
///   手指不会同时落下，单指 / 双指还没判定时来了第三根照样算三指，三指还没判定时来了第四根算四指。
/// - 三指不动、很快就抬起是轻点（`threeFingerTapped`）。
/// - 五指及以上、扫到一半抬起或加指：不产生动作，全部抬起后才接受新手势。
///
/// 触摸屏模式（`mode = .touch`，可选）：没有指针，点哪里就是哪里，像用手机上的 App。
/// - 单指轻点：在手指的位置单击。
/// - 单指拖动：滚动手指下面的内容（先把指针放到落指处，Mac 把滚动交给指针下面的视图）。
/// - 按住不动 `holdDuration`：指针放到手指的位置、不按键，就是悬停（出提示、露出按钮、展开子菜单）。
///   不动就抬手：不点击，指针留在那儿，展开的东西也留着。接着移动手指：从按住的位置按下左键，之后指针跟着
///   手指走（选文字、拖滑块、拖窗口），抬手松开。目标本身是触摸屏时没有悬停这一步（`holdHovers`）。
/// - 双指轻点或按住：在两指中间右键。捏合、三指与四指手势与触控板模式相同。
/// - 双指拖动：画面放大着时平移画面（`twoFingerDragPans`），没放大时滚动。触控板模式放大后双指照旧滚动（2026-11-04 user 定）：
///   那边单指在挪指针；这里单指已经管滚动，不给双指平移的话，放大后只能靠捏合挪画面。
/// 每个动作前先发 `pointerJumped`，后面跟的还是 `click` / `dragBegan` / `scrollBegan` 这些，画布照旧执行。
nonisolated struct RemoteTrackpadGesture {
    enum Mode {
        case trackpad
        case touch
    }

    /// 只在没有手势进行时改（调用方先 `cancel()`）。
    var mode = Mode.trackpad
    /// 触摸屏模式下按住不动先悬停。目标本身是触摸屏（Provider 的 iOS 虚拟机）时关掉：它没有悬停，按住就是它的长按。
    var holdHovers = true
    /// 触摸屏模式下双指拖动此刻平移画面，不滚动：画面放大着时由画布打开。
    var twoFingerDragPans = false

    static let moveThreshold: CGFloat = 3
    /// 触摸屏模式下手指走出这么远才算拖动：直接点目标时手指落下、抬起之间会滑几个点，按触控板那 3 点算就全成了滚动。
    static let touchSlop: CGFloat = 10
    /// 单指按住不动这么久触发长按：触控板模式按下左键，触摸屏模式先悬停（目标本身是触摸屏时直接按下）。
    /// 不能太短：点得慢一点也得算点击，中间没有「太久不算点击、又还没按下」的空档。
    static let holdDuration: TimeInterval = 0.45
    /// 轻点抬手后这么久之内、离得不远又按下，才可能是「轻点两下拖移」。
    static let tapDragGap: TimeInterval = 0.25
    static let tapDragRadius: CGFloat = 40
    /// 第二下要先停住这么久，期间挪动不超过 `tapDragStillness`，接着移动才算拖拽。
    static let tapDragDwell: TimeInterval = 0.12
    static let tapDragStillness: CGFloat = 2
    /// 两指不动地放这么久就按下右键；在这之前抬起是轻点，中间没有「太久不算、又还没按下」的空档。
    static let twoFingerPressDelay: TimeInterval = 0.5
    /// 轻点时两根手指先后抬起，最多隔这么久。
    static let twoFingerLiftGap: TimeInterval = 0.25
    /// 按着右键时手指要滑出这么远指针才开始走：松手时手指会滚几个点，菜单就在指针旁边，走了会误选。
    static let rightPressSlop: CGFloat = 10
    static let intentThreshold: CGFloat = 6
    /// 走不到这个距离的手指算还没起步：落指时接触点本身会晃几个点。
    static let fingerStillThreshold: CGFloat = 3
    /// 只有一根手指在动时，要走到这么远才下结论：另一根可能只是晚起步。
    static let oneFingerIntentThreshold: CGFloat = 16
    /// 只有一根手指在动、而且沿着双指连线走时，要走到这么远才判成捏合：两指左右并排横着滚动正好也是沿连线走，
    /// 后面那根晚起步时同样只有一根在动，多等一段让它跟上。
    static let alongLineIntentThreshold: CGFloat = 32
    /// 另一根手指没「起步」（不到 `fingerStillThreshold`）但已被带着朝同一方向挪了这么多：是跟着滚，不是捏合的支点。
    static let followThreshold: CGFloat = 1.5
    /// 三指轻点：从凑齐三根到全部抬起最多这么久，每根最多挪这么远。
    static let threeFingerTapDuration: TimeInterval = 0.35
    static let threeFingerTapSlop: CGFloat = 12
    /// 三指、四指的中心走到这么远才算扫动。
    static let swipeThreshold: CGFloat = 40
    /// 主方向要比另一个方向大这么多倍，斜着扫不算。
    static let swipeDominance: CGFloat = 1.5
    private static let velocityWindow: TimeInterval = 0.1
    /// 指针加速看最近这么久的手指速度。短到跟得上快慢变化，长到单次触摸的零头和抖动不影响增益。
    private static let speedWindow: TimeInterval = 0.05
    /// 手指慢下来时只看最近这么久（120 Hz 两步）：增益得立刻跟着降，晚几十毫秒光标就冲过目标。
    private static let brakingWindow: TimeInterval = 0.015
    /// 动着的手指每个显示帧都会报位置（60 Hz 屏 17 ms）。两次位置隔得比这久，多半是中间停着、不知道哪一刻才动起来
    /// （也可能是主线程卡了一下）：这一步的速度只给它自己用，不进后面的平均，停顿拖不慢起步。
    private static let longestMovingStep: TimeInterval = 0.025

    private enum Phase {
        case idle
        case pendingOne(id: Int, start: CGPoint, startTime: TimeInterval)
        case pointer(id: Int)
        /// 轻点之后又按下并停住了：再动就是拖拽，在 `holdDuration` 前不动抬起是又一下单击，按满 `holdDuration` 直接按下左键。
        case dragArmed(id: Int, start: CGPoint, startTime: TimeInterval)
        case drag(id: Int)
        case hovering(id: Int, start: CGPoint)
        case pendingTwo(first: RemoteTrackpadTouch, second: RemoteTrackpadTouch, startTime: TimeInterval, moved: Bool)
        /// 双指轻点已经抬起一根，等另一根。
        case releasingTwo(id: Int, start: CGPoint, liftTime: TimeInterval, anchor: CGPoint)
        /// 两指按着右键。`anchor` 是按下时的中点，`moved`：已经滑开了。
        case rightPress(ids: Set<Int>, anchor: CGPoint, moved: Bool)
        case scrolling(ids: Set<Int>)
        /// 触摸屏模式的单指滚动。
        case touchScrolling(id: Int)
        case pinching(ids: Set<Int>, distance: CGFloat)
        /// 三指或四指落下，等扫动或轻点。`touches` 是凑齐那一刻各手指的位置，`steady`：到现在都没怎么动、没有抬起后又落下的。
        case pendingSwipe(touches: [RemoteTrackpadTouch], startTime: TimeInterval, steady: Bool)
        /// 三指轻点已经抬起一部分，等剩下的。
        case releasingThree(touches: [RemoteTrackpadTouch], startTime: TimeInterval)
        case ignored
    }

    private enum TwoFingerIntent {
        case still
        case undecided
        case scroll
        case pinch
    }

    private var phase = Phase.idle
    private var tracked = CGPoint.zero
    private var samples: [(time: TimeInterval, point: CGPoint)] = []
    /// 最近每一步走的路程与用时，算指针加速用的速度。
    private var steps: [(time: TimeInterval, length: CGFloat, duration: TimeInterval)] = []
    /// 最近一步隔得太久、没进 `steps` 时它自己的速度。
    private var looseSpeed: CGFloat = 0
    private var suppressesTap = false
    /// 上一下单击抬手的时刻与位置。
    private var lastTap: (time: TimeInterval, point: CGPoint)?
    /// 正在判定的这一下是不是紧跟着上一下单击。
    private var followsTap = false
    /// 左键按着时（触控板模式）每根手指上一次的位置，和还没发出去的晃动。
    private var dragFingers: [Int: CGPoint] = [:]
    private var dragWobble = CGSize.zero
    private var dragMoved = false

    /// 手指落下、还在等按住或停住计时：调用方要持续调 `tick`。
    var needsTick: Bool {
        switch phase {
        case .pendingOne, .dragArmed: return !suppressesTap
        case .pendingTwo(_, _, _, let moved): return !moved && !suppressesTap
        default: return false
        }
    }

    /// 这次接触是用来停住惯性的，不算点击。
    mutating func suppressNextTap() {
        suppressesTap = true
    }

    /// 触摸有变化时调用，`touches` 是此刻仍在屏幕上的全部手指。
    mutating func update(_ touches: [RemoteTrackpadTouch], at time: TimeInterval) -> [RemoteTrackpadAction] {
        let actions = advance(touches, at: time)
        if case .idle = phase { suppressesTap = false }
        return actions
    }

    /// 时间推进：判定单指长按、双指按住，和轻点之后的第二下停没停住。
    ///
    /// `fingerLifted`：系统已经知道这根手指抬起了，只是抬起事件还没送到画布（父视图上的手势识别器
    /// 会扣住 touchesEnded 等自己判定失败，主线程忙时也会晚到）。这时计时到点也不能按下左键：
    /// 那会把一次轻点变成按住，Mac 上的点击全成了长按。等抬起事件到了照常算单击。
    mutating func tick(at time: TimeInterval, fingerLifted: Bool = false) -> [RemoteTrackpadAction] {
        guard !fingerLifted, !suppressesTap else { return [] }
        switch phase {
        case .pendingTwo(let first, let second, let startTime, false):
            guard time - startTime >= Self.twoFingerPressDelay else { return [] }
            let anchor = Self.centroid([first, second])
            phase = .rightPress(ids: [first.id, second.id], anchor: anchor, moved: false)
            return jump(to: anchor) + [.rightPressBegan]
        case .pendingOne(let id, let start, let startTime):
            if time - startTime >= Self.holdDuration {
                return holdOne(id: id, start: start)
            }
            if followsTap, time - startTime >= Self.tapDragDwell {
                followsTap = false
                let now = samples.last?.point ?? start
                if hypot(now.x - start.x, now.y - start.y) <= Self.tapDragStillness {
                    phase = .dragArmed(id: id, start: start, startTime: startTime)
                }
            }
            return []
        case .dragArmed(let id, let start, let startTime):
            guard time - startTime >= Self.holdDuration else { return [] }
            return holdOne(id: id, start: start)
        default:
            return []
        }
    }

    private mutating func holdOne(id: Int, start: CGPoint) -> [RemoteTrackpadAction] {
        if mode == .touch, holdHovers {
            phase = .hovering(id: id, start: start)
            return jump(to: start) + [.hoverBegan]
        }
        return beginDrag(id: id, from: start)
    }

    /// 在按住的位置按下左键。
    private mutating func beginDrag(id: Int, from start: CGPoint) -> [RemoteTrackpadAction] {
        phase = .drag(id: id)
        tracked = start
        dragFingers = [id: start]
        dragWobble = .zero
        dragMoved = false
        return jump(to: start) + [.dragBegan]
    }

    /// 系统收走了触摸：结束进行中的手势，不产生点击。
    mutating func cancel() -> [RemoteTrackpadAction] {
        let actions = endingActions
        phase = .idle
        suppressesTap = false
        lastTap = nil
        samples = []
        steps = []
        return actions
    }

    private mutating func advance(_ touches: [RemoteTrackpadTouch], at time: TimeInterval) -> [RemoteTrackpadAction] {
        switch phase {
        case .idle:
            return begin(touches, at: time)
        case .pendingOne(let id, let start, let startTime):
            return advancePendingOne(touches, id: id, start: start, startTime: startTime, at: time)
        case .pointer(let id):
            return advancePointer(touches, id: id, at: time)
        case .dragArmed(let id, let start, _):
            return advanceDragArmed(touches, id: id, start: start, at: time)
        case .drag(let id):
            return advanceDrag(touches, id: id, at: time)
        case .hovering(let id, let start):
            return advanceHovering(touches, id: id, start: start, at: time)
        case .pendingTwo(let first, let second, let startTime, let moved):
            return advancePendingTwo(touches, first: first, second: second, startTime: startTime, moved: moved, at: time)
        case .releasingTwo(let id, let start, let liftTime, let anchor):
            return advanceReleasingTwo(touches, id: id, start: start, liftTime: liftTime, anchor: anchor, at: time)
        case .rightPress(let ids, let anchor, let moved):
            return advanceRightPress(touches, ids: ids, anchor: anchor, moved: moved, at: time)
        case .scrolling(let ids):
            return advanceScrolling(touches, ids: ids, at: time)
        case .touchScrolling(let id):
            return advanceTouchScrolling(touches, id: id, at: time)
        case .pinching(let ids, let distance):
            return advancePinching(touches, ids: ids, distance: distance, at: time)
        case .pendingSwipe(let start, let startTime, let steady):
            return advancePendingSwipe(touches, start: start, startTime: startTime, steady: steady, at: time)
        case .releasingThree(let start, let startTime):
            return advanceReleasingThree(touches, start: start, startTime: startTime, at: time)
        case .ignored:
            if touches.isEmpty { phase = .idle }
            return []
        }
    }

    private mutating func begin(_ touches: [RemoteTrackpadTouch], at time: TimeInterval) -> [RemoteTrackpadAction] {
        switch touches.count {
        case 0:
            break
        case 1:
            let touch = touches[0]
            phase = .pendingOne(id: touch.id, start: touch.location, startTime: time)
            resetSamples(touch.location, at: time)
            followsTap = mode == .trackpad && !suppressesTap && isRightAfterTap(touch.location, at: time)
            lastTap = nil
        case 2:
            beginTwo(touches, at: time)
        default:
            beginSwipeOrIgnore(touches, at: time)
        }
        return []
    }

    private func isRightAfterTap(_ point: CGPoint, at time: TimeInterval) -> Bool {
        guard let lastTap, time - lastTap.time <= Self.tapDragGap else { return false }
        return hypot(point.x - lastTap.point.x, point.y - lastTap.point.y) <= Self.tapDragRadius
    }

    private mutating func beginSwipeOrIgnore(_ touches: [RemoteTrackpadTouch], at time: TimeInterval) {
        guard (3...4).contains(touches.count) else {
            phase = .ignored
            return
        }
        phase = .pendingSwipe(touches: touches, startTime: time, steady: true)
    }

    private mutating func beginTwo(_ touches: [RemoteTrackpadTouch], at time: TimeInterval) {
        phase = .pendingTwo(first: touches[0], second: touches[1], startTime: time, moved: false)
    }

    private mutating func advancePendingOne(_ touches: [RemoteTrackpadTouch], id: Int, start: CGPoint,
                                            startTime: TimeInterval, at time: TimeInterval) -> [RemoteTrackpadAction] {
        if touches.isEmpty {
            phase = .idle
            guard !suppressesTap else { return [] }
            lastTap = (time, start)
            return jump(to: start) + [.click(.left)]
        }
        guard touches.count == 1, touches[0].id == id else {
            if touches.count == 2 { beginTwo(touches, at: time) } else { beginSwipeOrIgnore(touches, at: time) }
            return []
        }
        let location = touches[0].location
        record(location, at: time)
        let slop = mode == .touch ? Self.touchSlop : Self.moveThreshold
        guard hypot(location.x - start.x, location.y - start.y) > slop else { return [] }
        let delta = CGSize(width: location.x - start.x, height: location.y - start.y)
        tracked = location
        if mode == .touch {
            // 判定用掉的位移一起发：内容从第一下就和手指对齐。
            phase = .touchScrolling(id: id)
            return [.pointerJumped(to: start), .scrollBegan, .scrollMoved(delta)]
        }
        phase = .pointer(id: id)
        return [.movePointer(delta, speed: speed(at: time))]
    }

    /// 触摸屏模式的单指滚动：只跟落下的那根手指，它抬起或又来了别的手指就结束。
    private mutating func advanceTouchScrolling(_ touches: [RemoteTrackpadTouch], id: Int,
                                                at time: TimeInterval) -> [RemoteTrackpadAction] {
        guard touches.count == 1, touches[0].id == id else {
            phase = touches.isEmpty ? .idle : .ignored
            return [.scrollEnded(velocity: velocity(at: time))]
        }
        record(touches[0].location, at: time)
        let delta = stepTracked(to: touches[0].location)
        return delta == .zero ? [] : [.scrollMoved(delta)]
    }

    /// 触摸屏模式下把指针放到这里；触控板模式什么也不发。
    private func jump(to point: CGPoint) -> [RemoteTrackpadAction] {
        mode == .touch ? [.pointerJumped(to: point)] : []
    }

    private mutating func advancePointer(_ touches: [RemoteTrackpadTouch], id: Int,
                                         at time: TimeInterval) -> [RemoteTrackpadAction] {
        switch touches.count {
        case 0:
            phase = .idle
        case 2:
            beginTwo(touches, at: time)
        case 3, 4:
            beginSwipeOrIgnore(touches, at: time)
        default:
            guard touches.count == 1, touches[0].id == id else {
                phase = .ignored
                return []
            }
            let location = touches[0].location
            record(location, at: time)
            let delta = stepTracked(to: location)
            if delta != .zero { return [.movePointer(delta, speed: speed(at: time))] }
        }
        return []
    }

    /// 悬停着：抬手就结束，不点击；移动超过 `touchSlop` 才按下左键开始拖拽（手指按住时本来就会晃几个点）。
    /// 又来了别的手指按多指手势判定，同光标移动时。
    private mutating func advanceHovering(_ touches: [RemoteTrackpadTouch], id: Int, start: CGPoint,
                                          at time: TimeInterval) -> [RemoteTrackpadAction] {
        switch touches.count {
        case 0:
            phase = .idle
        case 2:
            beginTwo(touches, at: time)
        case 3, 4:
            beginSwipeOrIgnore(touches, at: time)
        default:
            guard touches.count == 1, touches[0].id == id else {
                phase = .ignored
                return []
            }
            let location = touches[0].location
            guard hypot(location.x - start.x, location.y - start.y) > Self.touchSlop else { return [] }
            return beginDrag(id: id, from: start) + advanceDrag(touches, id: id, at: time)
        }
        return []
    }

    /// 轻点之后停住了：动了才按下左键，从停住的地方拖；又来了别的手指按多指手势判定。
    private mutating func advanceDragArmed(_ touches: [RemoteTrackpadTouch], id: Int, start: CGPoint,
                                           at time: TimeInterval) -> [RemoteTrackpadAction] {
        switch touches.count {
        case 0:
            phase = .idle
            lastTap = (time, start)
            return [.click(.left)]
        case 2:
            beginTwo(touches, at: time)
        case 3, 4:
            beginSwipeOrIgnore(touches, at: time)
        default:
            guard touches.count == 1, touches[0].id == id else {
                phase = .ignored
                return []
            }
            let location = touches[0].location
            record(location, at: time)
            guard hypot(location.x - start.x, location.y - start.y) > Self.moveThreshold else { return [] }
            return beginDrag(id: id, from: start) + advanceDrag(touches, id: id, at: time)
        }
        return []
    }

    /// 左键按到按下的那根手指抬起为止，中途碰到、抬起别的手指都不算结束。
    private mutating func advanceDrag(_ touches: [RemoteTrackpadTouch], id: Int,
                                      at time: TimeInterval) -> [RemoteTrackpadAction] {
        guard let touch = touches.first(where: { $0.id == id }) else {
            phase = touches.isEmpty ? .idle : .ignored
            // 按下、没动、抬起就是一次单击：后面跟着的轻点、拖移同样接得上。
            if mode == .trackpad, !dragMoved, touches.isEmpty { lastTap = (time, tracked) }
            return [.dragEnded]
        }
        if mode == .touch {
            // 触摸屏模式：拖着的东西就在手指下面，只跟这根手指，不经指针加速。
            return stepTracked(to: touch.location) == .zero ? [] : [.pointerJumped(to: touch.location)]
        }
        // 有手指抬起或落下：之前那一划的快慢到此为止，接着拖的这一划从头量。
        if Set(touches.map(\.id)) != Set(dragFingers.keys) { resetSamples(tracked, at: time) }
        let (delta, mover) = stepDragFingers(touches)
        let liftedOther = dragFingers.count > touches.count
        dragFingers = Dictionary(uniqueKeysWithValues: touches.map { ($0.id, $0.location) })
        dragWobble.width += delta.width
        dragWobble.height += delta.height
        tracked = CGPoint(x: tracked.x + delta.width, y: tracked.y + delta.height)
        record(tracked, at: time)
        if !dragMoved { dragMoved = hypot(dragWobble.width, dragWobble.height) > Self.moveThreshold }
        guard dragMoved, dragWobble != .zero else {
            // 拖着的那根手指抬起了：位置换回按住的这根，不然停在边上抬起后光标会一直自己走。
            return liftedOther && dragMoved ? [.dragMoved(.zero, speed: 0, location: touch.location)] : []
        }
        defer { dragWobble = .zero }
        return [.dragMoved(dragWobble, speed: speed(at: time), location: mover?.location ?? touch.location)]
    }

    /// 这一次各手指里挪得最多的那根走了多少。不相加：两根手指一起挪时光标不该走双份。
    private func stepDragFingers(_ touches: [RemoteTrackpadTouch]) -> (CGSize, RemoteTrackpadTouch?) {
        var best = CGSize.zero
        var mover: RemoteTrackpadTouch?
        for touch in touches {
            guard let last = dragFingers[touch.id] else { continue }
            let step = CGSize(width: touch.location.x - last.x, height: touch.location.y - last.y)
            if hypot(step.width, step.height) > hypot(best.width, best.height) { (best, mover) = (step, touch) }
        }
        return (best, mover)
    }

    private mutating func advancePendingTwo(_ touches: [RemoteTrackpadTouch], first: RemoteTrackpadTouch,
                                            second: RemoteTrackpadTouch, startTime: TimeInterval, moved: Bool,
                                            at time: TimeInterval) -> [RemoteTrackpadAction] {
        let anchor = Self.centroid([first, second])
        switch touches.count {
        case 0:
            phase = .idle
            // 计时到点前就抬起了；主线程忙、没赶上那一拍时按得再久也仍是右键。
            return moved ? [] : twoFingerTap(anchor: anchor)
        case 1:
            phase = moved ? .ignored : .releasingTwo(id: touches[0].id, start: touches[0].location,
                                                     liftTime: time, anchor: anchor)
            return []
        default:
            break
        }
        if touches.count >= 3, Set(touches.map(\.id)).isSuperset(of: [first.id, second.id]) {
            beginSwipeOrIgnore(touches, at: time)
            return []
        }
        guard touches.count == 2,
              let firstNow = touches.first(where: { $0.id == first.id }),
              let secondNow = touches.first(where: { $0.id == second.id }) else {
            phase = .ignored
            return []
        }
        let current = [firstNow, secondNow]
        let center = Self.centroid(current)
        switch Self.twoFingerIntent(first: first, second: second, firstNow: firstNow, secondNow: secondNow) {
        case .still:
            return []
        case .undecided:
            phase = .pendingTwo(first: first, second: second, startTime: startTime, moved: true)
            return []
        case .pinch:
            phase = .pinching(ids: [first.id, second.id], distance: Self.distance(current))
            tracked = center
            return []
        case .scroll:
            if mode == .touch, twoFingerDragPans {
                // 和捏合同一段：两指拖着画面走，途中张开合拢照样缩放。
                phase = .pinching(ids: [first.id, second.id], distance: Self.distance(current))
                tracked = center
                return [.panned(CGSize(width: center.x - anchor.x, height: center.y - anchor.y))]
            }
            phase = .scrolling(ids: [first.id, second.id])
            tracked = center
            resetSamples(center, at: time)
            // 判定用掉的位移一起发：内容从第一下就和手指对齐。
            return jump(to: anchor)
                + [.scrollBegan, .scrollMoved(CGSize(width: center.x - anchor.x, height: center.y - anchor.y))]
        }
    }

    /// 真实的双指滚动不会同时起步，也不会完全平行，所以不能只比间距变化和整体位移：
    /// - 两根都在动：方向大致相同是滚动（哪怕一根走得多，间距也在变）；否则比间距变化和整体位移。
    /// - 只有一根在动：先等等，另一根可能只是晚起步。走够远还是这样，就看它是不是沿着双指连线在走：
    ///   不沿连线是滚动；沿连线既可能是单指不动的捏合，也可能是两指左右并排横着滚、后面那根还没跟上——
    ///   另一根被带着朝同一方向挪了一点就是滚动，否则等走到 `alongLineIntentThreshold` 才判成捏合。
    private static func twoFingerIntent(first: RemoteTrackpadTouch, second: RemoteTrackpadTouch,
                                        firstNow: RemoteTrackpadTouch,
                                        secondNow: RemoteTrackpadTouch) -> TwoFingerIntent {
        let a = CGSize(width: firstNow.location.x - first.location.x, height: firstNow.location.y - first.location.y)
        let b = CGSize(width: secondNow.location.x - second.location.x, height: secondNow.location.y - second.location.y)
        let travel = hypot((a.width + b.width) / 2, (a.height + b.height) / 2)
        let stretch = abs(distance([firstNow, secondNow]) - distance([first, second]))
        guard max(travel, stretch) >= intentThreshold else { return .still }

        let lengthA = hypot(a.width, a.height)
        let lengthB = hypot(b.width, b.height)
        if min(lengthA, lengthB) < fingerStillThreshold {
            let moved = max(lengthA, lengthB)
            guard moved >= oneFingerIntentThreshold else { return .undecided }
            guard stretch >= moved * 0.7 else { return .scroll }
            let (lead, follower) = lengthA >= lengthB ? (a, b) : (b, a)
            let followed = hypot(follower.width, follower.height) >= followThreshold
                && lead.width * follower.width + lead.height * follower.height > 0
            if followed { return .scroll }
            return moved >= alongLineIntentThreshold ? .pinch : .undecided
        }
        let alignment = (a.width * b.width + a.height * b.height) / (lengthA * lengthB)
        if alignment > 0.5 { return .scroll }
        return stretch >= travel ? .pinch : .scroll
    }

    private mutating func advanceReleasingTwo(_ touches: [RemoteTrackpadTouch], id: Int, start: CGPoint,
                                              liftTime: TimeInterval, anchor: CGPoint,
                                              at time: TimeInterval) -> [RemoteTrackpadAction] {
        if touches.isEmpty {
            phase = .idle
            return time - liftTime <= Self.twoFingerLiftGap ? twoFingerTap(anchor: anchor) : []
        }
        guard touches.count == 1, touches[0].id == id else {
            phase = .ignored
            return []
        }
        let location = touches[0].location
        if hypot(location.x - start.x, location.y - start.y) > Self.intentThreshold { phase = .ignored }
        return []
    }

    /// 起点取凑齐那一刻各手指的中心：之前单指 / 双指没判定时走的那几点不算。
    private mutating func advancePendingSwipe(_ touches: [RemoteTrackpadTouch], start: [RemoteTrackpadTouch],
                                              startTime: TimeInterval, steady: Bool,
                                              at time: TimeInterval) -> [RemoteTrackpadAction] {
        let ids = Set(start.map(\.id)), now = Set(touches.map(\.id))
        let still = steady && Self.isStill(touches, since: start)
        guard now == ids else {
            if start.count == 3, touches.count == 4, now.isSuperset(of: ids) {
                beginSwipeOrIgnore(touches, at: time)
            } else if start.count == 3, still, now.isSubset(of: ids) {
                phase = .releasingThree(touches: start, startTime: startTime)
                return advanceReleasingThree(touches, start: start, startTime: startTime, at: time)
            } else {
                phase = touches.isEmpty ? .idle : .ignored
            }
            return []
        }
        guard let direction = Self.swipeDirection(from: Self.centroid(start), to: Self.centroid(touches)) else {
            phase = .pendingSwipe(touches: start, startTime: startTime, steady: still)
            return []
        }
        phase = .ignored
        return [start.count == 3 ? .swiped(direction) : .fourFingerSwiped(direction)]
    }

    private mutating func advanceReleasingThree(_ touches: [RemoteTrackpadTouch], start: [RemoteTrackpadTouch],
                                                startTime: TimeInterval, at time: TimeInterval) -> [RemoteTrackpadAction] {
        if touches.isEmpty {
            phase = .idle
            return !suppressesTap && time - startTime <= Self.threeFingerTapDuration ? [.threeFingerTapped] : []
        }
        if touches.count >= start.count || !Self.isStill(touches, since: start) { phase = .ignored }
        return []
    }

    /// 还在屏幕上的手指都没离开落下的地方；新来的手指算动了。
    private static func isStill(_ touches: [RemoteTrackpadTouch], since start: [RemoteTrackpadTouch]) -> Bool {
        touches.allSatisfy { touch in
            start.first { $0.id == touch.id }.map {
                hypot(touch.location.x - $0.location.x, touch.location.y - $0.location.y) <= threeFingerTapSlop
            } ?? false
        }
    }

    static func swipeDirection(from start: CGPoint, to end: CGPoint) -> RemoteSwipeDirection? {
        let dx = end.x - start.x, dy = end.y - start.y
        guard hypot(dx, dy) >= swipeThreshold else { return nil }
        if abs(dx) >= abs(dy) * swipeDominance { return dx < 0 ? .left : .right }
        if abs(dy) >= abs(dx) * swipeDominance { return dy < 0 ? .up : .down }
        return nil
    }

    /// `anchor`：两指落下时的中点，触摸屏模式下右键点在这里。
    private func twoFingerTap(anchor: CGPoint) -> [RemoteTrackpadAction] {
        suppressesTap ? [] : jump(to: anchor) + [.click(.right)]
    }

    /// 按着右键：两指一起滑，指针跟着走（菜单项逐个高亮）；任一根抬起就松开。中途碰到第三根不算结束。
    private mutating func advanceRightPress(_ touches: [RemoteTrackpadTouch], ids: Set<Int>, anchor: CGPoint, moved: Bool,
                                            at time: TimeInterval) -> [RemoteTrackpadAction] {
        let pressing = touches.filter { ids.contains($0.id) }
        guard pressing.count == ids.count else {
            phase = touches.isEmpty ? .idle : .ignored
            return [.dragEnded]
        }
        let center = Self.centroid(pressing)
        guard moved else {
            guard hypot(center.x - anchor.x, center.y - anchor.y) > Self.rightPressSlop else { return [] }
            phase = .rightPress(ids: ids, anchor: anchor, moved: true)
            tracked = center
            resetSamples(center, at: time)
            return jump(to: center)
        }
        record(center, at: time)
        let delta = stepTracked(to: center)
        guard delta != .zero else { return [] }
        return mode == .touch ? jump(to: center) : [.dragMoved(delta, speed: speed(at: time), location: center)]
    }

    private mutating func advanceScrolling(_ touches: [RemoteTrackpadTouch], ids: Set<Int>,
                                           at time: TimeInterval) -> [RemoteTrackpadAction] {
        guard touches.count == 2, Set(touches.map(\.id)) == ids else {
            phase = touches.isEmpty ? .idle : .ignored
            return [.scrollEnded(velocity: velocity(at: time))]
        }
        let center = Self.centroid(touches)
        record(center, at: time)
        let delta = stepTracked(to: center)
        return delta == .zero ? [] : [.scrollMoved(delta)]
    }

    private mutating func advancePinching(_ touches: [RemoteTrackpadTouch], ids: Set<Int>, distance: CGFloat,
                                          at time: TimeInterval) -> [RemoteTrackpadAction] {
        guard touches.count == 2, Set(touches.map(\.id)) == ids else {
            phase = touches.isEmpty ? .idle : .ignored
            return []
        }
        let center = Self.centroid(touches)
        let spread = Self.distance(touches)
        let delta = stepTracked(to: center)
        phase = .pinching(ids: ids, distance: spread)
        var actions: [RemoteTrackpadAction] = []
        if distance > 0, spread > 0, spread != distance { actions.append(.zoomed(by: spread / distance, anchor: center)) }
        if delta != .zero { actions.append(.panned(delta)) }
        return actions
    }

    private var endingActions: [RemoteTrackpadAction] {
        switch phase {
        case .drag, .rightPress:
            return [.dragEnded]
        case .scrolling, .touchScrolling:
            return [.scrollEnded(velocity: .zero)]
        default:
            return []
        }
    }

    // MARK: - 位移与速度

    private mutating func stepTracked(to point: CGPoint) -> CGSize {
        defer { tracked = point }
        return CGSize(width: point.x - tracked.x, height: point.y - tracked.y)
    }

    private mutating func resetSamples(_ point: CGPoint, at time: TimeInterval) {
        samples = [(time, point)]
        steps = []
        looseSpeed = 0
    }

    private mutating func record(_ point: CGPoint, at time: TimeInterval) {
        if let last = samples.last, time > last.time {
            let length = hypot(point.x - last.point.x, point.y - last.point.y)
            if time - last.time <= Self.longestMovingStep {
                steps.append((time, length, time - last.time))
            } else {
                looseSpeed = length / CGFloat(time - last.time)
            }
            steps.removeAll { time - $0.time >= Self.speedWindow }
        }
        samples.append((time, point))
        samples.removeAll { time - $0.time > Self.velocityWindow }
    }

    /// 最近一小段时间的平均速度。手指停下后再抬起，窗口里已没有移动，速度就是 0，不会甩出惯性。
    private func velocity(at time: TimeInterval) -> CGPoint {
        let recent = samples.filter { time - $0.time <= Self.velocityWindow }
        guard let first = recent.first, let last = recent.last, last.time > first.time else { return .zero }
        let duration = CGFloat(last.time - first.time)
        return CGPoint(x: (last.point.x - first.point.x) / duration, y: (last.point.y - first.point.y) / duration)
    }

    /// 指针加速用的手指速度：最近一小段走过的**路程**除以时间。不用 `velocity`：它是首尾两点的净位移，手指掉头、画弧时
    /// 远小于真实速度；它的窗口还把落指后的停顿算进来，每划一下的前 100 ms 都被判慢，光标起步就掉队。
    private func speed(at time: TimeInterval) -> CGFloat {
        min(speed(at: time, over: Self.speedWindow), speed(at: time, over: Self.brakingWindow))
    }

    private func speed(at time: TimeInterval, over window: TimeInterval) -> CGFloat {
        let recent = steps.filter { time - $0.time < window }
        let duration = recent.reduce(0) { $0 + $1.duration }
        guard duration > 0 else { return looseSpeed }
        return recent.reduce(0) { $0 + $1.length } / CGFloat(duration)
    }

    private static func centroid(_ touches: [RemoteTrackpadTouch]) -> CGPoint {
        let count = CGFloat(touches.count)
        return CGPoint(x: touches.reduce(0) { $0 + $1.location.x } / count,
                       y: touches.reduce(0) { $0 + $1.location.y } / count)
    }

    private static func distance(_ touches: [RemoteTrackpadTouch]) -> CGFloat {
        hypot(touches[0].location.x - touches[1].location.x, touches[0].location.y - touches[1].location.y)
    }
}
