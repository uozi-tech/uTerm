import AppKit
import ApplicationServices
import Darwin
import os

/// 被控的 Mac 上此刻的系统光标（不管是哪个 app 设的）：给主控端当本机光标用。
///
/// 先读 WindowServer 维护的 `CGSCurrentCursorSeed()`（一次约 50 ns）：种子没变说明系统光标一点没动，
/// 直接回上次的指纹，省掉每 100 ms 调 `NSCursor.currentSystem` 取位图再做整块哈希。
/// 种子变了（或符号不可用）再取最小位图的像素加热点算指纹，图取 2 倍那张编成 PNG。
@MainActor
enum RemoteSystemCursor {
    private static let cursorSeedFn: (@convention(c) () -> Int32)? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSCurrentCursorSeed") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) () -> Int32).self)
    }()

    private static var cachedSeedSignature: (seed: Int32, signature: Int?)?

    static func signature() -> Int? {
        signature(seed: { cursorSeedFn?() }, compute: computeSignature)
    }

    static func signature(seed: () -> Int32?, compute: () -> Int?) -> Int? {
        if let currentSeed = seed() {
            if let cached = cachedSeedSignature, cached.seed == currentSeed {
                return cached.signature
            }
            let computed = compute()
            cachedSeedSignature = (currentSeed, computed)
            return computed
        }
        return compute()
    }

    static func resetCacheForTesting() {
        cachedSeedSignature = nil
    }

    private static func computeSignature() -> Int? {
        guard let cursor = NSCursor.currentSystem else { return nil }
        var hasher = Hasher()
        hasher.combine(cursor.hotSpot.x)
        hasher.combine(cursor.hotSpot.y)
        hasher.combine(cursor.image.size.width)
        hasher.combine(cursor.image.size.height)
        if let rep = cursor.image.representations
            .compactMap({ $0 as? NSBitmapImageRep })
            .min(by: { $0.pixelsWide < $1.pixelsWide }),
            let data = rep.bitmapData {
            // 直接哈希位图内存，不拷一份 Data：只在光标种子变化时算一次。
            hasher.combine(bytes: UnsafeRawBufferPointer(start: data, count: rep.bytesPerRow * rep.pixelsHigh))
        } else if let tiff = cursor.image.tiffRepresentation {
            hasher.combine(tiff)
        }
        return hasher.finalize()
    }

    static func image() -> RemoteDesktopCursorImage? {
        guard let cursor = NSCursor.currentSystem else { return nil }
        return encode(cursor)
    }

    static func encode(_ cursor: NSCursor) -> RemoteDesktopCursorImage? {
        let size = cursor.image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let bitmaps = cursor.image.representations.compactMap { $0 as? NSBitmapImageRep }
        let target = bitmaps.first { $0.pixelsWide == Int(size.width * 2) } ?? bitmaps.max { $0.pixelsWide < $1.pixelsWide }
        guard let cgImage = target?.cgImage ?? cursor.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }
        let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
        guard let png else { return nil }
        return RemoteDesktopCursorImage(png: png, width: size.width, height: size.height,
                                        hotX: cursor.hotSpot.x, hotY: cursor.hotSpot.y)
    }
}

/// 按进程独立键鼠（`postToPid`）下的虚拟光标形态：不动宿主机物理鼠标，经轻量后台 AX 命中测试推导真实指针形状。
nonisolated enum RemoteVirtualCursorKind: Equatable, Hashable, CaseIterable, Sendable {
    case arrow
    case iBeam
    case pointingHand
    case resizeLeftRight
    case resizeUpDown
    case crosshair
    case openHand
    case closedHand
    case operationNotAllowed
}

