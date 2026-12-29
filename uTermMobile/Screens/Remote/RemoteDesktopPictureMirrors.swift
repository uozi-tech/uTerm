import AVFoundation
import CoreVideo

/// 几个显示层都放同一张整块画面，各自拉伸、裁掉不同的地方：菜单栏让开圆角（`RemoteDesktopMenuBarStage`）、窗口四周补边
/// （`RemoteDesktopWindowEdgeStage`）共用。和底图走同一种显示层，颜色、HDR、10 位都和底图一模一样，不用自己转换。
///
/// 送画面在送显示的队列上（`present`），排版在主线程。没在用时只记着最近一张，不送、不占显示。
nonisolated final class RemoteDesktopPictureMirrors: @unchecked Sendable {
    /// 每个显示层外面裁剪用的那一层，由调用方挂到界面上。
    @MainActor let clips: [CALayer]
    @MainActor private let pictures: [AVSampleBufferDisplayLayer]

    private let lock = NSLock()
    private let renderers: [RemoteDesktopRenderer]
    /// 用着的那几个。
    private var active: Set<Int> = []
    /// 最近一张整块画面：静止的桌面上才轮到要用时（菜单栏高度比画面晚到、窗口刚调好大小），Mac 不会再送一张来。
    private var latest: CVPixelBuffer?

    @MainActor init(count: Int) {
        let pictures = (0..<count).map { _ in
            let layer = AVSampleBufferDisplayLayer()
            layer.videoGravity = .resize
            return layer
        }
        renderers = pictures.map { RemoteDesktopRenderer($0.sampleBufferRenderer) }
        self.pictures = pictures
        clips = pictures.map { picture in
            let clip = CALayer()
            clip.masksToBounds = true
            clip.addSublayer(picture)
            return clip
        }
    }

    /// 送显示的队列上调：底图刚送了哪一张，这里就送同一张。
    func present(_ image: CVPixelBuffer) {
        lock.withLock {
            latest = image
            for index in active { renderers[index].enqueue(image) }
        }
    }

    @MainActor func setActive(_ value: Set<Int>) {
        lock.withLock {
            guard value != active else { return }
            if let latest { for index in value.subtracting(active) { renderers[index].enqueue(latest) } }
            active = value
        }
    }

    /// 第 `index` 个：露出 `clip` 这一块，整张画面拉成 `picture` 那么大（同一坐标系）。视频帧里内容只占一部分时按
    /// `contentFraction` / `contentOrigin` 放大对齐，和底图同一算法。在关掉隐式动画的事务里调。
    @MainActor func place(_ index: Int, clip: CGRect, picture: CGRect, contentFraction: CGSize, contentOrigin: CGPoint) {
        clips[index].frame = clip
        let width = picture.width / contentFraction.width, height = picture.height / contentFraction.height
        pictures[index].frame = CGRect(x: picture.minX - clip.minX - contentOrigin.x * width,
                                       y: picture.minY - clip.minY - contentOrigin.y * height, width: width, height: height)
    }
}
