import CoreGraphics
import CoreMedia
import Foundation

// 远程桌面（P2）的消息体。两端共用。
//
// 控制类（开流请求 / 开流结果）低频，用 JSON；每秒几十上百条的（视频帧、确认、输入、光标）
// 一律定长大端二进制，不经 JSON。坐标一律是**显示器归一化坐标**（左上角原点，0…1），
// 与采集分辨率、手机缩放都无关：Mac 按显示器当前的点尺寸换算成全局坐标。

nonisolated enum RemoteVideoCodec: String, Codable, Sendable, CaseIterable {
    case hevc
    case h264

    /// 帧头里的 1 字节编号。
    var wireValue: UInt8 {
        switch self {
        case .hevc: return 1
        case .h264: return 2
        }
    }

    init?(wireValue: UInt8) {
        switch wireValue {
        case 1: self = .hevc
        case 2: self = .h264
        default: return nil
        }
    }

    var codecType: CMVideoCodecType {
        switch self {
        case .hevc: return kCMVideoCodecType_HEVC
        case .h264: return kCMVideoCodecType_H264
        }
    }
}

/// 手机 → Mac：开始看桌面（通道 0）。
nonisolated struct RemoteDesktopStartRequest: Codable, Equatable, Sendable {
    var requestID: UUID
    /// 手机希望的最大视频尺寸（像素，横向 × 纵向，与方向无关：Mac 按显示器的横竖去套）。
    var maxWidth: Int
    var maxHeight: Int
    var codec: RemoteVideoCodec
    /// nil = 主显示器。要看别的显示器时填 `RemoteDesktopInfo.displays` 里的 id。
    var displayID: UInt32? = nil
    /// 手机能另开一个解码器解旁路精修帧（`RemoteDesktopFrame.Flags.sidecar`）。HEVC 时 Mac 据此改用
    /// 10-bit 主流 + 旁路精修；nil / false（老手机）时照旧 8-bit + 主流里精修。老 Mac 不认这个键，照旧发。
    var sidecarRefine: Bool? = nil
    /// 手机能从数据报通道收视频。路径是公网直连时 Mac 才会用；老 Mac 不认这个键，照旧走可靠通道。
    var videoDatagrams: Bool? = nil
    /// 手机要画面往返读数（`desktopLatency`），显示在调试信息里。老 Mac 不认这个键，什么都不发。
    var latencyStats: Bool? = nil
    /// 要光标形状（`desktopCursorImage`）：Mac 主控端拿它当本机光标。老 Mac 不认这个键，什么都不发。
    var cursorImages: Bool? = nil
    /// 看的设备每个点几个像素（Duo / iPad / 视网膜 Mac 是 2，iPhone 是 3，普通外接屏是 1）。无显示器的 Mac
    /// 拿它把 `maxWidth` / `maxHeight` 换成点数，定虚拟屏多大（`RemoteHeadlessDisplay.virtualSize`）。
    /// 老 Mac 不认这个键；老的主控端不发，被控端按 2 算、下限照旧。
    var pointScale: Double? = nil
    /// 只看这一个窗口（`RemoteDesktopWindowList` 里的 id）。nil = 整块显示器。只发给声明了 `desktop-windows`
    /// 的 Mac：老 Mac 不认这个键，会照旧给整块显示器。
    var windowID: UInt32? = nil
    /// 只看一个窗口时，先把那个窗口调成这么大（点）再开流：一般是看的设备上画布的点尺寸，窗口里的内容按它重排，
    /// 字和在 Mac 上一样大。要「辅助功能」授权，没有就不调；App 有最小窗口尺寸时得到的可能更大。流结束后 Mac 把
    /// 窗口还原。nil = 不动窗口。
    var windowFit: RemoteDesktopFit? = nil
    /// 只看一个窗口时，看着的这段时间把它保持在最前：它的 App 不是当前 App 了就重新提上来。被别的窗口盖住、
    /// 或者 App 退到后台时 macOS 不让它重绘，动画就停在最后一帧。要「辅助功能」授权。会和坐在 Mac 前的人抢窗口，
    /// 所以由看的人决定开不开。只发给声明了 `desktop-window-front` 的 Mac；老 Mac 不认这个键，什么都不做。
    var windowKeepFront: Bool? = nil
    /// 只看一个窗口时，鼠标键盘直接投给那个窗口所在的进程：Mac 上的指针不动、前台 App 不变，窗口被盖住也点得到，
    /// 坐在 Mac 前的人可以同时用自己的键鼠。个别 App 不吃这样投来的事件，所以由看的人决定开不开。
    /// 只发给声明了 `desktop-window-input` 的 Mac；老 Mac 不认这个键，照旧走全局输入通道。
    var windowIndependentInput: Bool? = nil
    /// 主控端支持硬解 HEVC 4:4:4（Main 4:4:4 / Main 4:4:4 10）：Mac 据此改用全色度 `'xf44'` / `'444f'` 低延迟编码，
    /// 解决红蓝彩字边缘半像素发糊。老 Mac 不认这个键，照旧发 4:2:0；不支持硬解的设备不填，退回 4:2:0。
    var chroma444: Bool? = nil
    /// 主控端屏幕支持的最高帧率（ProMotion 设备报 120，普通屏报 60）。Mac 按硬件编码像素吞吐上限与分辨率协商实际满帧率。
    /// 老 Mac 不认这个键，照旧按 60 fps 采集。
    var maxFrameRate: Int? = nil
    /// 旁观：只看画面（程序在操作那台 Mac 时，主控 Mac 前的人在一旁看）。Mac 不建注入器、不回传剪贴板、不让开帘幕
    /// 与远程解锁，指示条写「正在观看」，回复里 `watchOnly` 照回。老 Mac 不认这个键：照常开流（指示条写「正在查看」），
    /// 主控端自己不发任何输入。
    var watchOnly: Bool? = nil
    /// 旁观时别的设备正看着这台 Mac：true = 照样开（把它挤掉）；nil / false = Mac 回 `occupied`，让人决定。
    /// 只在 `watchOnly` 时有意义。
    var displaceViewer: Bool? = nil
    /// 请求被控 Mac 按需建一块独立 2× HiDPI 虚拟扩展屏（匹配 `maxWidth`/`maxHeight`/`pointScale`/`maxFrameRate`），
    /// 不干扰物理显示器，流结束自动销毁。仅发给声明了 `desktop-virtual-display` 的 Mac；老 Mac 忽略。
    var virtualDisplay: Bool? = nil
    /// 只看一个窗口时，伸出窗口外的菜单、面板单独发（`desktopPopupOverlay`），主画面不为它们缩小。老 Mac 不认这个键：
    /// 照旧把整幅画面缩小来容纳它们。
    var popupOverlay: Bool? = nil
    /// 只看一个窗口时全程固定使用 `desktopIndependentWindow` 独立窗口采集（跨屏拖拽 / 屏外角落停泊窗口专用）：
    /// 避免 `sourceRect` 按物理屏裁切产生黑块，并消除跨缝拖拽时频繁 `updateContentFilter` 导致的 30–200 ms 卡顿。
    var preferFollowWindowCapture: Bool? = nil
    /// 外部 Provider 会话：主控端已在握手完成瞬间并发发起外部免密解锁，请被控端在启动 `ScreenCaptureKit` 抓首帧前
    /// 先等待锁屏退场（上限约 2.5 秒），避免把锁屏画面采进首帧造成登录界面一闪而过。
    var awaitExternalUnlock: Bool? = nil
    /// 主控端期望的无头虚拟屏 / 虚拟扩展屏原生 HiDPI 界面文字放大倍率（1.25 / 1.5；nil 或 1.0 表示标准 100%）。
    var displayTextScale: Double? = nil

    /// 画面最大一边（像素）、最高帧率。
    static let maxSide = 16_384
    static let frameRates = 1...240

    /// 对端报来的尺寸和帧率夹在合理范围里：`Int.max` 换成浮点再转回来就超出整数范围，会让进程当场退出。
    func sanitized() -> RemoteDesktopStartRequest {
        var next = self
        next.maxWidth = min(max(maxWidth, 0), Self.maxSide)
        next.maxHeight = min(max(maxHeight, 0), Self.maxSide)
        next.maxFrameRate = maxFrameRate.map { min(max($0, Self.frameRates.lowerBound), Self.frameRates.upperBound) }
        next.windowFit = windowFit?.sanitized()
        if let ts = next.displayTextScale {
            next.displayTextScale = ts.isFinite ? min(2.0, max(1.0, ts)) : nil
        }
        return next
    }
}