/// 独立键鼠单窗模式的光标形态解析器：
/// - 优先走 `AXUIElementCopyElementAtPosition`（40 ms 超时，永不阻塞主线程与输入队列）；
/// - 当目标窗口被屏外停泊（如 `x = -1770`）或被其它前台应用遮挡导致系统命中测试退回 `AXApplication`/`AXWindow` 时，
///   自动切入目标 `AXWindow` 子树的有界几何 DFS（单次 IPC 批量读属性），按归一化坐标重新锚定窗口自身坐标系精准命中底层控件；
/// - 为 Electron / Chromium 应用首次自动开启 `"AXManualAccessibility"` 并给出短暂预热重探提示；
/// - 主线程将标准 `NSCursor` 编码为 2× PNG 并永久缓存，形态不变零编码、零发送。
enum RemoteVirtualWindowCursor {
    /// 供纯规则映射与单元测试使用的单层 AX 节点快照。
    nonisolated struct AXNodeSnapshot: Equatable, Sendable {
        var role: String
        var subrole: String?
        var editable: Bool
        var orientation: String?
        var hasURL: Bool
        var domClasses: [String]

        nonisolated init(role: String,
                         subrole: String? = nil,
                         editable: Bool = false,
                         orientation: String? = nil,
                         hasURL: Bool = false,
                         domClasses: [String] = []) {
            self.role = role
            self.subrole = subrole
            self.editable = editable
            self.orientation = orientation
            self.hasURL = hasURL
            self.domClasses = domClasses
        }
    }

    private nonisolated struct CachedWindow: @unchecked Sendable {
        let element: AXUIElement
    }

    private nonisolated struct DFSNodeInfo {
        let snapshot: AXNodeSnapshot
        let frame: CGRect?
        let visibleChildren: [AXUIElement]
        let children: [AXUIElement]
    }

    private nonisolated static let manualAXWarmupNanos: UInt64 = 450_000_000
    private nonisolated static let manualAXEnabledPIDs = OSAllocatedUnfairLock<[pid_t: UInt64]>(initialState: [:])
    private nonisolated static let windowCache = OSAllocatedUnfairLock<[UInt64: CachedWindow]>(initialState: [:])

    private nonisolated static let directWalkAttrs: [String] = [
        kAXRoleAttribute as String,
        kAXSubroleAttribute as String,
        "AXEditable",
        kAXOrientationAttribute as String,
        "AXURL",
        "AXDOMClassList",
        kAXParentAttribute as String,
    ]

    private nonisolated static let dfsNodeAttrs: [String] = [
        kAXRoleAttribute as String,
        kAXSubroleAttribute as String,
        "AXEditable",
        kAXOrientationAttribute as String,
        "AXURL",
        "AXDOMClassList",
        kAXPositionAttribute as String,
        kAXSizeAttribute as String,
        kAXVisibleChildrenAttribute as String,
        kAXChildrenAttribute as String,
    ]

    private nonisolated static let nonLinkURLRoles: Set<String> = [
        "AXWebArea", "AXDocument", "AXWindow", "AXApplication", "AXImage",
    ]

