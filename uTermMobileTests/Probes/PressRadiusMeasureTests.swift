import UIKit
import XCTest
@testable import uTermMobile

/// 手指搭着和用力按住，接触半径（`UITouch.majorRadius`）差多少？手机屏量不到力度，想知道能不能拿它代替。
///
/// 屏幕上有提示，跟着做就行（约两分钟）。每次触摸的半径曲线打成一行 JSON（`[press-radius]`），另挂一份附件。
/// 2026-12-20 Duo 的结论：半径一档 11.3 点；手指停着时系统不更新它，一挪动才给新值，所以「按住不动」期间看不出来，
/// 开始移动的那一刻分得开（`RemoteTrackpadGesture.firmRatio`）。换机型、换手指要重新量时再跑。
/// 默认跳过：`TEST_RUNNER_UTERM_PRESS_RADIUS=<最多等几秒>`。真机上跑；模拟器的半径是定值，只能走通流程。
@MainActor
final class PressRadiusMeasureTests: XCTestCase {
    func testMeasureRestingAndPressing() async throws {
        guard let limit = ProcessInfo.processInfo.environment["UTERM_PRESS_RADIUS"].flatMap(Double.init) else {
            throw XCTSkip("只在量接触半径时跑，要有人照屏幕上的提示做")
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        // 盖在应用锁之类的窗口上面。
        window.windowLevel = .alert + 1
        let page = PressRadiusPage(frame: window.bounds)
        page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let host = UIViewController()
        host.view = page
        window.rootViewController = host
        window.isHidden = false
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            window.isHidden = true
        }
        print("[press-radius] 开始 屏幕 \(scene.screen.maximumFramesPerSecond) Hz 力度支持 \(page.traitCollection.forceTouchCapability == .available)")
        let deadline = Date().addingTimeInterval(limit)
        while !page.isFinished, Date() < deadline { try await Task.sleep(for: .milliseconds(200)) }
        let attachment = XCTAttachment(string: page.lines.joined(separator: "\n"))
        attachment.name = "press-radius.jsonl"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("[press-radius] 结束 完成 \(page.isFinished) 共 \(page.lines.count) 次")
        // 让人看到「完成」再收。
        try await Task.sleep(for: .seconds(2))
    }
}

/// 提示 + 记录。每一步做够次数自动进下一步。
@MainActor
private final class PressRadiusPage: UIView {
    private struct Step {
        let label: String
        let title: String
        let detail: String
        /// 停够 `holdTime` 之后屏幕变色，同时显示这句话。轻点那一步没有。
        let cue: String?
        let count: Int
        /// 停够之后要不要移动。
        var moves = false
    }

    /// 停这么久才出提示；在那之前挪出 `stillness` 就不算。
    private static let holdTime: TimeInterval = 0.7
    private static let stillness: CGFloat = 10

    private let steps = [
        Step(label: "rest", title: "轻轻搭着，变色再滑",
             detail: "像平时移动光标那样把手指搭上屏幕，不用力。别动，等屏幕变蓝，再滑开。",
             cue: "滑开", count: 12, moves: true),
        Step(label: "press", title: "用力按住不动，变色再松",
             detail: "像按下 MacBook 触控板那样用力按下去。别滑动，等屏幕变蓝，再松开。", cue: "松开", count: 12),
        Step(label: "press-drag", title: "用力按住，变色再拖",
             detail: "用力按下去，等屏幕变蓝，保持用力拖一段，再松开。", cue: "保持用力，拖一段", count: 12, moves: true),
        Step(label: "tap", title: "轻点", detail: "像平时单击那样点一下。", cue: nil, count: 8),
        Step(label: "rest", title: "最后：轻轻搭着，变色再滑",
             detail: "和第一步一样，不用力。", cue: "滑开", count: 8, moves: true),
    ]

