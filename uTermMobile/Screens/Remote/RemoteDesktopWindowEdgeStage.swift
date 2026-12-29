import CoreVideo
import UIKit

/// 只看一个窗口时，窗口四周让出来的地方用它边缘的颜色补满（几何见 `RemoteDesktopWindowEdgeFill`）。
///
/// 四条边盖在画面上面，四个角垫在画面下面，从画面切出的圆角里露出来。没空出来的那几边不送画面。
nonisolated final class RemoteDesktopWindowEdgeStage: Sendable {
    /// 挂在画面上面。
    @MainActor let above = CALayer()
    /// 挂在画面下面。
    @MainActor let below = CALayer()
    /// 前四个是边，后四个是角。
    private let mirrors: RemoteDesktopPictureMirrors

    @MainActor init() {
        mirrors = RemoteDesktopPictureMirrors(count: 8)
        for (index, clip) in mirrors.clips.enumerated() { (index < 4 ? above : below).addSublayer(clip) }
        above.isHidden = true
        below.isHidden = true
    }

    /// 送显示的队列上调：底图刚送了哪一张，这里就送同一张。
    func present(_ image: CVPixelBuffer) { mirrors.present(image) }

    /// 画布排版时调（已经在关掉隐式动画的事务里）。`needed`：现在或回到适配时用得上，见 `needsWindowEdgeFill`。
    @MainActor func layout(_ fill: RemoteDesktopWindowEdgeFill?, needed: Bool, contentFraction: CGSize, contentOrigin: CGPoint) {
        above.isHidden = fill == nil
        below.isHidden = fill == nil
        guard let fill else {
            if !needed { mirrors.setActive([]) }
            return
        }
        let pieces = fill.edges + fill.corners
        mirrors.setActive(Set(pieces.indices.filter { !pieces[$0].clip.isEmpty }))
        for (index, piece) in pieces.enumerated() {
            mirrors.clips[index].isHidden = piece.clip.isEmpty
            guard !piece.clip.isEmpty else { continue }
            mirrors.place(index, clip: piece.clip, picture: piece.picture, contentFraction: contentFraction, contentOrigin: contentOrigin)
        }
    }
}
