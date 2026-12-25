import AVFoundation
import CoreVideo
import UIKit

/// 菜单栏让开屏幕圆角时盖在画面顶上的那一条（几何见 `RemoteDesktopMenuBarFit`）。
///
/// 三个显示层放的都是同一张整块画面，只是拉伸、裁法不同：中间把整条菜单栏压窄，两端把画面最边上那一截拉开补满。
/// 和底图走同一种显示层，颜色、HDR、10 位都和底图一模一样，不用自己转换。下沿淡出到底图：菜单栏是透明的，压窄后里面的
/// 壁纸和下面错开，硬切会有一条明显的缝。
///
/// 送画面在送显示的队列上（`present`），排版在主线程。没在用时只记着最近一张，不送、不占显示。
nonisolated final class RemoteDesktopMenuBarStage: @unchecked Sendable {
    /// 下沿从菜单栏高度的哪儿开始淡出：字都在它上面。
    static let fadeStart: CGFloat = 0.75

    @MainActor let layer = CALayer()
    /// 左端、中间、右端（中间盖在两端上面）。
    @MainActor private var clips: [CALayer] = []
    @MainActor private var pictures: [AVSampleBufferDisplayLayer] = []
    @MainActor private let fade = CAGradientLayer()

    private let lock = NSLock()
    private let renderers: [RemoteDesktopRenderer]
    private var active = false
    /// 最近一张整块画面：静止的桌面上才轮到收菜单栏时（菜单栏高度比画面晚到、从放大回到适配），Mac 不会再送一张来。
    private var latest: CVPixelBuffer?

    @MainActor init() {
        let pictures = (0..<3).map { _ in
            let layer = AVSampleBufferDisplayLayer()
            layer.videoGravity = .resize
            return layer
        }
        renderers = pictures.map { RemoteDesktopRenderer($0.sampleBufferRenderer) }
        self.pictures = pictures
        for picture in pictures {
            let clip = CALayer()
            clip.masksToBounds = true
            clip.addSublayer(picture)
            layer.addSublayer(clip)
            clips.append(clip)
        }
        clips[1].zPosition = 1
        fade.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        fade.locations = [0, NSNumber(value: Self.fadeStart), 1]
        layer.mask = fade
        layer.isHidden = true
    }

    /// 送显示的队列上调：底图刚送了哪一张，这里就送同一张。
    func present(_ image: CVPixelBuffer) {
        lock.withLock {
            latest = image
            if active { renderers.forEach { $0.enqueue(image) } }
        }
    }

    /// 用不用得上（菜单栏显示着、角落进圆角）。放大着也算用得上：回到适配时画面已经是最新的。
    @MainActor private func setActive(_ value: Bool) {
        lock.withLock {
            guard value != active else { return }
            active = value
            if value, let latest { renderers.forEach { $0.enqueue(latest) } }
        }
    }

    /// 画布排版时调（已经在关掉隐式动画的事务里）。`size` 是画面此刻的大小，`needed` 见 `setActive`。
    /// `fit` 为 nil 时不显示。视频帧里内容只占一部分时按 `contentFraction` / `contentOrigin` 放大对齐，和底图同一算法。
    @MainActor func layout(_ fit: RemoteDesktopMenuBarFit?, size: CGSize, needed: Bool,
                           contentFraction: CGSize, contentOrigin: CGPoint) {
        setActive(needed)
        guard let fit, size.width > 0, size.height > 0 else {
            layer.isHidden = true
            return
        }
        layer.isHidden = false
        layer.frame = CGRect(x: 0, y: 0, width: size.width, height: fit.height * size.height)
        fade.frame = layer.bounds
        for (index, piece) in fit.pieces(in: size).enumerated() {
            clips[index].frame = piece.clip
            let width = piece.picture.width / contentFraction.width, height = piece.picture.height / contentFraction.height
            pictures[index].frame = CGRect(x: piece.picture.minX - piece.clip.minX - contentOrigin.x * width,
                                           y: -contentOrigin.y * height, width: width, height: height)
        }
    }
}
