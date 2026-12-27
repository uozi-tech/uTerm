import CoreGraphics
import Foundation
import MarkdownCore

/// 文档里一张图（`![](…)`）的画面：一张位图和它在页面上的大小（点）。位图的一个像素是一个点（同网页），矢量图另给。
nonisolated struct MarkdownPicture: @unchecked Sendable {
    let image: CGImage
    let size: CGSize

    init(image: CGImage, size: CGSize? = nil) {
        self.image = image
        self.size = size ?? CGSize(width: image.width, height: image.height)
    }
}

/// 文档里的图在页面上多大：不放大；高不超过 `maxPreviewHeight`（按比例缩），宽不超过给的宽度（核心自己再按一栏缩）。
nonisolated enum MarkdownImageLayout {
    static let maxPreviewHeight: CGFloat = 520

    static func displaySize(intrinsic: CGSize, availableWidth: CGFloat, maxHeight: CGFloat = maxPreviewHeight) -> CGSize {
        guard intrinsic.width.isFinite, intrinsic.height.isFinite, intrinsic.width > 0, intrinsic.height > 0 else {
            return .zero
        }
        let widthLimit = availableWidth.isFinite && availableWidth > 0 ? availableWidth : intrinsic.width
        let heightLimit = maxHeight.isFinite && maxHeight > 0 ? maxHeight : intrinsic.height
        let scale = min(1, widthLimit / intrinsic.width, heightLimit / intrinsic.height)
        return CGSize(width: (intrinsic.width * scale).rounded(.down), height: (intrinsic.height * scale).rounded(.down))
    }
}

/// 文档里的图从哪来：给源码里的地址（原样，`pic.png`、`../a/b.jpg`），回一张图；nil = 没有（读不到、不让读、解不开），
/// 核心在那里画一个小方框。读、解码由来源自己在后台做；宿主只按核心要的尺寸缩成像素交给它。
typealias MarkdownImageSource = @MainActor (String) async -> MarkdownPicture?

/// 宿主自己画的图（会话记录的行内图：工具行、思考、最上最下那一行）：认得的地址由它答尺寸、画像素，不走图片来源。
@MainActor
protocol MarkdownDocumentInlineArt: AnyObject {
    func owns(_ address: String) -> Bool
    /// 多大（点）；一行最宽到这一栏（`maxWidth`）。答的宽比 `maxWidth` 窄 = 没被它截短：栏宽变了、只要还放得下就不再问。
    func size(of address: String, maxWidth: CGFloat) -> CGSize
    func pixels(of address: String, size: CGSize, pixelWidth: Int, pixelHeight: Int,
                appearance: MarkdownPlatformAppearance, hovered: Bool) -> (bytes: [UInt8], bytesPerRow: Int)?
    /// 点得动（展开、收起、打开）：指针在上面是手形，点了交给 `press`。
    func isPressable(_ address: String) -> Bool
    /// Mac：指针在上面时换成露出箭头的那张。
    func revealsOnHover(_ address: String) -> Bool
    func press(_ address: String)
    /// Mac：指针在上面停一会儿时的说明；没有为 nil。
    func hint(_ address: String) -> String?
}

extension MarkdownDocumentInlineArt {
    func hint(_ address: String) -> String? { nil }
}

/// 读屏（VoiceOver）的一项。Metal 画出来的页面读屏看不见，由用处给出各项（会话记录：`AgentTranscriptDocument.accessibilityEntries`），
/// 宿主挂成元素；没给的（文件预览）整篇的字挂成一个元素。
nonisolated struct MarkdownAccessibilityEntry: Equatable, Sendable {
    nonisolated enum Role: Equatable, Sendable {
        /// 一段字（消息、展开的内容、计划的一步）。
        case text
        /// 淡字的提示（通知、图片、上下文已压缩……）。
        case note
        /// 点了做一件事（显示全部、子代理入口、加载更早的消息）。
        case button
        /// 点了展开、收起。
        case disclosure(isOpen: Bool)
    }

    /// 换了文档（展开一行、接上新消息）还是同一个编号：读屏的焦点留在原处。
    let id: String
    /// 在整篇里占的字节：定位用。
    let range: Range<Int>
    let role: Role
    /// 谁说的（你说的话是「你」），其余空。
    let label: String
    let text: String
    /// 按下去交给宿主的键（`MarkdownDocumentView.onKey`）。
    let key: String?
    /// 读屏念完之后的提示（按钮：「点按编辑并重发」）。
    var hint: String = ""
    /// 另外几个有名字的动作（「编辑」），按下去同样把键交给宿主。
    var actions: [Action] = []

    nonisolated struct Action: Equatable, Sendable {
        let name: String
        let key: String
    }
}

