import AppKit
import SwiftUI
import UDesignKit

/// 远程文件图标的 AppKit 画法，几何与 `RemoteFileIcon` 同一份。
@MainActor
enum FileIconDrawing {
    /// 画在 `rect` 里，坐标系 y 向下。
    static func draw(_ kind: BrowserFileKind, isUp: Bool = false, in rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let g = RemoteFileIconGeometry.cached(size: rect.width)
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.minY)
        defer { context.restoreGState() }

        func fill(_ path: Path, _ color: Color) {
            context.addPath(path.cgPath)
            context.setFillColor(NSColor(color).cgColor)
            context.fillPath()
        }
        func stroke(_ path: Path, _ color: Color, _ style: StrokeStyle) {
            context.addPath(path.cgPath)
            context.setStrokeColor(NSColor(color).cgColor)
            context.setLineWidth(style.lineWidth)
            context.setLineCap(style.lineCap)
            context.setLineJoin(style.lineJoin)
            context.strokePath()
        }

        if case .folder = kind {
            fill(g.folderBack, UD.folder1)
            fill(g.folderFront, UD.folder2)
            if isUp { stroke(g.folderArrow, UD.folderArrow, g.folderArrowStroke) }
            return
        }
        fill(g.docBody, UD.docBg)
        stroke(g.docBody, UD.docLine, g.docStroke)
        fill(g.docFold, UD.docFold)
        stroke(g.docFold, UD.docLine, g.docStroke)
        switch kind {
        case .folder: break
        case .symlink:
            stroke(g.symlinkArc, UD.iconTeal, g.symlinkStroke)
            stroke(g.symlinkHead, UD.iconTeal, g.symlinkStroke)
        case .file(_, let tag?, let color?):
            let box = NSRect(x: g.tagCenter.x - g.tagSize.width / 2, y: g.tagCenter.y - g.tagSize.height / 2, width: g.tagSize.width, height: g.tagSize.height)
            fill(Path(roundedRect: box, cornerRadius: g.tagCorner), color)
            let text = NSAttributedString(string: tag, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: g.tagFontSize, weight: .bold), .foregroundColor: NSColor(Color(hex: 0x0C1320)),
            ])
            let size = text.size()
            text.draw(at: NSPoint(x: box.midX - size.width / 2, y: box.midY - size.height / 2))
        case .file:
            stroke(g.detailLines, UD.docDetail, g.detailStroke)
        }
    }
}

final class FileIconView: NSView {
    var kind: BrowserFileKind { didSet { needsDisplay = true } }

    init(_ kind: BrowserFileKind = .folder, size: CGFloat) {
        self.kind = kind
        super.init(frame: .zero)
        _ = pinned(width: size, height: size)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { FileIconDrawing.draw(kind, in: bounds) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