    private nonisolated static let editableTextRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
    ]

    private nonisolated static let codeEditorDOMClasses: Set<String> = [
        "monaco-editor", "view-lines", "cm-content", "xterm", "ProseMirror", "ql-editor", "ace_content",
    ]

    private nonisolated static let nonTextControlRoles: Set<String> = [
        "AXButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXMenuBarItem",
        "AXCheckBox", "AXRadioButton", "AXSwitch", "AXSlider", "AXIncrementor",
        "AXDisclosureTriangle", "AXTabGroup", "AXColorWell", "AXHandle", "AXToolbar",
    ]

    private nonisolated static let visibleChildrenPreferredRoles: Set<String> = [
        "AXScrollArea", "AXList", "AXTable", "AXOutline", "AXBrowser", "AXGrid",
    ]

    @MainActor private static var cachedImages: [RemoteVirtualCursorKind: RemoteDesktopCursorImage] = [:]

    @MainActor
    static func image(for kind: RemoteVirtualCursorKind) -> RemoteDesktopCursorImage? {
        if let cached = cachedImages[kind] { return cached }
        let cursor: NSCursor = switch kind {
        case .arrow: .arrow
        case .iBeam: .iBeam
        case .pointingHand: .pointingHand
        case .resizeLeftRight: .resizeLeftRight
        case .resizeUpDown: .resizeUpDown
        case .crosshair: .crosshair
        case .openHand: .openHand
        case .closedHand: .closedHand
        case .operationNotAllowed: .operationNotAllowed
        }
        guard let encoded = RemoteSystemCursor.encode(cursor) else { return nil }
        cachedImages[kind] = encoded
        return encoded
    }

    /// 纯规则（兼容旧单节点接口）：按 AX 角色、可编辑性与方向映射为对应光标形态。
    nonisolated static func kind(forRole role: String, editable: Bool, orientation: String?) -> RemoteVirtualCursorKind? {
        switch role {
        case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox":
            return .iBeam
        case "AXStaticText", "AXWebArea":
            return editable ? .iBeam : nil
        case "AXLink":
            return .pointingHand
        case "AXSplitter":
            if orientation == "AXHorizontalOrientation" { return .resizeUpDown }
            return .resizeLeftRight
        default:
            return nil
        }
    }

    /// 纯规则：按从最深叶子节点到窗口根节点的 AX 链 `[deepestLeaf, ..., windowRoot]` 解析真实光标形态。
    nonisolated static func kind(forChain chain: [AXNodeSnapshot]) -> RemoteVirtualCursorKind {
        guard !chain.isEmpty else { return .arrow }

        // 逐层从叶子向根判定：显式 DOM 光标类 > 分割条 > 链接 > 文本输入框/富文本与代码编辑器 > 非文本交互控件。
        // 逐层就近收敛可同时保证：
        // - 按钮里的文字返回箭头（按钮本身带 `cursor-pointer` 时返回小手）；
        // - 链接里的文字返回小手（不被外层 `cursor-default` 容器吞掉）；
        // - 编辑器里的按钮返回箭头而不误判成 I-beam。
        for node in chain {
            if let domKind = cursorKind(fromDOMClasses: node.domClasses) {
                return domKind
            }
            if node.role == "AXSplitter" {
                return node.orientation == "AXHorizontalOrientation" ? .resizeUpDown : .resizeLeftRight
            }
            if node.role == "AXLink" || node.subrole == "AXTextLink"
                || (node.hasURL && !nonLinkURLRoles.contains(node.role)) {
                return .pointingHand
            }
            if editableTextRoles.contains(node.role) || node.editable
                || node.domClasses.contains(where: { codeEditorDOMClasses.contains($0) }) {
                return .iBeam
            }
            if nonTextControlRoles.contains(node.role) {
                return .arrow
            }
        }

        // 规则 E：网页 / Electron 文档正文（非按钮、非链接）上的可选中静态文字显示 I-beam；原生对话框标签保持箭头。
        if chain.prefix(2).contains(where: { $0.role == "AXStaticText" }),
           chain.contains(where: { $0.role == "AXWebArea" }) {
            return .iBeam
        }
        return .arrow
    }

    private nonisolated static func cursorKind(fromDOMClasses classes: [String]) -> RemoteVirtualCursorKind? {
        guard !classes.isEmpty else { return nil }
        var hasMonacoSash = false
        var hasVertical = false
        var hasHorizontal = false
        for raw in classes {
            switch raw {
            case "cursor-not-allowed": return .operationNotAllowed
            case "cursor-grabbing": return .closedHand
            case "cursor-grab": return .openHand
            case "cursor-col-resize", "cursor-ew-resize": return .resizeLeftRight
            case "cursor-row-resize", "cursor-ns-resize": return .resizeUpDown
            case "cursor-crosshair": return .crosshair
            case "cursor-pointer": return .pointingHand
            case "cursor-text": return .iBeam
            case "cursor-default": return .arrow
            case "monaco-sash": hasMonacoSash = true
            case "vertical": hasVertical = true
            case "horizontal": hasHorizontal = true
            default: break
            }
        }
        if hasMonacoSash {
            if hasVertical { return .resizeLeftRight }
            if hasHorizontal { return .resizeUpDown }
        }
        return nil
    }

    /// 同步后台 AX 命中测试（兼容入口）：切勿在主线程调用。
    nonisolated static func resolveKind(pid: pid_t, at point: CGPoint) -> RemoteVirtualCursorKind {
        resolve(pid: pid, windowID: nil, at: point, normalized: nil).kind
    }

    /// 同步后台 AX 命中测试（支持屏外停泊/遮挡窗口的 `AXWindow` 几何子树 DFS 与 Electron 懒建树预热）：切勿在主线程调用。
    nonisolated static func resolve(pid: pid_t, windowID: UInt32?,
                                    at point: CGPoint, normalized: CGPoint?) -> (kind: RemoteVirtualCursorKind, needsWarmupRetry: Bool) {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else {
            return (.arrow, false)
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.04)
        let needsWarmup = ensureManualAccessibility(pid: pid, app: app)

        // 路径 1（快速路径）：屏幕可见且无遮挡时由系统直接命中。
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
           let hit {
            let hitWinID = RemoteDesktopWindows.axWindowID(of: hit)
            let windowMatches = (windowID == nil || hitWinID == nil || hitWinID == windowID)
            if windowMatches {
                let chain = collectAncestorChain(startingAt: hit, maxLevels: 10)
                if let leaf = chain.first, leaf.role != "AXApplication", leaf.role != "AXWindow", !leaf.role.isEmpty {
                    return (kind(forChain: chain), needsWarmup)
                }
            }
        }

        // 路径 2（屏外停泊 / 被其它前台 App 遮挡）：直接在目标 `AXWindow` 子树做有界几何 DFS。
        guard let windowID, let (axWin, winFrame) = axWindowAndFrame(pid: pid, windowID: windowID) else {
            return (.arrow, needsWarmup)
        }
        let queryPoint: CGPoint
        if let normalized, normalized.x.isFinite, normalized.y.isFinite {
            queryPoint = CGPoint(
                x: winFrame.minX + normalized.x * winFrame.width,
                y: winFrame.minY + normalized.y * winFrame.height
            )
        } else {
            queryPoint = point
        }
        guard winFrame.insetBy(dx: -2, dy: -2).contains(queryPoint) else {
            return (.arrow, needsWarmup)
        }

        let chain = hitTestWindowSubtree(root: axWin, at: queryPoint, maxDepth: 16, maxVisited: 110)
        return (kind(forChain: chain), needsWarmup)
    }

    private nonisolated static func ensureManualAccessibility(pid: pid_t, app: AXUIElement) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        if let enabledAt = manualAXEnabledPIDs.withLock({ $0[pid] }) {
            return (now &- enabledAt) < manualAXWarmupNanos
        }
        _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        manualAXEnabledPIDs.withLock { map in
            if map.count >= 64 {
                map.removeAll(keepingCapacity: true)
            }
            map[pid] = now
        }
        return true
    }

    private nonisolated static func cacheKey(pid: pid_t, windowID: UInt32) -> UInt64 {
        (UInt64(UInt32(bitPattern: pid)) << 32) | UInt64(windowID)
    }

    private nonisolated static func axWindowAndFrame(pid: pid_t, windowID: UInt32) -> (window: AXUIElement, frame: CGRect)? {
        let key = cacheKey(pid: pid, windowID: windowID)
        if let cached = windowCache.withLock({ $0[key] })?.element {
            AXUIElementSetMessagingTimeout(cached, 0.04)
            if RemoteDesktopWindows.axWindowID(of: cached) == windowID,
               let frame = RemoteDesktopWindows.axElementFrame(cached),
               frame.width > 0, frame.height > 0 {
                return (cached, frame)
            }
            windowCache.withLock { _ = $0.removeValue(forKey: key) }
        }
        guard let resolved = RemoteDesktopWindows.axWindowForCursorProbe(id: windowID, pid: pid) else {
            return nil
        }
        let wrapped = CachedWindow(element: resolved.window)
        windowCache.withLock { map in
            if map.count >= 64 {
                map.removeAll(keepingCapacity: true)
            }
            map[key] = wrapped
        }
        return resolved
    }

    private nonisolated static func collectAncestorChain(startingAt leaf: AXUIElement, maxLevels: Int) -> [AXNodeSnapshot] {
        var result: [AXNodeSnapshot] = []
        result.reserveCapacity(maxLevels)
        var current: AXUIElement? = leaf
        for _ in 0..<maxLevels {
            guard let node = current else { break }
            AXUIElementSetMessagingTimeout(node, 0.04)
            guard let (snapshot, parent) = readDirectNode(node) else { break }
            result.append(snapshot)
            if snapshot.role == "AXWindow" || snapshot.role == "AXApplication" {
                break
            }
            current = parent
        }
        return result
    }

    private nonisolated static func hitTestWindowSubtree(root: AXUIElement,
                                                         at queryPoint: CGPoint,
                                                         maxDepth: Int,
                                                         maxVisited: Int) -> [AXNodeSnapshot] {
        var visited = 0
        var path: [AXNodeSnapshot] = []
        path.reserveCapacity(maxDepth + 1)
        var hitChain: [AXNodeSnapshot] = []

        func dfs(_ element: AXUIElement, depth: Int) -> Bool {
            guard visited < maxVisited, depth <= maxDepth else { return false }
            visited += 1
            AXUIElementSetMessagingTimeout(element, 0.04)
            guard let info = readDFSNode(element) else { return false }

            let hasValidFrame = info.frame.map { $0.width > 0 && $0.height > 0 } ?? false
            if depth > 0, let frame = info.frame, hasValidFrame,
               !frame.insetBy(dx: -1.5, dy: -1.5).contains(queryPoint) {
                return false
            }

            path.append(info.snapshot)
            defer { path.removeLast() }

            let children: [AXUIElement]
            if visibleChildrenPreferredRoles.contains(info.snapshot.role) {
                children = info.visibleChildren.isEmpty ? info.children : info.visibleChildren
            } else {
                children = info.children.isEmpty ? info.visibleChildren : info.children
            }

            // `AXSplitGroup`：部分 AppKit / SwiftUI 分栏没有显式 `AXSplitter` 节点，或分栏线仅 1 pt 宽；
            // 先检测相邻子面板之间 ≤ 4 pt 接缝，避免相邻面板 1.5 pt 容差吞掉分割线命中。
            if info.snapshot.role == "AXSplitGroup", children.count >= 2, children.count <= 8 {
                var paneFrames: [CGRect] = []
                paneFrames.reserveCapacity(children.count)
                var hasExplicitSplitter = false
                for child in children {
                    AXUIElementSetMessagingTimeout(child, 0.04)
                    if let childInfo = readDFSNode(child) {
                        visited += 1
                        if childInfo.snapshot.role == "AXSplitter" {
                            hasExplicitSplitter = true
                            if let f = childInfo.frame, f.width > 0, f.height > 0,
                               f.insetBy(dx: -3, dy: -3).contains(queryPoint) {
                                hitChain = (path + [childInfo.snapshot]).reversed()
                                return true
                            }
                        } else if let f = childInfo.frame, f.width > 0, f.height > 0 {
                            paneFrames.append(f)
                        }
                    }
                    if visited >= maxVisited { break }
                }
                if !hasExplicitSplitter, let seam = splitGroupSeamSnapshot(paneFrames: paneFrames, at: queryPoint) {
                    hitChain = (path + [seam]).reversed()
                    return true
                }
            }

            if depth < maxDepth {
                for child in children.reversed() {
                    if dfs(child, depth: depth + 1) {
                        return true
                    }
                    if visited >= maxVisited { break }
                }
            }

            if depth > 0 && hasValidFrame {
                hitChain = path.reversed()
                return true
            }
            return false
        }

        _ = dfs(root, depth: 0)
        return hitChain
    }

    private nonisolated static func splitGroupSeamSnapshot(paneFrames: [CGRect], at point: CGPoint) -> AXNodeSnapshot? {
        guard paneFrames.count >= 2 else { return nil }
        for i in 0..<paneFrames.count {
            for j in (i + 1)..<paneFrames.count {
                let a = paneFrames[i]
                let b = paneFrames[j]
                // 左右并排面板之间的垂直分栏线 → resizeLeftRight（AXVerticalOrientation）
                let verticalOverlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
                if verticalOverlap > 16, point.y >= max(a.minY, b.minY), point.y <= min(a.maxY, b.maxY) {
                    let left = a.minX <= b.minX ? a : b
                    let right = a.minX <= b.minX ? b : a
                    let gap = right.minX - left.maxX
                    if gap >= -2, gap <= 6 {
                        let seamX = (left.maxX + right.minX) * 0.5
                        if abs(point.x - seamX) <= 4 {
                            return AXNodeSnapshot(role: "AXSplitter", orientation: "AXVerticalOrientation")
                        }
                    }
                }
                // 上下并排面板之间的水平分栏线 → resizeUpDown（AXHorizontalOrientation）
                let horizontalOverlap = min(a.maxX, b.maxX) - max(a.minX, b.minX)
                if horizontalOverlap > 16, point.x >= max(a.minX, b.minX), point.x <= min(a.maxX, b.maxX) {
                    let top = a.minY <= b.minY ? a : b
                    let bottom = a.minY <= b.minY ? b : a
                    let gap = bottom.minY - top.maxY
                    if gap >= -2, gap <= 6 {
                        let seamY = (top.maxY + bottom.minY) * 0.5
                        if abs(point.y - seamY) <= 4 {
                            return AXNodeSnapshot(role: "AXSplitter", orientation: "AXHorizontalOrientation")
                        }
                    }
                }
            }
        }
        return nil
    }

    private nonisolated static func readDirectNode(_ element: AXUIElement) -> (AXNodeSnapshot, AXUIElement?)? {
        var valuesRef: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(
            element, directWalkAttrs as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef
        ) == .success, let values = valuesRef as? [AnyObject], values.count == directWalkAttrs.count else {
            return nil
        }
        let snapshot = AXNodeSnapshot(
            role: cfString(values[0]) ?? "",
            subrole: cfString(values[1]),
            editable: cfBool(values[2]),
            orientation: cfString(values[3]),
            hasURL: cfHasURL(values[4]),
            domClasses: cfDOMClasses(values[5])
        )
        return (snapshot, cfAXElement(values[6]))
    }

    private nonisolated static func readDFSNode(_ element: AXUIElement) -> DFSNodeInfo? {
        var valuesRef: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(
            element, dfsNodeAttrs as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef
        ) == .success, let values = valuesRef as? [AnyObject], values.count == dfsNodeAttrs.count else {
            return nil
        }
        let snapshot = AXNodeSnapshot(
            role: cfString(values[0]) ?? "",
            subrole: cfString(values[1]),
            editable: cfBool(values[2]),
            orientation: cfString(values[3]),
            hasURL: cfHasURL(values[4]),
            domClasses: cfDOMClasses(values[5])
        )
        let frame: CGRect?
        if let origin = cfCGPoint(values[6]), let size = cfCGSize(values[7]) {
            frame = CGRect(origin: origin, size: size)
        } else {
            frame = nil
        }
        return DFSNodeInfo(
            snapshot: snapshot,
            frame: frame,
            visibleChildren: cfAXElements(values[8]),
            children: cfAXElements(values[9])
        )
    }

    private nonisolated static func cfString(_ obj: AnyObject) -> String? {
        CFGetTypeID(obj) == CFStringGetTypeID() ? (obj as? String) : nil
    }

    private nonisolated static func cfBool(_ obj: AnyObject) -> Bool {
        let tid = CFGetTypeID(obj)
        if tid == CFBooleanGetTypeID() {
            return CFBooleanGetValue((obj as! CFBoolean))
        }
        if tid == CFNumberGetTypeID() {
            return (obj as? NSNumber)?.boolValue ?? false
        }
        return false
    }

    private nonisolated static func cfHasURL(_ obj: AnyObject) -> Bool {
        let tid = CFGetTypeID(obj)
        if tid == CFURLGetTypeID() { return true }
        if tid == CFStringGetTypeID(), let s = obj as? String { return !s.isEmpty }
        return false
    }

    private nonisolated static func cfDOMClasses(_ obj: AnyObject) -> [String] {
        guard CFGetTypeID(obj) == CFArrayGetTypeID(), let arr = obj as? [AnyObject] else { return [] }
        return arr.compactMap { cfString($0) }
    }

    private nonisolated static func cfCGPoint(_ obj: AnyObject) -> CGPoint? {
        guard CFGetTypeID(obj) == AXValueGetTypeID() else { return nil }
        let value = obj as! AXValue
        guard AXValueGetType(value) == .cgPoint else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value, .cgPoint, &point) ? point : nil
    }

    private nonisolated static func cfCGSize(_ obj: AnyObject) -> CGSize? {
        guard CFGetTypeID(obj) == AXValueGetTypeID() else { return nil }
        let value = obj as! AXValue
        guard AXValueGetType(value) == .cgSize else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value, .cgSize, &size) ? size : nil
    }

    private nonisolated static func cfAXElement(_ obj: AnyObject) -> AXUIElement? {
        CFGetTypeID(obj) == AXUIElementGetTypeID() ? (obj as! AXUIElement) : nil
    }

    private nonisolated static func cfAXElements(_ obj: AnyObject) -> [AXUIElement] {
        guard CFGetTypeID(obj) == CFArrayGetTypeID(), let arr = obj as? [AnyObject] else { return [] }
        return arr.compactMap { cfAXElement($0) }
    }
}