/// 一个点尺寸。`live == true` 表示用户正在持续拖拽边框：被控端走零冻结快速调窗路径，仅在松手（`live != true`）时重建采集尺寸到原生 2× Retina。
nonisolated struct RemoteDesktopFit: Codable, Equatable, Sendable {
    var width: Double
    var height: Double
    var live: Bool? = nil

    /// 窗口最大一边（点）。
    static let maxSide = 20_000.0

    /// 不是有限数返回 nil，否则夹在 1…`maxSide`。
    func sanitized() -> RemoteDesktopFit? {
        guard width.isFinite, height.isFinite else { return nil }
        return RemoteDesktopFit(width: min(max(width, 1), Self.maxSide), height: min(max(height, 1), Self.maxSide), live: live)
    }
}

/// 主控端 → Mac（桌面通道）：对正在看的窗口执行窗口级动作（`desktopWindowAction`）。
nonisolated struct RemoteDesktopWindowAction: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable {
        /// 切换远端窗口的 macOS 原生全屏（不支持原生全屏的窗口在被控端回退缩放）。
        case toggleFullScreen
        /// 代理窗口在本机获得键盘/前台焦点：允许悬停移动先预热目标进程，使 AppKit / Electron 悬停效果立即生效。
        case focusGained
        /// 代理窗口在本机失去焦点（如切窗或通用控制回到源 Mac）：立即向目标进程发反激活事件，防止远程桌面类 App 劫持源 Mac 快捷键。
        case focusLost
    }

    var action: Action
}

