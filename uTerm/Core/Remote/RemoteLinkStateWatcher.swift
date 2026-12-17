import Foundation
import SystemConfiguration

/// 本机任意一块网卡的链路通断（插拔网线、雷电线）。
///
/// 不用 `NWPathMonitor`：它只在「能走的路径」变了时才报。雷电口只有自分配地址、不在默认路径上，拔了再插它常常一声不响
/// （2026-12-17 真机：插回后被控端等了 60 秒兜底检查才发现端口回来了，这期间远程桌面一直走 HEVC）。
/// 这里听的是 configd 记的每块网卡的 `Link` 状态，插拔当场就变。沙盒里可用，不用轮询。
/// 放掉对象即停。`onChange` 在 `queue` 上调。
nonisolated final class RemoteLinkStateWatcher: @unchecked Sendable {
    static let linkKeyPattern = "State:/Network/Interface/[^/]+/Link"

    private final class Handler: Sendable {
        let onChange: @Sendable () -> Void
        init(_ onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }
    }

    private let store: SCDynamicStore

    init?(queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) {
        let handler = Handler(onChange)
        var context = SCDynamicStoreContext(
            version: 0, info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: { info in
                _ = Unmanaged<Handler>.fromOpaque(info).retain()
                return info
            },
            release: { Unmanaged<Handler>.fromOpaque($0).release() },
            copyDescription: nil)
        guard let store = SCDynamicStoreCreate(nil, "uTerm.link-state" as CFString, { _, _, info in
            guard let info else { return }
            Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue().onChange()
        }, &context),
            SCDynamicStoreSetNotificationKeys(store, nil, [Self.linkKeyPattern] as CFArray),
            SCDynamicStoreSetDispatchQueue(store, queue) else { return nil }
        self.store = store
    }

    deinit {
        SCDynamicStoreSetDispatchQueue(store, nil)
    }

    /// 此刻有链路状态的网卡（诊断与测试用）。
    var interfaces: [String: Bool] {
        let found = SCDynamicStoreCopyMultiple(store, nil, [Self.linkKeyPattern] as CFArray) as? [String: [String: Any]] ?? [:]
        return Dictionary(uniqueKeysWithValues: found.compactMap { key, value in
            let parts = key.split(separator: "/")
            guard parts.count == 5, let active = value["Active"] as? Bool else { return nil }
            return (String(parts[3]), active)
        })
    }
}
