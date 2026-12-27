import UDesignKit
import SwiftUI
import AppKit

/// 图片预览：默认适应格子，支持双指捏合、⌘+滚轮、双击切换、放大拖移及底部浮动缩放条。
struct ImageBody: View {
    let buffer: FileBuffer
    @State private var zoom = ImageZoomController()
    /// 解码一次后缓存，避免每次 body 重算都重新 `NSImage(data:)`（大图开销可观）。
    @State private var phase: DecodePhase = .pending

    var body: some View {
        Group {
            switch phase {
            case .decoded(let img):
                ImageZoomCanvas(image: img, bufferID: buffer.id, controller: zoom)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("图片预览"))
                    .accessibilityValue(zoom.isAtFit ? Text("适应窗口") : Text(verbatim: "\(zoom.percent)%"))
                    .overlay(alignment: .bottom) {
                        AppKitInlineHost { ImageZoomBar(zoom: zoom) }
                    }
            case .pending:
                // 解码前不显示错误，避免有效图片出现一帧「无法解码」闪烁。
                Color.clear
            case .failed:
                AppKitHost {
                    let path = UDLabel(buffer.remotePath, style: .metric, color: UDNSColor.text3, yieldsWidth: true)
                    path.alignment = .center
                    return PreviewMessage([UDSymbolView("exclamationmark.triangle", size: 28, color: UDNSColor.text3),
                                           UDLabel(String(localized: "无法解码图片"), color: UDNSColor.text2), path], spacing: 8)
                }
            }
        }
        .background(Color(nsColor: EditorTheme.background))
        // 仅在 buffer 或其图片数据变化时解码一次，而非每次渲染。用
        // (id, 字节数, 数据版本) 作为轻量标识，避免对大 Data 做整段相等比较。
        // dataVersion 在 imageData 每次重新赋值时单调递增，覆盖「字节数相同但内容
        // 不同」的重载场景——否则 (id, byteCount) 不变会让旧图残留在屏幕上。
        .task(id: DecodeKey(id: buffer.id, byteCount: buffer.imageData?.count, dataVersion: buffer.dataVersion)) {
            if let data = buffer.imageData, RemoteImageGuard.admits(data), let img = NSImage(data: data) {
                phase = .decoded(img)
            } else {
                phase = .failed
            }
        }
    }

    private enum DecodePhase {
        case pending
        case decoded(NSImage)
        case failed
    }

    /// 解码缓存的失效键：buffer 切换或图片数据出现/变更时触发重新解码。
    private struct DecodeKey: Equatable {
        let id: UUID
        let byteCount: Int?
        let dataVersion: Int
    }
}

/// 底部浮动的缩放条：缩小、百分比（点一下在原始尺寸和适应窗口之间切）、放大，和直达另一种的按钮。
final class ImageZoomBar: SettingsSectionView {
    init(zoom: ImageZoomController) {
        super.init()
        func button(_ symbol: String, _ help: String, _ run: @escaping () -> Void) -> UDIconButtonView {
            let button = UDIconButtonView(systemImage: symbol, side: 24, accessibilityName: help, onPress: run)
            button.toolTip = help
            return button
        }
        let smaller = button("minus", String(localized: "缩小", comment: "图片预览：缩小画面")) { zoom.zoomOut() }
        let larger = button("plus", String(localized: "放大", comment: "图片预览：放大画面")) { zoom.zoomIn() }
        let percent = TextChip(minWidth: 50) { zoom.toggleActualSizeOrFit() }
        let actual = TextChip(minWidth: 32) { zoom.zoomToActualSize() }
        actual.show("1:1", help: String(localized: "点击查看原始尺寸"), name: String(localized: "原始尺寸"))
        let fit = button("arrow.down.right.and.arrow.up.left", String(localized: "适应窗口")) { zoom.zoomToFit() }
        fit.toolTip = String(localized: "点击适应窗口")
        let line = FillView.hairline(vertical: true).pinned(height: 14)
        observe {
            smaller.isEnabled = zoom.canZoomOut
            larger.isEnabled = zoom.canZoomIn
            let differs = zoom.fitDiffersFromActual
            percent.show("\(zoom.percent)%", help: !zoom.isActualSize ? String(localized: "点击查看原始尺寸") : differs ? String(localized: "点击适应窗口") : String(localized: "原始尺寸"),
                         name: "\(zoom.percent)%")
            percent.isEnabled = !zoom.isActualSize || differs
            line.isHidden = zoom.isAtFit && !differs
            actual.isHidden = !zoom.isAtFit || !differs
            fit.isHidden = zoom.isAtFit
        }
        // 四周留出阴影的位置，不然会被裁掉。
        fill(with: FloatingCard(UDDialogStack.row([smaller, percent, larger, line, actual, fit], spacing: 2), radius: 15,
                                insets: NSEdgeInsets(top: 3, left: 5, bottom: 3, right: 5)), insets: NSEdgeInsets(top: 12, left: 16, bottom: 16, right: 16))
    }

    private final class TextChip: HoverRow {
        private let label = UDLabel(style: .metric, color: UDNSColor.text2, lines: 1)

        init(minWidth: CGFloat, onPress: @escaping () -> Void) {
            super.init("", onPress: onPress)
            radius = 11
            label.alignment = .center
            label.setAccessibilityElement(false)
            fill(with: label, insets: NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4))
            widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth).isActive = true
            setContentHuggingPriority(.required, for: .horizontal)
        }

        func show(_ text: String, help: String, name: String) {
            label.text = text
            toolTip = help
            setAccessibilityLabel(name)
            setAccessibilityHelp(help)
        }
    }
}