// 光标形状（`RemoteDesktopCursorImage`）与菜单栏（`RemoteDesktopMenu*`）DTO 定义在
// `uTermFiles/RemoteDesktopSharedDTOs.swift`，与 `uTermWindowProxy` 共用。

/// Mac → 手机：画面往返（`desktopLatency`），有画面在走时每 2 s 一条。
///
/// 往返 = Mac 采集这一帧 → 手机解码完回确认 → Mac 收到确认。它约等于手机上的一次操作到看见结果：
/// 输入去 Mac 的半程 + 画面回手机的半程，正好对上确认回程 + 画面去程。手机自己量不了：帧上的采集时刻是 Mac 的钟。
nonisolated struct RemoteDesktopLatency: Codable, Equatable, Sendable {
    var p50Millis: Int
    var p95Millis: Int
}

/// Mac → 手机：开流结果（`desktopStarted`，通道 = 这条桌面流的通道）。
nonisolated struct RemoteDesktopInfo: Codable, Equatable, Sendable {
    enum Failure: String, Codable, Sendable {
        /// Mac 上没打开「允许远程桌面」。
        case disabled
        /// 没有屏幕录制授权（或授权后还没重启 uTerm）。
        case screenPermission
        /// 采集 / 编码起不来。
        case captureFailed
        /// 旁观请求（`watchOnly`）没带 `displaceViewer`，而别的设备正看着这台 Mac：开了会把它挤掉，先不开。
        /// 只回给发了 `watchOnly` 的主控端（认得这个值的新版本），老主控端不会收到。
        case occupied
    }

    var requestID: UUID
    /// nil = 成功。
    var failure: Failure? = nil
    /// 给人看的失败原因 / 提示。
    var message: String? = nil
    var displayID: UInt32 = 0
    /// 显示器的点尺寸（决定纵横比与「1 点」有多大）。
    var displayWidth: Double = 0
    var displayHeight: Double = 0
    /// 视频的像素尺寸。
    var streamWidth: Int = 0
    var streamHeight: Int = 0
    var codec: RemoteVideoCodec = .hevc
    /// 能否注入鼠标键盘（有「辅助功能」授权）。false 时手机只能看。
    var canControl: Bool = false
    /// `canControl == false` 时的说明。
    var controlNote: String? = nil
    /// 这条流的视频走数据报通道。
    var videoDatagrams: Bool? = nil
    /// Mac 上此刻接着的全部显示器（老 Mac 不报，为 nil）。看哪一块由开流请求的 `displayID` 定。
    var displays: [RemoteDesktopDisplaySummary]? = nil
    /// 这条流只看一个窗口时是它的 id 与标题；此时 `displayWidth` / `displayHeight` 是窗口的点尺寸，
    /// 归一化坐标按窗口算。之后窗口改大小由 `desktopGeometry` 更新。
    var windowID: UInt32? = nil
    var windowTitle: String? = nil
    /// 这条流启用了 HEVC 4:4:4 全色度编码（老 Mac 不报，为 nil）。
    var chroma444: Bool? = nil
    /// 这条流协商后的最高帧率（如 120 / 60 / 30；老 Mac 不报，为 nil）。
    var frameRate: Int? = nil
    /// Mac 按旁观开了这条流（不注入、不回传剪贴板）。老 Mac 不报，为 nil。
    var watchOnly: Bool? = nil
    /// `failure == .occupied` 时正看着这台 Mac 的设备名。
    var occupiedBy: String? = nil
    /// 这条流启用了雷电 RDMA 零编码原始像素直传（老 Mac / HEVC 流不报，为 nil）。
    var rdmaRaw: Bool? = nil
    /// 这条流采的是被控 Mac 按需创建的独立虚拟扩展屏（老 Mac / 物理屏不报，为 nil）。
    var isVirtualDisplay: Bool? = nil
    /// 只看一个窗口时所属 App 的名称、远端 PID、Bundle ID 与高分图标 PNG（供主控端原生菜单栏与独立 Dock 代理进程使用；老 Mac 为 nil）。
    var appName: String? = nil
    var appPID: Int32? = nil
    var appBundleID: String? = nil
    var appIconPNG: Data? = nil
}

