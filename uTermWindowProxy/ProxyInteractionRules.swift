import Foundation

/// 独立代理窗口交互里的纯规则（代理进程与单测共用，不碰 AppKit）。
nonisolated enum ProxyInteractionRules {
    enum WindowDrag: Equatable, Sendable {
        /// 交给系统拖（`performDrag`）：拖到屏幕边缘的系统分屏、拖到别的桌面都照常。
        case system
        /// 自己逐事件挪窗口，越过接缝时把原窗在源 Mac 上实时露出来。
        case seam
    }

    /// 只有从那台 Mac 借来的窗口要拖回去归还，才值得放弃系统的分屏和换桌面；自己打开的远程窗口一律交给系统。
    static func windowDrag(isBorrowed: Bool, hasSeam: Bool) -> WindowDrag {
        isBorrowed && hasSeam ? .seam : .system
    }

    /// 按住不放的重复按键要不要跳过输入法、直接按原键发：第一下就是按原键发的、此刻也没在组字。
    /// 重复按键交给系统文字输入的话，长按会被「重音菜单」接管，一下都发不出去。
    static func forwardsRepeatDirectly(isARepeat: Bool, hasMarkedText: Bool, sentRawOnPress: Bool) -> Bool {
        isARepeat && !hasMarkedText && sentRawOnPress
    }

    /// 关掉本进程的长按重音菜单（只在注册域里，不落盘、不影响别的 App）：按文字发的字符（德语 ö、法语 é）
    /// 走不了上面那条，靠它才能连发。系统的文字输入每个进程只读一次，要在建 `NSApplication` 之前登记。
    /// 用户在全局设置里明写了 `ApplePressAndHoldEnabled = true` 时系统以那个为准。
    static func disablePressAndHold(in defaults: UserDefaults = .standard) {
        defaults.register(defaults: ["ApplePressAndHoldEnabled": false])
    }

    /// 归还拖拽的序号：跨次拖拽、跨代理进程都只增不减。源 Mac 按窗口记着见过的最大序号，从 0 重来的话
    /// 第二次拖拽的前几百条都会被当成过期的丢掉。
    struct ReturnDragSequence: Sendable {
        private(set) var last: UInt64 = 0

        /// `now`：开机以来的纳秒数。代理进程关了再开也比上一个进程发过的大。
        mutating func next(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> UInt64 {
            last = max(last &+ 1, now)
            return last
        }
    }
}
