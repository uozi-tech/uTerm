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
                        ImageZoomBar(zoom: zoom)
                            .padding(.bottom, 12)
                    }
            case .pending:
                // 解码前不显示错误，避免有效图片出现一帧「无法解码」闪烁。
                Color.clear
            case .failed:
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 28))
                        .foregroundStyle(UD.text3)
                    Text("无法解码图片")
                        .foregroundStyle(UD.text2)
                    Text(buffer.remotePath)
                        .font(.caption)
                        .foregroundStyle(UD.text3)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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

/// 底部浮动的缩放控制胶囊：`−`、当前百分比（点击切 1:1 / 适应窗口）、`+`、以及 `1:1` / 适应按钮。
private struct ImageZoomBar: View {
    let zoom: ImageZoomController

    var body: some View {
        HStack(spacing: 2) {
            stepButton(systemImage: "minus",
                       enabled: zoom.canZoomOut,
                       help: String(localized: "缩小", comment: "图片预览：缩小画面"),
                       action: zoom.zoomOut)

            percentButton

            stepButton(systemImage: "plus",
                       enabled: zoom.canZoomIn,
                       help: String(localized: "放大", comment: "图片预览：放大画面"),
                       action: zoom.zoomIn)

            if !zoom.isAtFit || zoom.fitDiffersFromActual {
                Rectangle()
                    .fill(UD.border)
                    .frame(width: 1, height: 14)
                    .padding(.horizontal, 2)
                modeToggleButton
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(Capsule().fill(UD.overlay))
        .overlay { Capsule().strokeBorder(UD.border) }
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .pointerStyle(.default)
    }

    private var percentButton: some View {
        let canToggle = !zoom.isActualSize || zoom.fitDiffersFromActual
        let helpText: String = if zoom.isActualSize {
            zoom.fitDiffersFromActual ? String(localized: "点击适应窗口") : String(localized: "原始尺寸")
        } else {
            String(localized: "点击查看原始尺寸")
        }
        return Button(action: zoom.toggleActualSizeOrFit) {
            Text(verbatim: "\(zoom.percent)%")
                .font(UD.mono(11))
                .monospacedDigit()
                .frame(minWidth: 44, minHeight: 22)
                .padding(.horizontal, 3)
                .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .iconButtonHover(cornerRadius: 11)
        .disabled(!canToggle)
        .help(helpText)
        .accessibilityLabel(Text(verbatim: "\(zoom.percent)%"))
        .accessibilityHint(Text(helpText))
    }

    @ViewBuilder
    private var modeToggleButton: some View {
        if zoom.isAtFit {
            Button(action: zoom.zoomToActualSize) {
                Text(verbatim: "1:1")
                    .font(UD.mono(10.5).weight(.semibold))
                    .frame(minWidth: 26, minHeight: 22)
                    .padding(.horizontal, 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)
            .iconButtonHover(cornerRadius: 11)
            .help(String(localized: "点击查看原始尺寸"))
            .accessibilityLabel(Text("原始尺寸"))
        } else {
            Button(action: zoom.zoomToFit) {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 10.5, weight: .medium))
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)
            .iconButtonHover(cornerRadius: 11)
            .help(String(localized: "点击适应窗口"))
            .accessibilityLabel(Text("适应窗口"))
        }
    }

    private func stepButton(systemImage: String, enabled: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .iconButtonHover(cornerRadius: 11)
        .opacity(enabled ? 1 : 0.35)
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(Text(help))
    }
}