/// 主控端 → Mac：要窗口列表（`desktopWindows`，通道 0）。
nonisolated struct RemoteDesktopWindowListRequest: Codable, Equatable, Sendable {
    var requestID: UUID
    /// nil = 要窗口列表；给了就只回这几个窗口的缩略图（最多 `thumbnailBatch` 个），列表为空。
    /// 发之前先看 Mac 有没有声明 `desktop-window-thumbnails`。
    var thumbnailsFor: [UInt32]? = nil
    /// 缩略图长边多少像素（Mac 会夹在 `thumbnailPixelRange` 里）。
    var thumbnailPixels: Int? = nil

    static let thumbnailBatch = 4
    static let thumbnailPixelRange = 160...1280
}

/// Mac → 主控端：此刻能单独看的窗口（`desktopWindowList`，通道 0），最前面的窗口在前。
nonisolated struct RemoteDesktopWindowList: Codable, Equatable, Sendable {
    var requestID: UUID
    var windows: [RemoteDesktopWindowSummary]
    /// 列不出来时给人看的原因（没开远程桌面、没有屏幕录制授权）。
    var message: String? = nil
    /// 各 App 的图标（PNG），键是 `RemoteDesktopWindowSummary.app`。可选：老 Mac 不发，Mac 也只给声明了
    /// `desktop-window-icons` 的主控端发；取不到图标的 App 不在里面。
    var icons: [String: Data]? = nil
    /// 要的缩略图（JPEG），键是窗口号的十进制写法。截不到的（窗口刚关、最小化了）不在里面。
    var thumbnails: [String: Data]? = nil
}