/// 答核心要的图（`mdcore_image_wanted`），两端的宿主共用：行内图交给 `inlineArt` 当场画；文档里的图向 `source` 要，
/// 回来之后补答尺寸，核心要像素时在后台缩成它要的大小再交过去。没有来源、来源说没有的答 0（核心画小方框）。
@MainActor
final class MarkdownDocumentImages {
    nonisolated(unsafe) private let ctx: UnsafeMutableRawPointer?
    weak var inlineArt: (any MarkdownDocumentInlineArt)?
    /// 文档里的嵌入槽（`uterm-slot:`）：尺寸由它答，像素给透明的。
    weak var slots: MarkdownDocumentSlots?
    var source: MarkdownImageSource? {
        didSet { forgetPictures() }
    }
    /// 读回来的图补答了尺寸（页面高度变了）：宿主更新页面范围、画一帧。
    var onSizes: (() -> Void)?
    /// 缩好的像素交过去了：画一帧。
    var onPixels: (() -> Void)?

    /// 给过核心像素的行内图（地址 → 核心要的像素尺寸）：Mac 悬停时按这个尺寸重画一张换上去。
    private var artPixels: [String: (width: Int, height: Int)] = [:]
    /// 答过核心的行内图尺寸。
    private var artSizes: [String: CGSize] = [:]
    /// 尺寸跟着栏宽变了、像素还是旧宽画的行内图（不在视口里，没有当场重画）：停稳了再画。
    private var staleArt: Set<String> = []
    /// 核心手里的行内图、槽的尺寸是按多宽的一栏答的（一行最宽到栏宽，摘要截得不一样）：栏宽变了要换（`refit`）。0 = 还没答过。
    private(set) var artColumnWidth: CGFloat = 0

    private var pictures: [String: MarkdownPicture] = [:]
    private var missing: Set<String> = []
    private var loading: Set<String> = []
    private var rendering: Set<String> = []
    /// 换了文档、换了来源加一：在路上的读取回来时作废。
    private var generation = 0
    /// 宿主放掉了渲染器：之后什么都不交给核心。
    nonisolated(unsafe) private var isClosed = false

    init(ctx: UnsafeMutableRawPointer?) {
        self.ctx = ctx
    }

    /// 宿主要放掉渲染器之前调（`deinit` 里，主线程）。
    nonisolated func close() { isClosed = true }

    /// 读回来的图都丢掉（换了文档、换了来源）：核心之后再要就重新读。
    func forgetPictures() {
        generation += 1
        pictures = [:]
        missing = []
        loading = []
        rendering = []
    }

    /// 外观变了：行内图要按新颜色重画。核心随后重要一遍尺寸和像素（文档里的图从手里的那份答）。
    func forgetArt() {
        artPixels = [:]
        artSizes = [:]
        staleArt = []
        artColumnWidth = 0
        // 调它的地方随后都让核心忘掉全部的图（`mdcore_forget_images`）：槽的尺寸核心也会重新问。
        slots?.forgetSizes()
    }

