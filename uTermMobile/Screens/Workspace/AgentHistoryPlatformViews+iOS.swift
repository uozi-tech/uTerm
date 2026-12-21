import UDesignKit
import SwiftUI
import SwiftData
import Observation
import UIKit

struct AgentHistoryWarningNote: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            MIcon(name: "warn", size: 12, color: M.warning, weight: .semibold)
            Text(verbatim: text)
                .font(M.sans(12.5)).foregroundStyle(M.text2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

struct AgentNewMessagesPill: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down").font(.system(size: 12, weight: .semibold))
                Text(AgentHistoryText.newMessages).font(M.sans(13.5, weight: .medium))
            }
            .foregroundStyle(M.accentInk)
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            // 浮层的底色（浅色下是白的），同 Mac。
            .background { Capsule().fill(M.overlay) }
            .overlay { Capsule().strokeBorder(M.border, lineWidth: 1) }
            // 淡而散的投影（2026-12-14 用户嫌原来的 0.18 / 5 太重）。
            .shadow(color: .black.opacity(0.08), radius: 12, y: 3)
            .contentShape(Capsule())
        }
        .buttonStyle(MPressStyle())
    }
}

// MARK: - 共用视图的平台一层（Mac 在 `AgentHistoryPlatformViews+macOS.swift` 里有同名的一份，见 `AgentHistoryListViews`）

/// 空状态。
struct AgentHistoryStateView: View {
    let icon: AgentHistoryStateIcon
    let title: String
    let detail: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        ClaudeHistoryState(icon: name, title: title, message: detail, actionTitle: actionTitle, action: action)
    }

    private var name: String {
        switch icon {
        case .warning: return "warn"
        case .search: return "search"
        case .empty, .conversation: return "clock"
        }
    }
}

/// 读取中（整块）。
struct AgentHistoryProgressView: View {
    let text: String

    var body: some View { ClaudeHistoryProgress(text: text) }
}

/// 横条、加载控件上的次要按钮。
struct AgentHistoryActionButton: View {
    let title: String
    let icon: AgentHistoryActionIcon
    let action: () -> Void

    var body: some View {
        MBtn(title: title, icon: name, kind: .secondary, height: 34, action: action)
            .fixedSize()
    }

    private var name: String {
        switch icon {
        case .up: return "upload"
        case .down, .toLatest: return "download"
        case .retry: return "refresh"
        }
    }
}

extension View {
    /// 可展开那一行的按钮：按下缩一点、轻震。
    func agentHistoryPressStyle() -> some View {
        buttonStyle(MPressStyle())
    }

    /// 列表一行的菜单（`AgentHistoryRowMenuContent`）：iOS 上是长按菜单。
    func agentHistoryRowMenu<Menu: View>(@ViewBuilder _ menu: () -> Menu) -> some View {
        mContextMenu(preview: RoundedRectangle(cornerRadius: MRadius.md, style: .continuous), items: menu)
    }

    /// 横屏时侧边安全区里点不到：滚动内容留在安全区内。
    func agentHistoryScrollChrome() -> some View {
        mKeepsScrollContentInSafeArea()
    }

    /// 贴在会话列表底部的条（账号额度、上下文）。iOS 26 起挂在 `safeAreaBar` 里，列表滚到它下面时系统做柔和的滚动边缘
    /// 效果；以前退回 `safeAreaInset`。条本身是一张卡片（`agentHistoryBottomBarCard`），离底边多远见 `AgentHistoryUsageDock`。
    func agentHistoryBottomBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        modifier(AgentHistoryBottomDock(bar: bar()))
    }

    /// 底部那一条的底：一张玻璃卡片（同右边对话的输入框），左右与列表的行对齐。
    func agentHistoryBottomBarCard() -> some View {
        modifier(AgentHistoryBottomBarCard())
    }
}

// MARK: - 列表底部的额度卡片

/// 列表底部那张卡片离屏幕底边多远。
///
/// 原来贴在安全区上沿、没有自己的底：Duo 上比右边的输入框高出一截，下面还露着一行被虚化的会话，看着像额度压在列表上
///（2026-12-21 用户报）。现在和输入框一个位置——底下只有 Home 指示条时同样压进去（`MobileConsoleView.composerBottomPadding`），
/// 两栏的卡片底边齐平。底下还有标签栏（窄屏 iPhone 上列表露着时）或者键盘时不压，离它们 8pt。
nonisolated enum AgentHistoryUsageDock {
    /// Home 指示条那一截最多这么高（竖屏 34、Duo 展开横屏 38、iPad 20）。安全区比它高，说明底下还有标签栏或者键盘。
    static let homeIndicatorMaxInset: CGFloat = 44

    /// 卡片底边的留白（负的就是压进安全区）。
    static func bottomPadding(safeArea: CGFloat) -> CGFloat {
        safeArea <= homeIndicatorMaxInset ? MobileConsoleView.composerBottomPadding(safeArea: safeArea) : 8
    }
}

extension EnvironmentValues {
    /// 列表底部那张卡片底边的留白（`AgentHistoryUsageDock.bottomPadding`），由挂它的那一层量好安全区传下来。
    @Entry var agentHistoryBottomBarPadding: CGFloat = 8
}

/// 把底部那一条挂到列表上，量列表的底部安全区，交给卡片定位。卡片自己加留白（不在这一层加负的留白）：什么都不显示时
/// 这一条是空的，负留白会让列表底部的让位变成负数。
private struct AgentHistoryBottomDock<Bar: View>: ViewModifier {
    let bar: Bar
    @State private var bottomSafeArea: CGFloat = 0

    func body(content: Content) -> some View {
        let docked = bar.environment(\.agentHistoryBottomBarPadding,
                                     AgentHistoryUsageDock.bottomPadding(safeArea: bottomSafeArea))
        Group {
            if #available(iOS 26.0, *) {
                content
                    .safeAreaBar(edge: .bottom, spacing: 0) { docked }
                    .scrollEdgeEffectStyle(.soft, for: .bottom)
            } else {
                content.safeAreaInset(edge: .bottom, spacing: 0) { docked }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomSafeArea = $0 }
    }
}

/// 卡片：iOS 26 液态玻璃、更早是 `.bar` 材质（`mComposerSurface`，同输入框），圆角同输入框。左右各让 8pt，
/// 里面再留 12pt：额度的第一个图标和列表每一行的图标对齐（列表外边 8 + 行内 12）。
private struct AgentHistoryBottomBarCard: ViewModifier {
    @Environment(\.agentHistoryBottomBarPadding) private var bottomPadding

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: MRadius.concentric(34 / 2, inset: 8), style: .continuous)
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .mComposerSurface(shape)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, bottomPadding)
    }
}

// MARK: - 状态

struct ClaudeHistoryProgress: View {
    let text: String

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text(text).font(M.sans(13.5)).foregroundStyle(M.text3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ClaudeHistoryState: View {
    let icon: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 12) {
            MIcon(name: icon, size: 30, color: M.text4, weight: .light)
                .frame(width: 64, height: 64)
                .background(M.fillFaint)
                .clipShape(Circle())
            Text(title).font(M.sans(16, weight: .semibold)).foregroundStyle(M.text)
            Text(message).font(M.sans(13.5)).foregroundStyle(M.text3)
                .multilineTextAlignment(.center).lineSpacing(2)
                .frame(maxWidth: 320)
            if let actionTitle, let action {
                MBtn(title: actionTitle, icon: "refresh", kind: .tinted, height: 40, action: action)
                    .fixedSize()
                    .padding(.top, 4)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