/// 一个窗口的简介：给主控端的「只看一个窗口」菜单与融合模式窗口拓扑使用。
nonisolated struct RemoteDesktopWindowSummary: Codable, Equatable, Hashable, Sendable {
    var id: UInt32
    /// 所属 App 的名字（「Xcode」）。
    var app: String
    /// 窗口标题，可能为空。
    var title: String
    /// 点尺寸。
    var width: Double
    var height: Double
    /// 所属远端进程 PID（老 Mac 为 nil）。
    var pid: Int32? = nil
    /// 所属远端 App 的 Bundle ID（如 `com.apple.Safari`，老 Mac 为 nil）。
    var bundleID: String? = nil
    /// 是否处于最小化状态（仅融合模式拓扑推送时携带；老 Mac 为 nil）。
    var minimized: Bool? = nil
}

/// 融合模式按 App 维度聚合窗口的稳定标识键（优先远端 PID → Bundle ID → 兜底 App 名）。
nonisolated enum RemoteDesktopAppIdentity {
    static func canonicalKey(pid: Int32?, bundleID: String?, appName: String) -> String {
        if let pid, pid > 0 {
            return "pid:\(pid)"
        }
        if let bundleID {
            let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return "bid:\(trimmed.lowercased())" }
        }
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        return "name:\((trimmed.isEmpty ? "remote-app" : trimmed).lowercased())"
    }
}

/// 主控端 → Mac（通道 0）：订阅 / 退订融合模式窗口拓扑推送（`desktopWindowTopologySubscribe`）。
nonisolated struct RemoteDesktopWindowTopologySubscribe: Codable, Equatable, Sendable {
    var enabled: Bool
}

/// Mac → 主控端（通道 0）：融合模式窗口拓扑实时快照（`desktopWindowTopology`）。
nonisolated struct RemoteDesktopWindowTopologyUpdate: Codable, Equatable, Sendable {
    /// 此刻全部可投射窗口（含已最小化的受控 App 窗口，带 `minimized: true`）。
    var windows: [RemoteDesktopWindowSummary]
    /// 刚退出的远端 App PID（主控端据此立即回收对应 Dock 代理进程）。
    var terminatedPIDs: [Int32]? = nil
    /// 刚退出的远端 App Bundle ID（辅助兜底回收）。
    var terminatedBundleIDs: [String]? = nil
    /// 新增 App 的高分 PNG 图标（键为 `RemoteDesktopWindowSummary.app`，增量去重发送）。
    var icons: [String: Data]? = nil
}

extension RemoteDesktopWindowSummary {
    /// 所属 App 的融合模式稳定键。
    nonisolated var appKey: String {
        RemoteDesktopAppIdentity.canonicalKey(pid: pid, bundleID: bundleID, appName: app)
    }

    /// 菜单里的第一行：有标题用标题，没有用 App 名。
    nonisolated var menuTitle: String { title.isEmpty ? app : title }

    nonisolated var size: CGSize { CGSize(width: width, height: height) }

    /// 第二行：App 名（标题为空时不重复）和尺寸。
    nonisolated var menuDetail: String {
        let size = "\(Int(width))×\(Int(height))"
        return title.isEmpty ? size : "\(app) · \(size)"
    }
}