    private(set) var lines: [String] = []
    private(set) var isFinished = false
    private var index = 0
    private var done = 0
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let countLabel = UILabel()
    private let noteLabel = UILabel()
    private var link: CADisplayLink?
    private var touch: UITouch?
    private var began: CFTimeInterval = 0
    private var origin = CGPoint.zero
    private var farthest: CGFloat = 0
    /// 停够了、已经出了提示；提示之前先动了。
    private var cued = false
    private var movedEarly = false
    /// 毫秒、半径、容差、横向位移、纵向位移、力度。
    private var samples: [[Double]] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        titleLabel.font = .systemFont(ofSize: 30, weight: .bold)
        detailLabel.font = .systemFont(ofSize: 18)
        countLabel.font = .monospacedDigitSystemFont(ofSize: 48, weight: .semibold)
        noteLabel.font = .systemFont(ofSize: 24, weight: .semibold)
        titleLabel.textColor = .white
        detailLabel.textColor = .lightGray
        countLabel.textColor = .systemGreen
        noteLabel.textColor = .systemOrange
        let stack = UIStackView(arrangedSubviews: [titleLabel, detailLabel, countLabel, noteLabel])
        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .center
        for label in [titleLabel, detailLabel, countLabel, noteLabel] {
            label.numberOfLines = 0
            label.textAlignment = .center
        }
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 32),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.widthAnchor, constant: -48),
        ])
        show(note: "在下面空白的地方做")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        link?.invalidate()
        guard window != nil else { return }
        // 手指停着时系统不派发 moved，半径却可能在变：每帧自己读。
        let link = CADisplayLink(target: self, selector: #selector(frameTick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func show(note: String) {
        guard index < steps.count else {
            titleLabel.text = "完成"
            detailLabel.text = "数据已经传回 Mac，可以放下手机了。"
            countLabel.text = nil
            noteLabel.text = nil
            return
        }
        let step = steps[index]
        titleLabel.text = "\(index + 1) / \(steps.count)  \(step.title)"
        detailLabel.text = step.detail
        countLabel.text = "\(done) / \(step.count)"
        noteLabel.text = note
    }

    @objc private func frameTick() {
        sample()
        guard touch != nil, !cued, !movedEarly, let cue = steps[index].cue else { return }
        if farthest > Self.stillness {
            movedEarly = true
            show(note: "动早了：先停住，等屏幕变蓝")
        } else if CACurrentMediaTime() - began >= Self.holdTime {
            cued = true
            backgroundColor = UIColor(red: 0, green: 0.2, blue: 0.55, alpha: 1)
            show(note: cue)
        }
    }

    private func sample() {
        guard let touch else { return }
        let point = touch.location(in: self)
        farthest = max(farthest, hypot(point.x - origin.x, point.y - origin.y))
        samples.append([(CACurrentMediaTime() - began) * 1000, touch.majorRadius, touch.majorRadiusTolerance,
                        point.x - origin.x, point.y - origin.y, touch.force])
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !isFinished, touch == nil, let first = touches.first else { return }
        touch = first
        began = CACurrentMediaTime()
        origin = first.location(in: self)
        farthest = 0
        cued = false
        movedEarly = false
        samples = []
        sample()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, cancelled: false) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, cancelled: true) }

    private func finish(_ touches: Set<UITouch>, cancelled: Bool) {
        guard let touch, touches.contains(touch) else { return }
        self.touch = nil
        let duration = CACurrentMediaTime() - began
        let step = steps[index]
        backgroundColor = .black
        let accepted: Bool
        if step.cue == nil {
            accepted = !cancelled && duration < 0.35 && farthest < Self.stillness
        } else {
            accepted = !cancelled && cued && (step.moves ? farthest > 25 : farthest < 2 * Self.stillness)
        }
        let rows = samples.map { "[" + $0.map { String(format: "%.1f", $0) }.joined(separator: ",") + "]" }.joined(separator: ",")
        let line = "{\"step\":\(index + 1),\"label\":\"\(step.label)\",\"ok\":\(accepted),"
            + "\"ms\":\(Int(duration * 1000)),\"x\":\(Int(origin.x)),\"y\":\(Int(origin.y)),\"s\":[\(rows)]}"
        lines.append(line)
        print("[press-radius] \(line)")
        guard accepted else {
            let reason = step.cue == nil ? "点一下就松开" : movedEarly ? "动早了：先停住，等屏幕变蓝"
                : !cued ? "松早了：等屏幕变蓝" : step.moves ? "变蓝后要滑开一段" : "这一步不要滑动"
            return show(note: "不算：" + reason)
        }
        done += 1
        var note = ""
        if done == step.count {
            done = 0
            index += 1
            note = "换下一种做法了，先看提示"
            isFinished = index == steps.count
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        show(note: note)
    }
}
