import AppKit
import UDesignKit

/// 预览区最底下一条：代码写语言和编码，图片写尺寸，没有打开文件时写最近文件数。
final class PreviewStatusBar: SettingsSectionView {
    static let height: CGFloat = 24

    init(model: FilePreviewModel) {
        super.init()
        func label() -> UDLabel { UDLabel(style: .metric, color: UDNSColor.text3, lines: 1) }
        let kind = label(), encoding = label(), size = label(), recents = label(), unsaved = UDLabel(String(localized: "未保存"), style: .label, color: UDNSColor.text2, lines: 1)
        encoding.text = "UTF-8  LF"
        let dirty = UDDialogStack.row([UDStatusDotView(color: UDNSColor.warning, diameter: 6), unsaved], spacing: 4)
        let row = NSView()
        row.fill(with: UDDialogStack.row([kind, encoding, dirty, size, UDDialogStack.spacer(), recents], spacing: 14), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
        // 上面一条线和正文分开：编辑器和卡片同底，不画的话正文直接流进这一条。
        fill(with: UDDialogStack.group([FillView.hairline(), row], spacing: 0))
        observe {
            let buffer = model.activeBuffer
            var isCode = false
            switch buffer?.kind {
            case .code(let language):
                isCode = true
                kind.text = language.isEmpty ? "text" : language
            case .markdown: kind.text = "markdown"
            case .image: kind.text = "image"
            case .plainText: kind.text = "text"
            case nil: kind.text = String(localized: "就绪")
            }
            encoding.isHidden = !isCode
            dirty.isHidden = buffer?.isDirty != true
            let pixels = buffer?.imageSize ?? .zero
            size.isHidden = pixels == .zero
            size.text = "\(Int(pixels.width))×\(Int(pixels.height))"
            recents.isHidden = buffer != nil
            recents.text = String(localized: "\(model.recents.count) 个最近文件")
        }
    }
}