/// 主控端 → Mac：要装着的 App（`desktopApps`，通道 0）。
///
/// 图标分开要：一台 Mac 常有两百来个 App，图标合起来一兆多，界面上一次只看得见十几个，滚到哪儿要到哪儿。
nonisolated struct RemoteDesktopAppsRequest: Codable, Equatable, Sendable {
    var requestID: UUID
    /// nil = 要整张列表（不带图标）；给了就只回这几个 App 的图标（`RemoteDesktopApp.id`，最多 `iconBatch` 个）。
    var iconsFor: [String]? = nil

    static let iconBatch = 24
}

/// Mac → 主控端：装着的 App，或要的那几个图标（`desktopAppList`，通道 0）。
nonisolated struct RemoteDesktopAppList: Codable, Equatable, Sendable {
    var requestID: UUID
    var apps: [RemoteDesktopApp] = []
    /// 图标（PNG），键是 `RemoteDesktopApp.id`；取不到的不在里面。
    var icons: [String: Data]? = nil
    /// 列不出来时给人看的原因（没开远程桌面）。
    var message: String? = nil
}

/// Mac 上装着的一个 App。
nonisolated struct RemoteDesktopApp: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// App 包在 Mac 上的路径。不用 bundle id：正式版和测试版可以同一个（Xcode 与 Xcode-beta）。
    var id: String
    /// 访达里显示的名字，跟 Mac 的语言走（「微信」）。
    var name: String
    /// 也能搜到它的别的名字：文件名、包里写的英文名（「WeChat」）。
    var aliases: [String]? = nil
    var running: Bool = false
    /// 在跑、但程序坞里没有它（菜单栏小工具）。老 Mac 不发这个键。
    var menuBarOnly: Bool? = nil
    /// 在跑的那个进程。老 Mac 不发这个键。
    var pid: Int32? = nil

    /// 这个窗口是不是它的。认进程，不认名字：正式版和测试版可以同名（Xcode 与 Xcode-beta）。老 Mac 不发进程号，只能按名字认。
    func owns(_ window: RemoteDesktopWindowSummary) -> Bool {
        if let pid, let owner = window.pid { return pid == owner }
        return running && (name == window.app || aliases?.contains(window.app) == true)
    }
}

/// 主控端 → Mac：打开一个 App（`desktopAppLaunch`，通道 0）。
nonisolated struct RemoteDesktopAppLaunchRequest: Codable, Equatable, Sendable {
    var requestID: UUID
    /// 列表里的 `RemoteDesktopApp.id`。Mac 只认它自己列得出来的，不打开任意路径。
    var id: String
    /// 打开后要不要成为 Mac 的当前 App。主控端用「独立键鼠」时不要：不打断 Mac 前的人。
    var activate: Bool
}

/// Mac → 主控端：打开的结果（`desktopAppLaunchResult`，通道 0）。
nonisolated struct RemoteDesktopAppLaunchResult: Codable, Equatable, Sendable {
    var requestID: UUID
    /// 它最前面的窗口。打开了但一直没有窗口（菜单栏 App）时为 nil。
    var window: RemoteDesktopWindowSummary? = nil
    /// 没打开的原因。
    var message: String? = nil
}