    /// 答核心这一轮要的：尺寸一次答完（这些块一起重排），行内图的像素当场画（几毫秒），文档里的图在后台缩。
    /// 答了尺寸返回 true（页面高度可能变了）。
    @discardableResult
    func answer(columnWidth: CGFloat, appearance: MarkdownPlatformAppearance, hovered: (String) -> Bool) -> Bool {
        guard !isClosed else { return false }
        var length = 0, pixelWidth = 0, pixelHeight = 0
        var sizes: [NewSize] = []
        while let bytes = mdcore_image_wanted(ctx, &length, &pixelWidth, &pixelHeight) {
            let address = String(decoding: UnsafeRawBufferPointer(start: bytes, count: length), as: UTF8.self)
            if let slots, let id = MarkdownDocumentSlot.id(fromAddress: address) {
                if pixelWidth <= 0 || pixelHeight <= 0 {
                    // 一个像素宽就够（`pixels_wide`）：画面上那一块是空的，原生视图摆在那里。
                    sizes.append((address, slots.size(of: id, columnWidth: columnWidth), 1))
                } else {
                    let clear = [UInt8](repeating: 0, count: pixelWidth * pixelHeight * 4)
                    clear.withUnsafeBytes { pixels in
                        mdcore_set_image_pixels(ctx, bytes, length, pixels.baseAddress, pixelWidth, pixelHeight, pixelWidth * 4)
                    }
                }
                continue
            }
            if let art = inlineArt, art.owns(address) {
                if pixelWidth <= 0 || pixelHeight <= 0 {
                    let size = art.size(of: address, maxWidth: columnWidth)
                    artSizes[address] = size
                    sizes.append((address, size, 0))
                    continue
                }
                giveArt(address, size: art.size(of: address, maxWidth: columnWidth), pixelWidth: pixelWidth,
                        pixelHeight: pixelHeight, appearance: appearance, hovered: hovered(address))
                continue
            }
            if pixelWidth <= 0 || pixelHeight <= 0 {
                if let picture = pictures[address] {
                    sizes.append((address, Self.pageSize(of: picture), picture.image.width))
                } else if source == nil || missing.contains(address) {
                    sizes.append((address, .zero, 0))
                } else {
                    load(address)
                }
            } else if let picture = pictures[address] {
                render(picture, address: address, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
            }
        }
        artColumnWidth = columnWidth
        guard !sizes.isEmpty else { return false }
        giveSizes(sizes)
        return true
    }

    /// 文档里马上要换上 `text` 这一段（接上新消息、流式、展开一行）：里面没见过的行内图先把尺寸和像素交给核心，那一行画出来的
    /// 第一帧就是完整的，不先闪一个占位的灰点。一次换上很多行的只管头尾各 `preparedArtPerSide` 张（露出来的在头上或者在末尾），
    /// 别的照旧等核心来要。
    func prepareArt(in text: String, scale: Double, appearance: MarkdownPlatformAppearance, hovered: (String) -> Bool) {
        guard !isClosed, let art = inlineArt, artColumnWidth > 0 else { return }
        var fresh: [String] = []
        for piece in text.components(separatedBy: "](").dropFirst() {
            let address = String(piece.prefix { $0 != ")" && $0 != "\n" })
            if artSizes[address] == nil, art.owns(address) { fresh.append(address) }
        }
        guard !fresh.isEmpty else { return }
        fresh = fresh.prefix(Self.preparedArtPerSide) + fresh.dropFirst(Self.preparedArtPerSide).suffix(Self.preparedArtPerSide)
        giveSizes(fresh.map { address in
            let size = art.size(of: address, maxWidth: artColumnWidth)
            artSizes[address] = size
            return (address, size, 0)
        })
        drawArt(fresh, scale: scale, appearance: appearance, hovered: hovered)
    }

    private static let preparedArtPerSide = 15

    /// 给过尺寸、还没画过的这几张行内图画好交给核心，不等它画过一帧再来要：没有像素的图画出来是一个灰框。
    /// 像素数照核心自己会要的算（`image_show`：宽向上取整，高按比例）。
    func drawArt(_ addresses: [String], scale: Double, appearance: MarkdownPlatformAppearance, hovered: (String) -> Bool) {
        for address in addresses where artPixels[address] == nil {
            guard !isClosed, let size = artSizes[address], size.width > 0, size.height > 0 else { continue }
            let width = (size.width * scale).rounded(.up)
            giveArt(address, size: size, pixelWidth: Int(width), pixelHeight: max(Int((width * size.height / size.width).rounded()), 1),
                    appearance: appearance, hovered: hovered(address))
        }
    }

    private func giveArt(_ address: String, size: CGSize, pixelWidth: Int, pixelHeight: Int,
                         appearance: MarkdownPlatformAppearance, hovered: Bool) {
        guard let drawn = inlineArt?.pixels(of: address, size: size, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                                            appearance: appearance, hovered: hovered) else { return }
        artPixels[address] = (pixelWidth, pixelHeight)
        Self.withBytes(of: address) { name, length in
            drawn.bytes.withUnsafeBytes { pixels in
                mdcore_set_image_pixels(ctx, name, length, pixels.baseAddress, pixelWidth, pixelHeight, drawn.bytesPerRow)
            }
        }
    }

    private static func withBytes<T>(of address: String, _ body: (UnsafePointer<CChar>?, Int) -> T) -> T {
        var address = address
        return address.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { body($0.baseAddress, $0.count) }
        }
    }

