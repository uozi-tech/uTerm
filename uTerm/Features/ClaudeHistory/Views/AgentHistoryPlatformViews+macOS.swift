import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit
import UniformTypeIdentifiers

struct AgentNewMessagesPill: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "arrow.down")
                    .font(.system(size: 10.5, weight: .semibold))
                Text(AgentHistoryText.newMessages)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(UD.accent)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            // 浮层的底色（浅色下是白的），不用强调色整块铺：它盖在对话上，只是个提示。
            .background { Capsule().fill(UD.overlay) }
            .overlay { Capsule().strokeBorder(UD.border, lineWidth: 1) }
            .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
            .contentShape(Capsule())
        }
        .buttonStyle(.udPlain)
    }
}

// MARK: - 共用视图的平台一层（iOS 在 `AgentHistoryPlatformViews+iOS.swift` 里有同名的一份，见 `AgentHistoryListViews`）

/// 空状态。
struct AgentHistoryStateView: View {
    let icon: AgentHistoryStateIcon
    let title: String
    let detail: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        RemoteMacStateView(systemImage: symbol, title: title, detail: detail) {
            if let actionTitle, let action { UDButton(title: actionTitle, action: action) }
        }
    }

    private var symbol: String {
        switch icon {
        case .warning: return "exclamationmark.triangle"
        case .search: return "magnifyingglass"
        case .empty: return "tray"
        case .conversation: return "text.bubble"
        }
    }
}

/// 读取中（整块）。
struct AgentHistoryProgressView: View {
    let text: String

    var body: some View { RemoteMacProgressView(text: text) }
}

/// 横条、加载控件上的次要按钮。
struct AgentHistoryActionButton: View {
    let title: String
    let icon: AgentHistoryActionIcon
    let action: () -> Void

    var body: some View {
        UDButton(title: title, style: .secondary, systemImage: symbol, action: action)
    }

    private var symbol: String? {
        switch icon {
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        case .toLatest: return "arrow.down.to.line"
        case .retry: return nil
        }
    }
}

/// 列表、搜索结果里的一句警示（搜索出错）。
struct AgentHistoryWarningNote: View {
    let text: String

    var body: some View {
        SettingsInlineNote(tone: .warning, text: text)
            .padding(.horizontal, 4)
    }
}

extension View {
    /// 行、可展开那一行的按钮：不带按下的效果（悬停、选中的底色由行自己画）。
    func agentHistoryPressStyle() -> some View {
        buttonStyle(.udPlain)
    }

    /// 列表一行的菜单（`AgentHistoryRowMenuContent`）：Mac 上是右键菜单。
    func agentHistoryRowMenu<Menu: View>(@ViewBuilder _ menu: () -> Menu) -> some View {
        contextMenu(menuItems: menu)
    }

    func agentHistoryScrollChrome() -> some View { self }
}