/// Mac → 主控端：只看一个窗口时画面对应的范围（`desktopGeometry`，桌面通道）。
///
/// 视频帧的尺寸开流后不变。窗口改了大小、或者弹出的菜单伸出了窗口，系统把新的范围等比缩进同一帧、靠左上角放，
/// 右边或下边空出来。这里告诉主控端：现在画面对应多大一块（点），以及它占视频帧的多大一部分。
nonisolated struct RemoteDesktopGeometryUpdate: Codable, Equatable, Sendable {
    /// 画面对应范围的点尺寸（替换 `RemoteDesktopInfo.displayWidth` / `displayHeight`）。
    var width: Double
    var height: Double
    /// 内容占视频帧的比例（0…1，从左上角算）。
    var contentWidth: Double
    var contentHeight: Double
    /// 视频帧现在的像素尺寸（替换 `RemoteDesktopInfo.streamWidth` / `streamHeight`）。原地换尺寸之后和开流时不一样了；
    /// 老 Mac 不发，主控端照旧用开流时的。
    var streamWidth: Int? = nil
    var streamHeight: Int? = nil
    /// 内容在视频帧内的左上角起点比例（0…1；为 0 时省略，老主控端按 0 算）。
    var contentX: Double? = nil
    var contentY: Double? = nil
    /// 窗口此刻占满了它所在的整块屏（全屏）。不是时省略。主控端的独立窗口跟着全屏。
    var fullScreen: Bool? = nil
    /// 窗口自己的关闭 / 最小化 / 缩放按钮在哪儿（点，相对窗口左上角；每个按钮 x、y、宽、高，共 12 个数）。
    /// 主控端的独立窗口把自己的红绿灯正好叠在上面。读不到、没有这三个按钮时省略。
    var windowButtons: [Double]? = nil

    var buttonFrames: [CGRect] {
        guard let values = windowButtons, values.count == 12, values.allSatisfy({ $0.isFinite && abs($0) < 100_000 }) else { return [] }
        return stride(from: 0, to: 12, by: 4).map { CGRect(x: values[$0], y: values[$0 + 1], width: values[$0 + 2], height: values[$0 + 3]) }
    }
}

/// 一块显示器的简介：给主控端的「切换显示器」菜单用。
nonisolated struct RemoteDesktopDisplaySummary: Codable, Equatable, Hashable, Sendable {
    var id: UInt32
    var name: String
    /// 点尺寸。
    var width: Double
    var height: Double
    var isMain: Bool
}

extension RemoteDesktopDisplaySummary {
    /// 「切换显示器」菜单里的一行（两端共用）。
    nonisolated var menuTitle: String {
        let size = "\(Int(width))×\(Int(height))"
        return isMain ? String(localized: "\(name)（主显示器，\(size)）")
                      : String(localized: "\(name)（\(size)）")
    }

    /// 两行写法的第二行（手机菜单：名字一行，这一行放「主显示器」和尺寸）。
    nonisolated var menuDetail: String {
        let size = "\(Int(width))×\(Int(height))"
        return isMain ? String(localized: "主显示器 · \(size)") : size
    }
}

/// 手机 → Mac：暂停 / 恢复推流（`desktopPause`，桌面通道）。
///
/// 只管这一条桌面流：Mac 换流（重连、重新开流）后从不暂停起步。暂停不动帘幕 / 锁屏、不断连接，
/// 也不动码控状态（对码控而言就像屏幕静止了一阵）。
nonisolated struct RemoteDesktopPauseRequest: Codable, Equatable, Sendable {
    var paused: Bool
}

/// 归一化的一块矩形：相对被看的那块显示器（或窗口），左上角原点，0…1。
nonisolated struct RemoteDesktopRegion: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    static let whole = RemoteDesktopRegion(x: 0, y: 0, width: 1, height: 1)

    /// 夹进 0…1；宽高不是正数返回 nil。
    var clamped: RemoteDesktopRegion? {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite else { return nil }
        let x0 = min(1, max(0, x)), y0 = min(1, max(0, y))
        let x1 = min(1, max(0, x + width)), y1 = min(1, max(0, y + height))
        guard x1 > x0, y1 > y0 else { return nil }
        return RemoteDesktopRegion(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// `other` 整个落在这一块里（留一点浮点余量）。
    func contains(_ other: RemoteDesktopRegion, tolerance: Double = 1e-6) -> Bool {
        other.x >= x - tolerance && other.y >= y - tolerance
            && other.x + other.width <= x + width + tolerance && other.y + other.height <= y + height + tolerance
    }
}

/// 主控端 → Mac：此刻看得见的那一块（`desktopRegion`，桌面通道）。`visible` 为 nil = 没放大，回到整块。
nonisolated struct RemoteDesktopRegionRequest: Codable, Equatable, Sendable {
    var visible: RemoteDesktopRegion?
}
