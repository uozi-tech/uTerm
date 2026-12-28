import Network
import SwiftUI
import UIKit

/// Provider 列表里的一行。样式同 `MInsetRow`，但图标直接取 SF Symbol 名（`MGlyph` 里没有 `desktopcomputer` 这类），
/// 副标题可以有两行（主机名一行、状态一行）。
struct ProviderRow<Trailing: View>: View {
    var symbol: String
    var title: String
    var lines: [String] = []
    var dimmed = false
    var last = false
    @ViewBuilder var trailing: Trailing

    @Environment(\.mAccent) private var accent
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let color = dimmed ? M.text3 : accent
        let wraps = dynamicTypeSize.isAccessibilitySize
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(color)
                .frame(width: 30, height: 30)
                .background(color.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: MRadius.inner(of: MRadius.list, inset: 10)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(M.sans(15, weight: .medium))
                    .foregroundStyle(dimmed ? M.text3 : M.text)
                    .lineLimit(wraps ? nil : 1)
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(M.sans(12))
                        .foregroundStyle(M.text3)
                        .lineLimit(wraps ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .frame(minHeight: 50)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            if !last { MRowDivider(inset: 56) }
        }
    }
}

extension ProviderRow where Trailing == EmptyView {
    init(symbol: String, title: String, lines: [String] = [], dimmed: Bool = false, last: Bool = false) {
        self.init(symbol: symbol, title: title, lines: lines, dimmed: dimmed, last: last) { EmptyView() }
    }
}

/// 打开目标时向 Provider 要多大、多快的画面。
enum ProviderViewerStream {
    /// 本机屏幕的原生像素（长边、短边）与最高刷新率：Provider 按它缩放、不放大，横竖转屏都够用。
    static func screenLimits() -> (long: Int, short: Int, fps: Int) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let screen = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen
        let pixels = screen?.nativeBounds.size ?? CGSize(width: 1080, height: 1920)
        let long = Int(max(pixels.width, pixels.height).rounded())
        let short = Int(min(pixels.width, pixels.height).rounded())
        return (long, short, screen?.maximumFramesPerSecond ?? 60)
    }

    /// 打开 Provider 桌面目标时的画布像素、`pointScale` 与文字缩放档位：与原生 `RemoteDesktopScreen` 一致，
    /// 避免漏传 `pointScale` 退回 1920×1080 老下限导致手机上字号偏小。
    @MainActor
    static func desktopRequest() -> (width: Int, height: Int, pointScale: Double, displayTextScale: Double, fps: Int) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = activeScene?.keyWindow ?? scenes.compactMap(\.keyWindow).first
        let screen = window?.screen ?? activeScene?.screen
        let displayScale = screen?.scale ?? 2
        let fps = max(screen?.maximumFramesPerSecond ?? 60,
                      scenes.map(\.screen.maximumFramesPerSecond).max() ?? 60)
        let pointScale = RemoteDesktopRequestSize.pointScale(displayScale: displayScale)
        let textScale = RemoteDesktopTextScale.stored()
        if let window, let remembered = RemoteDesktopRequestSizeMemory.load(screen: window.bounds.size, scale: displayScale) {
            return (remembered.width, remembered.height, pointScale, textScale, fps)
        }
        if let window, window.bounds.width > 0, window.bounds.height > 0 {
            let fitted = RemoteDesktopRequestSize.fitting(screen: window.bounds.size, scale: displayScale,
                                                          barHeight: 52, topInset: 16)
            return (fitted.width, fitted.height, pointScale, textScale, fps)
        }
        let limits = screenLimits()
        return (limits.long, limits.short, pointScale, textScale, fps)
    }

    /// 蜂窝网络、个人热点这类按流量计费的路上降帧率、限码率，免得看一会儿就用掉大把流量。
    nonisolated static func adjusted(_ options: ProviderStreamOptions, expensive: Bool) -> ProviderStreamOptions {
        guard expensive else { return options }
        var options = options
        options.maxFps = min(options.maxFps, expensiveMaxFps)
        options.bitrateBps = options.bitrateBps == 0 ? expensiveBitrate : min(options.bitrateBps, expensiveBitrate)
        return options
    }

    nonisolated static let expensiveMaxFps = 30
    nonisolated static let expensiveBitrate = 2_500_000
}

/// 当前网络路径是不是按流量计费的。`NWPathMonitor` 要等第一次回调才有结果，所以常驻一个，
/// 首页一出现（添加过 Provider 时）就让它开始监听，点开目标时已经有答案。
nonisolated final class ProviderNetworkPath: @unchecked Sendable {
    static let shared = ProviderNetworkPath()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var expensive = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.withLock { self.expensive = path.isExpensive }
        }
        monitor.start(queue: DispatchQueue(label: "com.uozi.uTerm.provider.network-path"))
    }

    var isExpensive: Bool { lock.withLock { expensive } }
}
