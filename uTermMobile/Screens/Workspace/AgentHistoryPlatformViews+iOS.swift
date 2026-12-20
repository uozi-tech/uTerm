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
            .foregroundStyle(M.accent)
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
