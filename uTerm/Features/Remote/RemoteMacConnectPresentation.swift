import Foundation

/// 连一台 Mac 时界面上的文字：配对码、邀请摘要、连接进度（两端共用，各端只管排版）。

extension RemotePairingInvitation {
    /// 收到邀请时的确认文字：配上之后能做什么、经不经中继、提醒只接受信任的人发来的。
    nonisolated var summary: String {
        #if os(macOS)
        guard let relay else {
            return String(localized: "配对后，这台 Mac 可以控制「\(macName)」。这张邀请没带中继，只能在同一局域网里连接。只接受你信任的人发来的邀请。")
        }
        return String(localized: "配对后，这台 Mac 可以控制「\(macName)」，并经它的中继「\(relay.name)」在外网连接。只接受你信任的人发来的邀请。")
        #else
        guard let relay else {
            return String(localized: "配对后，这台手机可以控制「\(macName)」。这张邀请没带中继，只能在同一局域网里连接。只接受你信任的人发来的邀请。")
        }
        return String(localized: "配对后，这台手机可以控制「\(macName)」，并经它的中继「\(relay.name)」在外网连接。只接受你信任的人发来的邀请。")
        #endif
    }
}

/// 还没连上时的一行进度：标题，加一行可选的细节（连到哪一步、上次失败的原因）。
nonisolated struct RemoteConnectProgress: Equatable, Sendable {
    var title: String
    var detail: String?
}

extension RemoteMacClient {
    /// 连接中、或失败后正在自动重试时的进度；连上了、等配对确认、失败停下了都是 nil（各有各的页面）。
    var connectProgress: RemoteConnectProgress? {
        switch state {
        case .idle, .connecting:
            return RemoteConnectProgress(title: String(localized: "正在连接 \(macName)…"), detail: connectStage?.progress)
        case .failed(let message) where isAutoRetrying:
            return RemoteConnectProgress(title: String(localized: "没连上 \(macName)，正在重试…"), detail: message)
        default:
            return nil
        }
    }
}

extension RemoteMacClient {
    /// 连上了，但不是经用户填的自定义地址：说明那条路为什么没走通、现在走的是哪条。没有这回事时为 nil。
    var routeNote: String? {
        guard state == .connected, let failure = customAddressFailure, let path, path != .customAddress else { return nil }
        return RemoteMacRouteCopy.fellBack(from: failure, to: path.label)
    }
}

nonisolated enum RemoteMacRouteCopy {
    static func fellBack(from failure: String, to pathLabel: String) -> String {
        String(localized: "自定义地址不可用（\(failure)），已改用\(pathLabel)")
    }
}

/// 点一台不在线的 Mac 时那一页上的文字：为什么连不上、先查什么。两端共用。
nonisolated enum RemoteMacOfflineCopy {
    static let title = String(localized: "Mac 当前离线")

    /// 一句原因：局域网里没看到它；配了中继的再说中继上也没有。
    static func reason(hasRelay: Bool) -> String {
        hasRelay
            ? String(localized: "局域网和中继上都未找到这台 Mac")
            : String(localized: "局域网中未找到这台 Mac，且未配置中继")
    }

    /// 先查什么。配了中继时多一句公网接入（Mac 没开它就不会出现在中继上）。
    static func checklist(hasRelay: Bool) -> String {
        hasRelay
            ? String(localized: "确认 Mac 已唤醒、uTerm 已开启远程控制；跨网络连接还需开启公网接入。")
            : String(localized: "确认 Mac 已唤醒、uTerm 已开启远程控制，并与此设备在同一局域网。")
    }
}
