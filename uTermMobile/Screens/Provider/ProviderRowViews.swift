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

/// 打开查看器时向 Provider 要的画面参数。
enum ProviderViewerOptions {
    static func current() -> ProviderStreamOptions {
        var options = ProviderStreamOptions()
        options.box = screenPixels()
        // 蜂窝网络、个人热点这类按流量计费的路上降帧率、限码率，免得看一会儿就用掉大把流量。
        if ProviderNetworkPath.shared.isExpensive {
            options.maxFps = 30
            options.bitrateBps = 2_500_000
        } else {
            options.maxFps = 60
        }
        return options
    }

    private static func screenPixels() -> ProviderPixelSize? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let screen = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen else {
            return nil
        }
        let width = Int((screen.bounds.width * screen.scale).rounded())
        let height = Int((screen.bounds.height * screen.scale).rounded())
        guard width > 0, height > 0 else { return nil }
        return ProviderPixelSize(width: width, height: height)
    }
}

/// 当前网络路径是不是按流量计费的。`NWPathMonitor` 要等第一次回调才有结果，所以常驻一个，
/// 主机页的 Provider 分组一出现就让它开始监听，点开目标时已经有答案。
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
