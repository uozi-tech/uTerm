import CoreVideo
import UIKit

/// 菜单栏让开屏幕圆角时盖在画面顶上的那一条（几何见 `RemoteDesktopMenuBarFit`）。
///
/// 三个显示层放的都是同一张整块画面（`RemoteDesktopPictureMirrors`），只是拉伸、裁法不同：中间把整条菜单栏压窄，两端把画面
/// 最边上那一截拉开补满。下沿淡出到底图：菜单栏是透明的，压窄后里面的壁纸和下面错开，硬切会有一条明显的缝。
nonisolated final class RemoteDesktopMenuBarStage: Sendable {
    /// 下沿从菜单栏高度的哪儿开始淡出：字都在它上面。
    static let fadeStart: CGFloat = 0.75

    @MainActor let layer = CALayer()
    @MainActor private let fade = CAGradientLayer()
    /// 左端、中间、右端（中间盖在两端上面）。
    private let mirrors: RemoteDesktopPictureMirrors

    @MainActor init() {
        mirrors = RemoteDesktopPictureMirrors(count: 3)
        mirrors.clips.forEach(layer.addSublayer)
        mirrors.clips[1].zPosition = 1
        fade.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        fade.locations = [0, NSNumber(value: Self.fadeStart), 1]
        layer.mask = fade
        layer.isHidden = true
    }

    /// 送显示的队列上调：底图刚送了哪一张，这里就送同一张。
    func present(_ image: CVPixelBuffer) { mirrors.present(image) }

    /// 画布排版时调（已经在关掉隐式动画的事务里）。`size` 是画面此刻的大小，`fit` 为 nil 时不显示。
    /// `needed`：用不用得上（菜单栏显示着、角落进圆角）。放大着也算用得上：回到适配时画面已经是最新的。
    @MainActor func layout(_ fit: RemoteDesktopMenuBarFit?, size: CGSize, needed: Bool,
                           contentFraction: CGSize, contentOrigin: CGPoint) {
        mirrors.setActive(needed ? [0, 1, 2] : [])
        guard let fit, size.width > 0, size.height > 0 else {
            layer.isHidden = true
            return
        }
        layer.isHidden = false
        layer.frame = CGRect(x: 0, y: 0, width: size.width, height: fit.height * size.height)
        fade.frame = layer.bounds
        for (index, piece) in fit.pieces(in: size).enumerated() {
            mirrors.place(index, clip: piece.clip, picture: piece.picture, contentFraction: contentFraction, contentOrigin: contentOrigin)
        }
    }
}