    /// 要交给核心的一张图的新尺寸（`pixelsWide` 见 `mdcore_image_size`）。
    typealias NewSize = (address: String, size: CGSize, pixelsWide: Int)

    /// 栏宽变了（拖分隔条、改窗口宽：一秒几十次）：跟着栏宽走的尺寸换成新的，由宿主在核心按新宽排之后交给它（`give`）。
    /// 不叫核心忘掉重问（`mdcore_forget_images`）：那样整篇每个槽都要重新量一遍高，量完之前占位是空的，卡片闪一下、
    /// 里面的状态（展开的详情）跟着丢（2026-12-20 用户报：拖分隔条很卡）。
    /// `scale`：一个点几个像素，看得见的行内图按它当场重画。
    func refit(columnWidth: CGFloat, scale: Double, appearance: MarkdownPlatformAppearance,
               hovered: (String) -> Bool) -> [NewSize] {
        guard !isClosed else { return [] }
        let old = artColumnWidth
        artColumnWidth = columnWidth
        var sizes: [NewSize] = (slots?.refit(columnWidth: columnWidth) ?? []).map { ($0.address, $0.size, 1) }
        guard let art = inlineArt else { return sizes }
        for (address, size) in artSizes where size.width >= old || size.width > columnWidth {
            let fitted = art.size(of: address, maxWidth: columnWidth)
            guard fitted != size else { continue }
            artSizes[address] = fitted
            sizes.append((address, fitted, 0))
            guard artPixels[address] != nil else { continue }
            // 核心只在像素不够时才再要：变窄了它拿旧的压扁了画。看得见的现在就重画，别的停稳了再画。
            staleArt.insert(address)
            if isShown(address) { redrawStaleArt(address, scale: scale, appearance: appearance, hovered: hovered(address)) }
        }
        return sizes
    }

    /// 栏宽停稳了：视口外面那些行内图按新宽重画，一次一张。没有要画的了返回 false。
    func redrawNextStaleArt(scale: Double, appearance: MarkdownPlatformAppearance, hovered: (String) -> Bool) -> Bool {
        guard !isClosed, let address = staleArt.first else { return false }
        redrawStaleArt(address, scale: scale, appearance: appearance, hovered: hovered(address))
        return true
    }

    private func redrawStaleArt(_ address: String, scale: Double, appearance: MarkdownPlatformAppearance, hovered: Bool) {
        staleArt.remove(address)
        guard let size = artSizes[address] else { return }
        artPixels[address] = (max(Int((size.width * scale).rounded()), 1), max(Int((size.height * scale).rounded()), 1))
        _ = repaintArt(address, appearance: appearance, hovered: hovered)
    }

    /// 上一帧里这张图在视口里。
    private func isShown(_ address: String) -> Bool {
        var width = 0, height = 0
        return Self.withBytes(of: address) { mdcore_image_shown(ctx, $0, $1, &width, &height) }
    }

    /// 把 `refit` 算好的尺寸交给核心（核心已经按新宽排过之后）。
    func give(_ sizes: [NewSize]) {
        guard !isClosed, !sizes.isEmpty else { return }
        giveSizes(sizes)
    }

