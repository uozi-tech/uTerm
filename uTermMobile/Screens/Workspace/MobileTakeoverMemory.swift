import SwiftUI

/// 记住接管着哪些 Mac（设备 ID），重新打开 App 之后还知道。接管时记上，用户手动断开（`MobileWorkspace.stopFollowing`）时
/// 拿掉；Mac 掉线、App 被系统结束都不算断开。只存本机，不同步。
@MainActor
struct MobileTakeoverMemory {
    let defaults: UserDefaults

    func contains(_ mac: UUID) -> Bool { stored.contains(mac.uuidString) }

    func remember(_ mac: UUID) {
        guard !contains(mac) else { return }
        defaults.set(stored + [mac.uuidString], forKey: DefaultsKey.mobileTakenOverMacs)
    }

    func forget(_ mac: UUID) {
        guard contains(mac) else { return }
        defaults.set(stored.filter { $0 != mac.uuidString }, forKey: DefaultsKey.mobileTakenOverMacs)
    }

    private var stored: [String] { defaults.stringArray(forKey: DefaultsKey.mobileTakenOverMacs) ?? [] }
}

/// 重新打开 App 后，Code 页打开一台上次接管着的 Mac：连上、收到它的终端列表就恢复接管，它的 Code 里跑着的会话直接是
/// 活终端，不用逐个点「继续」。不恢复的话 Code 页只读得到记录。
///
/// 只在 Code 页露着这台 Mac 时恢复：接管会把 Mac 上的终端改成手机的尺寸，没在看的不动。没订阅时也不替用户接管（同
/// `MobileStore.takeOver`）。
struct CodeTakeoverRestore: ViewModifier {
    let pageVisible: Bool
    @Environment(MobileStore.self) private var store
    @Environment(MobileWorkspace.self) private var workspace

    func body(content: Content) -> some View {
        content.onChange(of: client.map(ObjectIdentifier.init), initial: true) { _, _ in
            if let client { workspace.resumeTakeover(of: client) }
        }
    }

    private var client: RemoteMacClient? {
        guard pageVisible, store.subscription?.isEntitled ?? true, let client = workspace.activeCode?.remoteMac,
              client.listedSessionIDs != nil, workspace.canResumeTakeover(of: client) else { return nil }
        return client
    }
}
