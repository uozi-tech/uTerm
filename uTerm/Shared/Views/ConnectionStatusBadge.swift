import UDesignKit
import SwiftUI

/// 连接状态的语义色调。视图层把它映射为具体颜色。
nonisolated enum StatusTint: Equatable, Sendable {
    case neutral, warning, success, caution, error

    var color: Color {
        switch self {
        case .neutral: return UD.text3
        case .warning: return UD.warning
        case .success: return UD.success
        // Fix #9: caution（已断开）原本和 warning（连接中）同为黄，肉眼无法区分；
        // 现走独立的橙色 token。
        case .caution: return UD.caution
        case .error:   return UD.danger
        }
    }
}

/// 把一个 `TerminalSession.ConnectionState` 映射为状态栏 / 工具栏要显示的
/// 文案与色调。纯映射，便于单测。
nonisolated struct ConnectionStatusDisplay: Equatable, Sendable {
    let tint: StatusTint
    let label: String

    init(state: TerminalSession.ConnectionState) {
        switch state {
        case .idle:
            tint = .neutral; label = String(localized: "未连接")
        case .connecting:
            tint = .warning; label = String(localized: "连接中")
        case .connected:
            tint = .success; label = String(localized: "已连接")
        case .disconnected:
            tint = .caution; label = String(localized: "已断开")
        case .failed:
            tint = .error; label = String(localized: "连接失败")
        }
    }
}
