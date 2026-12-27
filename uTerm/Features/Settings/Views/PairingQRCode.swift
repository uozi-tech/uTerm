import AppKit
import CoreImage.CIFilterBuiltins
import UDesignKit

/// 扫码配对 / 中继配置的二维码图。
enum PairingQRCode {
    /// 按文字缓存：设置页里别的状态一变就重建，不用每次重新生成一张。
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 8
        return cache
    }()

    fileprivate static func image(for text: String) -> NSImage? {
        if let hit = cache.object(forKey: text as NSString) { return hit }
        guard let image = render(text) else { return nil }
        cache.setObject(image, forKey: text as NSString)
        return image
    }

    private static func render(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

/// 二维码，可带一行说明：深色模块落在白底上（扫码要求），四周留出静区。
final class PairingQRCodeView: NSView {
    init(text: String, caption: String? = nil) {
        super.init(frame: .zero)
        let code = CodeView(PairingQRCode.image(for: text))
        let stack = NSStackView(views: [code])
        stack.orientation = .vertical
        stack.spacing = 10
        if let caption {
            let label = UDLabel(caption, style: .note, color: UDNSColor.text3, yieldsWidth: true)
            label.alignment = .center
            stack.addArrangedSubview(label)
        }
        fill(with: stack, insets: NSEdgeInsets(top: 16, left: UDSettingsMetrics.rowInset, bottom: 16, right: UDSettingsMetrics.rowInset))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 白底、四周 14pt 静区；放大时不插值，模块边缘才是齐的。
    private final class CodeView: NSView {
        private let image: NSImage?

        init(_ image: NSImage?) {
            self.image = image
            super.init(frame: .zero)
            _ = pinned(width: 224, height: 224)
            setAccessibilityElement(true)
            setAccessibilityRole(.image)
            setAccessibilityLabel(String(localized: "扫码配对的二维码"))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.white.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
            NSGraphicsContext.current?.imageInterpolation = .none
            image?.draw(in: bounds.insetBy(dx: 14, dy: 14))
        }
    }
}
