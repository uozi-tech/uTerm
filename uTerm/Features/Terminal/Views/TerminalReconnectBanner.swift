import SwiftUI
import UDesignKit

/// 自己重连的终端（Provider 的目标）断了之后那条提示：正在重新连接（带上上一次没连上的原因），或停下来等用户处理
/// （带「重试」）。浮在终端右上角，同真彩提示，不占窗格高度：高度一变就是一次重排。
struct TerminalReconnectBanner: View {
    let status: TerminalReconnectStatus

    var body: some View {
        if let attention = status.attention {
            banner {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(UD.caution)
                Text(attention).foregroundStyle(UD.text)
                Button("重试") { status.retry() }.foregroundStyle(UD.accentInk)
            }
        } else if status.isReconnecting {
            banner {
                ProgressView().controlSize(.mini)
                VStack(alignment: .leading, spacing: 2) {
                    Text("连接已断开，正在重新连接…").foregroundStyle(UD.text)
                    if let failure = status.failure {
                        Text(failure).font(.system(size: 11)).foregroundStyle(UD.text3)
                    }
                }
            }
        }
    }

    private func banner(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 8, content: content)
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .buttonStyle(.udPlain)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(UD.overlay, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .udShadow(.sm)
            .padding(.top, 6)
            .padding(.trailing, 14)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityElement(children: .combine)
    }
}