    /// 交给核心的大小：图自己的大小，太高的按比例缩到 `MarkdownImageLayout.maxPreviewHeight`（宽由核心按一栏缩）。
    private static func pageSize(of picture: MarkdownPicture) -> CGSize {
        MarkdownImageLayout.displaySize(intrinsic: picture.size, availableWidth: .infinity)
    }

    /// 嵌入槽的新尺寸（内容变高了、换了内容）：一个像素宽。
    func giveSlotSizes(_ sizes: [(address: String, size: CGSize)]) {
        guard !isClosed, !sizes.isEmpty else { return }
        giveSizes(sizes.map { ($0.address, $0.size, 1) })
    }

    private func giveSizes(_ sizes: [NewSize]) {
        let names = sizes.map { strdup($0.address) }
        defer { names.forEach { free($0) } }
        let answers = zip(sizes, names).map { entry, name in
            mdcore_image_size(address: name, length: entry.address.utf8.count, width: entry.size.width,
                              height: entry.size.height, pixels_wide: entry.pixelsWide)
        }
        mdcore_set_image_sizes(ctx, answers, answers.count)
    }

    /// 向来源要一张图；回来了补答尺寸（核心对一个地址只问一次尺寸，答案它留着）。
    private func load(_ address: String) {
        guard let source, !loading.contains(address) else { return }
        loading.insert(address)
        let generation = generation
        Task { @MainActor [weak self] in
            let picture = await source(address)
            guard let self, !isClosed, generation == self.generation else { return }
            loading.remove(address)
            if let picture, picture.size.width > 0, picture.size.height > 0 {
                pictures[address] = picture
                giveSizes([(address, Self.pageSize(of: picture), picture.image.width)])
            } else {
                missing.insert(address)
                giveSizes([(address, .zero, 0)])
            }
            onSizes?()
        }
    }

    /// 把一张图缩成核心要的像素（BGRA、预乘），在后台画好再交给核心。
    private func render(_ picture: MarkdownPicture, address: String, pixelWidth: Int, pixelHeight: Int) {
        let key = "\(pixelWidth)x\(pixelHeight)\u{0}\(address)"
        guard !rendering.contains(key) else { return }
        rendering.insert(key)
        let generation = generation
        let image = picture.image
        Task { @MainActor [weak self] in
            let drawn = await Self.pixels(of: image, width: pixelWidth, height: pixelHeight)
            guard let self, !isClosed, generation == self.generation else { return }
            rendering.remove(key)
            guard let drawn else { return }
            Self.withBytes(of: address) { name, length in
                drawn.bytes.withUnsafeBytes { pixels in
                    mdcore_set_image_pixels(ctx, name, length, pixels.baseAddress, pixelWidth, pixelHeight, drawn.bytesPerRow)
                }
            }
            onPixels?()
        }
    }

    /// 一张图缩成 `width` × `height` 的像素：从上往下一行行、每个像素 BGRA、颜色乘过透明度，sRGB（`mdcore_set_image_pixels`）。
    @concurrent
    nonisolated static func pixels(of image: CGImage, width: Int, height: Int) async -> (bytes: [UInt8], bytesPerRow: Int)? {
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        let drew = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: bytesPerRow, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                              | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drew ? (bytes, bytesPerRow) : nil
    }

    /// 按核心上次要的像素尺寸重画一张行内图换上去（Mac 悬停露出、收起箭头）；核心还没要过像素的不动。
    func repaintArt(_ address: String, appearance: MarkdownPlatformAppearance, hovered: Bool) -> Bool {
        guard !isClosed, let art = inlineArt, art.owns(address), let pixels = artPixels[address], artColumnWidth > 0 else {
            return false
        }
        let size = art.size(of: address, maxWidth: artColumnWidth)
        guard let drawn = art.pixels(of: address, size: size, pixelWidth: pixels.width, pixelHeight: pixels.height,
                                     appearance: appearance, hovered: hovered) else { return false }
        Self.withBytes(of: address) { name, length in
            drawn.bytes.withUnsafeBytes { buffer in
                mdcore_set_image_frame(ctx, name, length, buffer.baseAddress, pixels.width, pixels.height, drawn.bytesPerRow)
            }
        }
        return true
    }
}
