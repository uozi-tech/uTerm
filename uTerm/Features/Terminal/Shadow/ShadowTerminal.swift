// 影子终端只在链了 libghostty-vt 的 target 里编（本地包 `vendor/libghostty-spm` 的 `GhosttyVt` product，两个 App target 都依赖它）。
#if canImport(GhosttyVt)
import Foundation
import GhosttyVt

// 影子终端：libghostty-vt 的一个终端实例，和画面（GhosttyKit surface）吃同一份字节，同步解析、不经 ghostty 的 app mailbox。
// 两端共享（迁移计划 docs/ghostty-migration-plan.md §2）：凡是要「读终端内部状态」的功能都找它——快照（远控镜像、holder
// 检查点、surface 补齐 / 回前台回放）、读屏、光标与备用屏、OSC / 未知序列回调、kitty 键盘标志、整段回滚读文本
// 都在这个类型上（事件见 `Event`，读屏见「读文字」，标记见 `Marker`）。只依赖 Foundation 与 GhosttyVt（PNG 解码另在
// `ShadowPNGDecoder`），不碰 UIKit / AppKit / GhosttyKit。
//
// vt 的 C API 是 Ghostty `cf5519b2` 时的版本（1.0 之前）：formatter 的选项逐项 `ghostty_formatter_set`、结构体不再带 `size`，
// 不能照官方 vt-1.0.0 的文档写，也不能照 `042b16b6` 那一版（选项整体传结构体）写。头文件在 `vendor/libghostty-spm/BinaryTarget/ghostty-vt.xcframework/*/Headers/ghostty/vt/`。vt 必须和 GhosttyKit 是同一棵打过补丁的
// 源码树编的，影子和画面才一致（M4：576 个检查点 0 差异；前提是下面三条：默认开 mode 2027、resize 跟着 surface 的终端自己
// 报的尺寸、回滚上限两边设成同一个值）。

/// 一个影子终端。
///
/// **线程模型**：类型是 `nonisolated` + `@unchecked Sendable`，内部一把锁，所有方法在任何线程上都能调，彼此串行。
/// - `feed` 同步解析：返回时这批字节已经落进终端状态。谁喂都行，但**同一条字节流要由一个调用方按顺序喂**
///  （入站任务 / 输出泵）；锁只保证不撕裂，不替你排序。
/// - 读（`cursor`、`viewportText()`、`snapshot()`……）读到的是「已经喂完的那些字节」之后的状态，可以在主线程上读；
///   正在 `feed` 一大块时读的一方会等它喂完（解析约 500 MB/s，64 KiB 一片就是 0.1 ms 量级）。要喂大块又不想挡读的一方，
///   调用方自己切片。
/// - 回调（应答、`Event`）是在 `feed` 里、拿着锁同步调用的，发生在喂字节的那条线程上。锁可重入，回调里可以读本终端的
///   状态（读到的是「解析到这个序列为止」的状态），但**不能再 `feed` / `resize` / `restore`**（vt 不允许在回调里改同一个终端）。
///   要做重活就把数据带走、换个地方做。
/// - `replay(fromSnapshot:)` 是静态的、只吃快照，不占任何影子的锁。
nonisolated final class ShadowTerminal: @unchecked Sendable {
    /// 建终端时定下、之后不变的配置。回滚的两个上限没有默认值，调用方必须写出来。
    nonisolated struct Options: Sendable {
        /// 回滚行数上限；nil = 只按字节限。按页裁，实际留下的行数会比它多或少几十到上百行。
        var scrollbackLines: Int?
        /// 回滚字节上限。必须显式给：vt 自己的默认值很小，只设行数时 1 万行只剩约 1 千行（M3 实测）。
        /// 要和 surface 的 `scrollback-limit-bytes` / `-lines` 设成同一个值，否则回放进 surface 的历史长度和它自己攒的不同。
        var scrollbackBytes: Int
        /// 半个转义序列 / 半个 UTF-8 字符最多记多少字节（快照要带上它，回放才能从任意字节处接上）。
        var continuationBytes = 1 << 20
        /// surface 的终端默认开 mode 2027（字素簇）、vt 默认关；不对齐的话 ZWJ / 国旗 / 肤色字符宽度不同，整行错位（M4）。
        var graphemeClusters = true
        /// 光标闪烁（mode 12）的初值，跟 surface 的配置走。只能设当前值，设不了 reset 默认值。
        var cursorBlink = true
        /// XTVERSION 的应答（`CSI > q`）。空 = vt 的默认「libghostty」。surface 答的是「ghostty <版本>」。
        var versionReport = ""

        init(scrollbackLines: Int?, scrollbackBytes: Int) {
            self.scrollbackLines = scrollbackLines
            self.scrollbackBytes = scrollbackBytes
        }
    }

    /// 每个屏最多存这么多字节的 Kitty 图片（解码后的像素），超了先丢没在用的、再丢最早的；引擎的默认值也是这个数。
    /// Claude Code 的缩略图一张约 0.4 MB。画面那一份自己另有上限（320 MB），这里只决定回放、快照里带得回多少。
    static let imageStorageLimit = 10_000_000

    /// 光标：位置是活动区里的格子坐标（左上角 0,0）。
    nonisolated struct Cursor: Sendable, Equatable {
        var x: Int
        var y: Int
        /// 写满一行、下一个字符才折行的那个悬着的状态。
        var pendingWrap: Bool
        /// DECTCEM（`CSI ? 25 h/l`）。
        var visible: Bool
    }

    /// 快照 / 回放失败的原因（只用于日志与测试断言）。
    nonisolated enum SnapshotError: Error {
        case encode(Int32)
        case decode(Int32)
        case format(Int32)
    }

    private let lock = NSRecursiveLock()
    private var handle: OpaquePointer
    private let options: Options
    private var cellWidth: UInt32 = 0
    private var cellHeight: UInt32 = 0
    /// 查询应答的出口（DA / DSR / 光标位置 / 颜色查询 / kitty 键盘查询……）。在 `feed` 里同步调用，别回调进本终端。
    private var replyHandler: (@Sendable (Data) -> Void)?
    /// 前台由 surface 应答，影子闭嘴；后台 surface 不吃字节，换影子答。
    private var repliesEnabled = false
    /// `CSI ? 996 n` 的应答；nil = 不答。
    private var darkAppearance: Bool?
    private let versionReportBytes: [UInt8]
    private var defaultColors: (fg: GhosttyColorRgb, bg: GhosttyColorRgb, cursor: GhosttyColorRgb?)?
    /// 累计喂进来的字节数。
    private var fedBytes = 0
    /// 从快照还原过（`restore(snapshot:)` / `init(snapshot:options:)`）：没喂过字节也有内容。
    private var wasRestored = false
    private var resized = false
    /// 事件出口，见 `Event`。在 `feed` 里同步调用。
    private var eventHandler: (@Sendable (Event, _ isHistory: Bool) -> Void)?
    /// 程序写剪贴板（OSC 52 / OSC 1337 Copy / OSC 5522）。见 `setClipboardWriteHandler`。
    private var clipboardWriteHandler: (@Sendable (String) -> Void)?
    /// 正在喂的这批字节是历史（`feed(_:asHistory:)`）：不应答、不写剪贴板，事件带上历史标记。
    private var feedingHistory = false
    /// 要报的未知 OSC 的开头（`reportUnknownOSC(withPrefixes:)`）。
    private var unknownOSCPrefixes: [[UInt8]] = []

    /// 建一个 `cols` × `rows` 的终端。mode 2027（字素簇）默认开，见 `Options.graphemeClusters`。
    init(cols: UInt16, rows: UInt16, options: Options) {
        _ = ShadowPNGDecoder.install
        var term: OpaquePointer?
        let result = ghostty_terminal_new(nil, &term, max(1, cols), max(1, rows))
        precondition(result == GHOSTTY_SUCCESS && term != nil, "ghostty_terminal_new 失败 \(result.rawValue)")
        handle = term!
        self.options = options
        versionReportBytes = Array(options.versionReport.utf8)
        Self.applyOptions(to: handle, options: options)
        var blink = GhosttyTerminalModeConfig(mode: ghostty_mode_new(12, false), value: options.cursorBlink)
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_MODE, &blink)
        installEffects()
    }

    deinit { ghostty_terminal_free(handle) }

    /// 按选项设回滚上限（不在快照里）与模式默认值（快照里带着，再设一遍无妨）。新建、从快照建、就地还原都走这里。
    private static func applyOptions(to handle: OpaquePointer, options: Options) {
        applyLimits(to: handle, options: options)
        if options.graphemeClusters { setGraphemeClustersByDefault(handle) }
    }

    /// mode 2027（字素簇）默认开：RIS 也回到开。surface 的终端默认开、vt 默认关，见 `Options.graphemeClusters`。
    private static func setGraphemeClustersByDefault(_ handle: OpaquePointer) {
        var mode = GhosttyTerminalModeConfig(mode: ghostty_mode_new(2027, false), value: true)
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &mode)
    }

    private static func applyLimits(to handle: OpaquePointer, options: Options) {
        var bytes = options.scrollbackBytes
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &bytes)
        if var lines = options.scrollbackLines {
            ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &lines)
        }
        var continuation = options.continuationBytes
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES, &continuation)
        var images = UInt64(imageStorageLimit)
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &images)
    }

    // MARK: 喂字节、尺寸

    /// 同步解析一批字节。
    ///
    /// `asHistory`：这批字节是过去的输出（重启后接回时 holder 留着的那段）。里面的查询当年已经回答过、剪贴板当年已经
    /// 写过，所以不应答、不写剪贴板；事件照发但带上历史标记（`setEventHandler`），宿主只拿程序状态记账、不发通知。
    /// 标记跟着字节走，不是一个开关：同一时刻别处来的真实输入（键盘、surface 的应答）不受影响。
    func feed(_ data: Data, asHistory: Bool = false) {
        guard !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        fedBytes += data.count
        feedingHistory = asHistory
        defer { feedingHistory = false }
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            ghostty_terminal_vt_write(handle, base, raw.count)
        }
    }

    /// 跟着 surface 的终端 resize（挂在 `InMemoryTerminalSession` 的 resize 回调上，M4 的前提：不按视图尺寸算）。
    /// 格子像素（0 = 沿用）给尺寸查询（`CSI 14 / 16 t`）与图片协议用：按行填满只调格子高、行列数不变，这时也要换。
    func resize(cols: UInt16, rows: UInt16, cellWidth: UInt32 = 0, cellHeight: UInt32 = 0) {
        guard cols > 0, rows > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        resized = true
        let cellChanged = (cellWidth > 0 && cellWidth != self.cellWidth) || (cellHeight > 0 && cellHeight != self.cellHeight)
        if cellWidth > 0 { self.cellWidth = cellWidth }
        if cellHeight > 0 { self.cellHeight = cellHeight }
        var size = (cols: UInt16(0), rows: UInt16(0))
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_COLS, &size.cols)
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_ROWS, &size.rows)
        guard size.cols != cols || size.rows != rows || cellChanged else { return }
        _ = ghostty_terminal_resize(handle, cols, rows, self.cellWidth, self.cellHeight)
    }

    /// 最近一次跟上的格子像素（0 = 还没有 surface 报过）。
    var cellPixels: (width: UInt32, height: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        return (cellWidth, cellHeight)
    }

    var size: (cols: Int, rows: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (Int(Self.cols(handle)), Int(Self.rows(handle)))
    }

    /// 有人给过它尺寸（跟过本地的网格）；false = 还是建出来时的默认尺寸。
    var wasSized: Bool {
        lock.lock()
        defer { lock.unlock() }
        return resized
    }

    var totalFedBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return fedBytes
    }

    /// 活动屏的总行数（含回滚）。
    var totalRows: Int {
        lock.lock()
        defer { lock.unlock() }
        var rows = 0
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &rows)
        return rows
    }

    /// 两个屏的页常驻字节（不含 Kitty 图片）。
    var residentBytes: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        var usage = GhosttyTerminalMemoryUsage()
        guard ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &usage) == GHOSTTY_SUCCESS else { return 0 }
        return usage.primary_resident_bytes + usage.alternate_resident_bytes
    }

    var title: String {
        lock.lock()
        defer { lock.unlock() }
        return Self.string(handle, GHOSTTY_TERMINAL_DATA_TITLE)
    }

    var isOnAlternateScreen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return Self.isAlternate(handle)
    }

    /// 开着任何一种鼠标上报（X10 / 1000 / 1002 / 1003）。
    var isMouseTracking: Bool {
        lock.lock()
        defer { lock.unlock() }
        var tracking = false
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &tracking)
        return tracking
    }

    /// 光标位置与状态。
    var cursor: Cursor {
        lock.lock()
        defer { lock.unlock() }
        let at = Self.cursor(handle)
        var pending = false, visible = true
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &pending)
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE, &visible)
        return Cursor(x: Int(at.x), y: Int(at.y), pendingWrap: pending, visible: visible)
    }

    /// 视口文字：一行一段、行尾空白去掉，和 `InMemoryTerminalSession.readViewportText()` 同一种读法（每行单独一个选区，
    /// 软折行不并行）。
    func viewportText() -> String {
        lock.lock()
        defer { lock.unlock() }
        return Self.viewportLines(handle).joined(separator: "\n")
    }

    /// 活动屏整屏（含回滚）第 `row` 行的文字（0 = 回滚最早的那一行），读法同 `viewportText()`；越界是 nil。
    /// 给标签切回来时找回原来的视口用（`TerminalViewportMark`）。
    func screenRowText(_ row: Int) -> String? {
        readScreen { _, rowText in rowText(row) }
    }

    /// 持一次锁连读整屏的几行（整屏回放后找回视口时一找可达几万行，逐行 `screenRowText` 就是逐行拿锁）。
    /// `body` 拿到此刻的尺寸（整屏行数、一屏行数、列数）和读第几行文字的函数；里面别再碰这个影子（锁不可重入）。
    func readScreen<T>(_ body: (_ size: (totalRows: Int, rows: Int, cols: Int), _ rowText: (Int) -> String?) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        var total = 0
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &total)
        let cols = Self.cols(handle)
        let handle = handle
        return body((total, Int(Self.rows(handle)), Int(cols))) { row in
            guard row >= 0, row <= Int(UInt32.max), cols > 0,
                  let start = Self.gridRef(handle, x: 0, y: UInt32(row), tag: GHOSTTY_POINT_TAG_SCREEN),
                  let end = Self.gridRef(handle, x: cols - 1, y: UInt32(row), tag: GHOSTTY_POINT_TAG_SCREEN) else { return nil }
            return Self.lineText(handle, from: start, to: end)
        }
    }

    // MARK: 应答

    /// 查询应答从这里出去。`enabled` 为 false 时影子不答（前台由 surface 答，两边都答远端会收到两份）。
    func setReplyHandler(_ handler: (@Sendable (Data) -> Void)?) {
        lock.lock()
        replyHandler = handler
        lock.unlock()
    }

    func setRepliesEnabled(_ enabled: Bool) {
        lock.lock()
        repliesEnabled = enabled
        lock.unlock()
    }

    /// 后台替 surface 答颜色查询（OSC 10 / 11 / 12、`CSI ? 996 n`）要知道当前配色。只设默认值，不算程序改过的颜色，
    /// 所以不会被带进回放流。
    func setDefaultColors(foreground: (UInt8, UInt8, UInt8), background: (UInt8, UInt8, UInt8),
                          cursor: (UInt8, UInt8, UInt8)?, dark: Bool) {
        lock.lock()
        defer { lock.unlock() }
        darkAppearance = dark
        defaultColors = (GhosttyColorRgb(r: foreground.0, g: foreground.1, b: foreground.2),
                         GhosttyColorRgb(r: background.0, g: background.1, b: background.2),
                         cursor.map { GhosttyColorRgb(r: $0.0, g: $0.1, b: $0.2) })
        applyDefaultColors()
    }

    /// 调用方持锁。
    private func applyDefaultColors() {
        guard let colors = defaultColors else { return }
        var fg = colors.fg, bg = colors.bg
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg)
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg)
        if var cursor = colors.cursor {
            ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cursor)
        }
    }

    private func installEffects() {
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_USERDATA, Unmanaged.passUnretained(self).toOpaque())
        let writePty: GhosttyTerminalWritePtyFn = { _, userdata, bytes, count in
            guard let userdata, let bytes, count > 0 else { return }
            let shadow = Unmanaged<ShadowTerminal>.fromOpaque(userdata).takeUnretainedValue()
            // 在 `feed` 里同步回调，锁已经在手上。历史里的查询当年已经答过。
            guard !shadow.feedingHistory else { return }
            let data = Data(bytes: bytes, count: count)
            // OSC 7501 的查询只有 vt 会答（surface 的 termio 不实现它），所以这一条不看 `repliesEnabled`，
            // 单独作为事件交给宿主：答不答由宿主定（回放、远控镜像不答）。
            if data.starts(with: ShadowTerminal.programStatusReplyPrefix) {
                shadow.emit(.programStatusQuery(reply: data))
                return
            }
            guard shadow.repliesEnabled, let handler = shadow.replyHandler else { return }
            handler(data)
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_WRITE_PTY, unsafeBitCast(writePty, to: UnsafeRawPointer.self))

        // 和 surface（termio/stream_handler.zig）答的一样：VT220、彩色；DA2 `>1;10;0c`。两端的 surface 都配成
        // `clipboard-write = deny`（OSC 52 由影子写），这时 surface 的 DA1 不带 52（剪贴板），影子也不带——surface 不吃字节时
        // 由影子答，两边要答得一样（iOS `GhosttyBackgroundTests.testQueriesAreAnsweredOnceInForegroundAndBackground`）。
        let deviceAttributes: GhosttyTerminalDeviceAttributesFn = { _, _, out in
            guard let out else { return false }
            out.pointee.primary.conformance_level = 62
            withUnsafeMutableBytes(of: &out.pointee.primary.features) { raw in
                let features = raw.bindMemory(to: UInt16.self)
                features[0] = 22
            }
            out.pointee.primary.num_features = 1
            out.pointee.secondary.device_type = 1
            out.pointee.secondary.firmware_version = 10
            out.pointee.secondary.rom_cartridge = 0
            out.pointee.tertiary.unit_id = 0
            return true
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_DEVICE_ATTRIBUTES,
                             unsafeBitCast(deviceAttributes, to: UnsafeRawPointer.self))

        let sizeReport: GhosttyTerminalSizeFn = { terminal, userdata, out in
            guard let terminal, let userdata, let out else { return false }
            let shadow = Unmanaged<ShadowTerminal>.fromOpaque(userdata).takeUnretainedValue()
            out.pointee.columns = ShadowTerminal.cols(terminal)
            out.pointee.rows = ShadowTerminal.rows(terminal)
            out.pointee.cell_width = shadow.cellWidth
            out.pointee.cell_height = shadow.cellHeight
            return true
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_SIZE, unsafeBitCast(sizeReport, to: UnsafeRawPointer.self))

        let colorScheme: GhosttyTerminalColorSchemeFn = { _, userdata, out in
            guard let userdata, let out else { return false }
            let shadow = Unmanaged<ShadowTerminal>.fromOpaque(userdata).takeUnretainedValue()
            guard let dark = shadow.darkAppearance else { return false }
            out.pointee = dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT
            return true
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, unsafeBitCast(colorScheme, to: UnsafeRawPointer.self))

        if !versionReportBytes.isEmpty {
            let version: GhosttyTerminalXtversionFn = { _, userdata in
                guard let userdata else { return GhosttyString(ptr: nil, len: 0) }
                let shadow = Unmanaged<ShadowTerminal>.fromOpaque(userdata).takeUnretainedValue()
                // 数组存在 let 属性里，终端活着它就在；回调返回前指针有效。
                return shadow.versionReportBytes.withUnsafeBufferPointer { GhosttyString(ptr: $0.baseAddress, len: $0.count) }
            }
            ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_XTVERSION, unsafeBitCast(version, to: UnsafeRawPointer.self))
        }
        installEventCallbacks()
    }

    // MARK: 快照

    /// 二进制快照（`ghostty_snapshot_encode`）：两端同版本才能解；带回滚、两个屏、模式、没走完的半个序列、Kitty 图片
    ///（解码后的像素，每个屏最多 `imageStorageLimit`）。
    /// 17,430 行历史约 5 MB、编码约 1.5 ms（M5）。
    func snapshot() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        return try Self.encode(handle)
    }

    /// 不带图片的整份快照：图片把快照撑得太大时用。
    func snapshotWithoutImages() throws -> Data {
        try UntrimmedSnapshot(full: snapshot(), trimTo: nil, continuationBytes: options.continuationBytes).trimmed()
    }

    /// 只带最近约 `scrollbackLines` 行回滚、不带图片的快照（经网络发的都用它：远控镜像、存到主机上的检查点。整段回滚
    /// 10 万行时一张能到几十 MB，图片是解开的像素、一张就有几百 KB，窄链路上追不上）。
    /// 做法：把整张快照还原进一台临时终端（不收图片；回滚超过上限时把上限设成这么多行）再重拍。
    /// 引擎按页裁，留下的行数比上限少几十到上百行（3000 行逐字换色的历史、上限 1000：剩 873 行、808 KB、约 2 ms）。
    /// 屏幕、光标、模式、半个序列都不受影响，只少了上面那段历史。holder 检查点不要用它（要带全量）。
    func snapshot(scrollbackLines limit: Int) throws -> Data {
        try untrimmedSnapshot(scrollbackLines: limit).trimmed()
    }

    /// `snapshot(scrollbackLines:)` 拆成两步：这里只在影子的锁里拍整份（约 1.5 ms），裁剪（还原 + 重拍，回滚长时几 ms）
    /// 留给拿到结果的一方在别的线程上做（`UntrimmedSnapshot.trimmed()`）。远控镜像在泵的锁里拍，裁剪挪到连接队列上。
    func untrimmedSnapshot(scrollbackLines limit: Int) throws -> UntrimmedSnapshot {
        lock.lock()
        defer { lock.unlock() }
        // 备用屏上读到的总行数是备用屏的（没有回滚），主屏的回滚可能很长：一律重拍。
        var total = 0
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &total)
        let short = !Self.isAlternate(handle) && total - Int(Self.rows(handle)) <= limit
        var trimmedOptions = options
        trimmedOptions.scrollbackLines = min(limit, options.scrollbackLines ?? limit)
        return UntrimmedSnapshot(full: try Self.encode(handle), trimTo: short ? nil : trimmedOptions,
                                 continuationBytes: options.continuationBytes)
    }

    /// 一张还没裁回滚、去图片的快照（`untrimmedSnapshot(scrollbackLines:)`）。
    nonisolated struct UntrimmedSnapshot: Sendable {
        let full: Data
        /// 要裁成这个上限；nil = 回滚本来就不超过上限，只去图片。
        fileprivate let trimTo: Options?
        fileprivate let continuationBytes: Int

        /// 裁好的快照（与一步到位的 `snapshot(scrollbackLines:)` 字节相同）。任何线程可调。
        func trimmed() throws -> Data {
            let trimmed = try ShadowTerminal.decode(full, continuationBytes: continuationBytes, imageLimit: 0)
            defer { ghostty_terminal_free(trimmed) }
            if let trimTo { ShadowTerminal.applyLimits(to: trimmed, options: trimTo) }
            return try ShadowTerminal.encode(trimmed)
        }
    }

    private static func encode(_ handle: OpaquePointer) throws -> Data {
        var pointer: UnsafeMutablePointer<UInt8>?
        var length = 0
        let result = ghostty_snapshot_encode_alloc(handle, nil, &pointer, &length)
        guard result == GHOSTTY_SUCCESS, let pointer else { throw SnapshotError.encode(result.rawValue) }
        defer { ghostty_free(nil, pointer, length) }
        return Data(bytes: pointer, count: length)
    }

    /// 从二进制快照还原出一个新的影子终端（回滚上限不在快照里，按 `options` 设；模式默认值快照里带着，也按它再设一遍）。
    convenience init(snapshot: Data, options: Options) throws {
        let restored = try Self.decode(snapshot, continuationBytes: options.continuationBytes)
        self.init(adopting: restored, options: options)
    }

    private init(adopting handle: OpaquePointer, options: Options) {
        self.handle = handle
        self.options = options
        versionReportBytes = Array(options.versionReport.utf8)
        wasRestored = true
        // 快照带着源终端的模式默认值（实测：从默认开 2027 的终端拍的快照，按关着的选项还原、再 RIS，2027 仍是开的），
        // 原来这里只设上限、不设 2027 不算错；和新建、就地还原一样按选项再设一遍，三条路一致。
        Self.applyOptions(to: handle, options: options)
        installEffects()
    }

    /// 就地换成快照里的那个终端：对象还是这一个（输出泵、事件处理闭包、应答出口、默认颜色都不用重接），里面的
    /// 状态整个换掉。尺寸变成快照的尺寸，调用方接着按 surface 的网格 `resize`。之前发出去的 `Marker` 全部失效。
    func restore(snapshot: Data) throws {
        let restored = try Self.decode(snapshot, continuationBytes: options.continuationBytes)
        lock.lock()
        defer { lock.unlock() }
        let old = handle
        handle = restored
        wasRestored = true
        Self.applyOptions(to: handle, options: options)
        installEffects()
        applyDefaultColors()
        ghostty_terminal_free(old)
    }

    /// 喂过字节或从快照还原过：有画面可回放。全新的终端是 false（surface 挂上时不必回放一屏空行）。
    var hasContent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fedBytes > 0 || wasRestored
    }

    /// 解码要显式开「保留续接字节」：这个版本默认不留，停在半个序列里的终端解出来之后再拍快照会失败（M5）。
    /// `imageLimit`：每个屏最多还原这么多字节的图片，0 = 都不要。
    private static func decode(_ snapshot: Data, continuationBytes: Int,
                               imageLimit: Int = imageStorageLimit) throws -> OpaquePointer {
        try snapshot.withUnsafeBytes { raw -> OpaquePointer in
            let decoder = try makeDecoder(raw, continuationBytes: continuationBytes)
            var images = UInt64(imageLimit)
            ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_KITTY_IMAGE_STORAGE_LIMIT, &images)
            defer { ghostty_snapshot_decoder_free(decoder) }
            var terminal: OpaquePointer?
            let result = ghostty_snapshot_decoder_decode(decoder, &terminal)
            guard result == GHOSTTY_SUCCESS, let terminal else { throw SnapshotError.decode(result.rawValue) }
            return terminal
        }
    }

    /// 快照解码器（带着半个序列的上限、留着半个序列）。`raw` 要活到解码器放掉为止。
    private static func makeDecoder(_ raw: UnsafeRawBufferPointer, continuationBytes: Int) throws -> OpaquePointer {
        _ = ShadowPNGDecoder.install
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { throw SnapshotError.decode(-2) }
        var decoder: OpaquePointer?
        let result = ghostty_snapshot_decoder_new_buf(nil, &decoder, base, raw.count)
        guard result == GHOSTTY_SUCCESS, let decoder else { throw SnapshotError.decode(result.rawValue) }
        var limit = continuationBytes
        ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_MAX_CONTINUATION_BYTES, &limit)
        var retain = true
        ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_RETAIN_CONTINUATION, &retain)
        return decoder
    }

    // MARK: 快照 → 回放流

    /// 把二进制快照变成一段 VT 字节：灌进一个**刚复位**的终端（surface 吃不了二进制快照，只能吃 VT），那个终端就到了
    /// 拍快照时的状态，之后接着喂实时字节即可。开头自带复位（CAN + RIS + 清动态颜色），所以直接灌进用过的 surface 也行。
    ///
    /// 组成：formatter 出 VT（软折行并回一行、全部附加状态）+ formatter 给不出的几样（标题、动态颜色、DECSC 存的光标、
    /// 备用屏底下的主屏、用占位符显示的 Kitty 图片）+ 没走完的半个序列（M5 在 33,243 个切点上核过：3 个不一致；真实语料灌进 surface 320/320 一致）。
    /// 图片见 `appendImages`：直接放在格子上的（不经占位符）和分块传到一半的带不回来。
    /// 因为接收端是带配色的 surface，有两样不照搬：
    /// - 调色板不整份发（formatter 的 `palette` 会把 256 色全用 OSC 4 写死，surface 的配色就被影子的默认调色板盖掉了），
    ///   只发程序改过的那几项；
    /// - OSC 10 / 11 / 12 只在程序改过时发（影子的默认前景 / 背景是为了答查询设的，发过去会变成 surface 上的「程序设的颜色」，
    ///   之后切深浅色不再跟着变）。
    ///
    /// 发出去之前先自查：把生成的流灌进一个临时终端，和源终端比视口文字、总行数、光标、在不在备用屏。
    /// 对不上就换成「不并软折行」的那一版（每行原样一行，位置不会错，代价是软折行标记丢了、之后改宽度这些行不再连着重排）。
    /// 已知会走到后备的情形：软折行的续行被擦空（formatter 并行时不会把空的续行真正建出来，接收端少一行、整屏错一行；
    /// 上游问题）。shell 里敲了一条折行的长命令再删回去就是这样。
    ///
    /// 两个入口：`makeReplay()` 从活的影子直接出（回前台用，省一次整份解码）；`replay(fromSnapshot:)` 只吃快照
    ///（快照是别处来的：远控、检查点；也不占活的影子的锁）。两者生成的流相同。
    static func replayStream(fromSnapshot snapshot: Data, continuationBytes: Int = 1 << 20,
                             graphemeClusters: Bool = true) throws -> Data {
        try replay(fromSnapshot: snapshot, continuationBytes: continuationBytes, graphemeClusters: graphemeClusters).stream
    }

    /// 回放流连同它是怎么生成的。
    nonisolated struct Replay: Sendable {
        var stream: Data
        /// 软折行并回了一行（首选的那一版）。false = 自查没过，用了逐行的后备版。
        var unwrapped: Bool
        /// 最终发出去的这一版自查过了没有。
        var verified: Bool
        /// 中间那张二进制快照的字节数。
        var snapshotBytes: Int
        /// 流是按这个网格生成的（灌回去的终端要同样大）。
        var cols: UInt16 = 0
        var rows: UInt16 = 0
        /// 各步用时（秒）：拍快照（只有 `makeReplay` 计）、生成流、自查。
        var encodeSeconds = 0.0
        var buildSeconds = 0.0
        var verifySeconds = 0.0
    }

    static func replay(fromSnapshot snapshot: Data, continuationBytes: Int = 1 << 20,
                       graphemeClusters: Bool = true) throws -> Replay {
        let source = try decode(snapshot, continuationBytes: continuationBytes)
        defer { ghostty_terminal_free(source) }
        return try replay(of: source, snapshot: snapshot, continuationBytes: continuationBytes, graphemeClusters: graphemeClusters)
    }

    /// 拍一张快照并从活的终端直接出回放流。全程拿着影子的锁（这段时间喂不进字节），所以流和「此刻」严格对应。
    /// 快照只给两个克隆用：读 DECSC 存的光标（只解到 READY，不带回滚，便宜），以及在备用屏上时还原主屏（整份解码）。
    func makeReplay() throws -> Replay {
        lock.lock()
        defer { lock.unlock() }
        let started = Self.now()
        let snapshot = try Self.encode(handle)
        let encoded = Self.now()
        var replay = try Self.replay(of: handle, snapshot: snapshot, continuationBytes: options.continuationBytes,
                                     graphemeClusters: options.graphemeClusters)
        replay.encodeSeconds = encoded - started
        return replay
    }

    private static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// `source` 是拍 `snapshot` 时的那个终端（或它的整份还原），只读它、不改它。
    private static func replay(of source: OpaquePointer, snapshot: Data, continuationBytes: Int,
                               graphemeClusters: Bool) throws -> Replay {
        let started = now()
        let preferred = try buildReplay(source, snapshot: snapshot, continuationBytes: continuationBytes, unwrap: true)
        let built = now()
        if reproduces(preferred, source, graphemeClusters: graphemeClusters) {
            return Replay(stream: preferred, unwrapped: true, verified: true, snapshotBytes: snapshot.count,
                          cols: cols(source), rows: rows(source),
                          buildSeconds: built - started, verifySeconds: now() - built)
        }
        let fallback = try buildReplay(source, snapshot: snapshot, continuationBytes: continuationBytes, unwrap: false)
        let verified = reproduces(fallback, source, graphemeClusters: graphemeClusters)
        return Replay(stream: fallback, unwrapped: false, verified: verified, snapshotBytes: snapshot.count,
                      cols: cols(source), rows: rows(source),
                      buildSeconds: built - started, verifySeconds: now() - built)
    }

    /// 把一段回放流（别处、可能是别的引擎版本生成的）按生成时的网格灌进一个临时终端，拍成本机引擎的快照：之后照常按快照
    /// 还原，尺寸、两个屏都由快照带着。`scrollbackLines`：临时终端的回滚上限（还原进影子时再按影子自己的上限裁）。
    /// 任何线程可调。
    static func snapshot(redrawing stream: Data, cols: UInt16, rows: UInt16, scrollbackLines: Int) -> Data? {
        guard cols > 0, rows > 0 else { return nil }
        let terminal = ShadowTerminal(cols: cols, rows: rows, options: TerminalScrollbackLimits(lines: scrollbackLines).shadowOptions)
        terminal.feed(stream, asHistory: true)
        return try? terminal.snapshot()
    }

    /// 只解到快照的 READY 标记：模式、光标、存的光标、当前屏都在，回滚不解（探针用完就扔，省掉整份历史）。
    private static func withReadyClone<T>(_ snapshot: Data, continuationBytes: Int,
                                          _ body: (OpaquePointer) throws -> T) throws -> T {
        try snapshot.withUnsafeBytes { raw -> T in
            let decoder = try makeDecoder(raw, continuationBytes: continuationBytes)
            var terminal: OpaquePointer?
            let result = ghostty_snapshot_decoder_ready(decoder, &terminal)
            guard result == GHOSTTY_SUCCESS, let terminal else {
                ghostty_snapshot_decoder_free(decoder)
                throw SnapshotError.decode(result.rawValue)
            }
            // 解码器借着这个终端，先放解码器再放终端。
            defer {
                ghostty_snapshot_decoder_free(decoder)
                ghostty_terminal_free(terminal)
            }
            return try body(terminal)
        }
    }

    /// 把回放流灌进一个和接收端同样默认值的临时终端，看它是不是到了源终端的样子。回滚不设上限：这里核的是流本身，
    /// 接收端自己的上限裁掉多少历史是另一回事。
    private static func reproduces(_ stream: Data, _ source: OpaquePointer, graphemeClusters: Bool) -> Bool {
        var term: OpaquePointer?
        guard ghostty_terminal_new(nil, &term, cols(source), rows(source)) == GHOSTTY_SUCCESS, let scratch = term else { return false }
        defer { ghostty_terminal_free(scratch) }
        // 不限要传 SIZE_MAX。Ghostty `cf5519b2` 起 NULL 是「恢复默认」（10,000 字节，实际一页），不再是不限：
        // 传 NULL 的话长回滚在临时终端里被裁掉，总行数对不上，自查永远不过。
        var unlimited = UInt.max   // size_t 的 SIZE_MAX
        ghostty_terminal_set(scratch, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &unlimited)
        if graphemeClusters { setGraphemeClustersByDefault(scratch) }
        // 只比文字和光标，图片不用存。
        var noImages: UInt64 = 0
        ghostty_terminal_set(scratch, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &noImages)
        stream.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            ghostty_terminal_vt_write(scratch, base, raw.count)
        }
        var wantRows = 0, gotRows = 0
        ghostty_terminal_get(source, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &wantRows)
        ghostty_terminal_get(scratch, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &gotRows)
        guard wantRows == gotRows, isAlternate(source) == isAlternate(scratch) else { return false }
        let want = cursor(source), got = cursor(scratch)
        guard want.x == got.x, want.y == got.y else { return false }
        return viewportLines(source) == viewportLines(scratch)
    }

    private static func buildReplay(_ source: OpaquePointer, snapshot: Data, continuationBytes: Int, unwrap: Bool) throws -> Data {
        var out = Data()
        out.reserveCapacity(snapshot.count / 2 + 4096)
        // 先把接收端复位干净（`TerminalReset`）。
        out.append(TerminalReset.bytes)

        let title = string(source, GHOSTTY_TERMINAL_DATA_TITLE)
        if !title.isEmpty {
            out.append(contentsOf: Array("\u{1B}]2;".utf8))
            out.append(contentsOf: Array(title.utf8))
            out.append(0x07)
        }
        appendColorOverride(&out, source, effective: GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND,
                            fallback: GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND_DEFAULT, osc: 10)
        appendColorOverride(&out, source, effective: GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND,
                            fallback: GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND_DEFAULT, osc: 11)
        appendColorOverride(&out, source, effective: GHOSTTY_TERMINAL_DATA_COLOR_CURSOR,
                            fallback: GHOSTTY_TERMINAL_DATA_COLOR_CURSOR_DEFAULT, osc: 12)
        appendPaletteOverrides(&out, source)

        // DECSC 存的光标：没有读它的接口，让一个克隆 DECRC 一下，看光标和画笔落在哪，再在接收端 DECSC 回去。
        // 后面 formatter 的输出会把光标挪回真正的位置。（存的字符集 / origin 模式这条路拿不回来。）
        try withReadyClone(snapshot, continuationBytes: continuationBytes) { probe in
            write(probe, "\u{18}\u{1B}8")
            let saved = cursor(probe)
            // 读画笔：关插入模式、回左上角打一个字，读那一格的样式（1.0 之前的 API 没有画笔的 getter）。这些都不动画笔。
            write(probe, "\u{1B}[4l\u{1B}[1;1H")
            let at = cursor(probe)
            write(probe, "X")
            var style = GhosttyStyle()
            ghostty_style_default(&style)
            var protected = false
            if var ref = gridRef(probe, x: at.x, y: UInt32(at.y)) {
                ghostty_grid_ref_style(&ref, &style)
                var cell = GhosttyCell()
                if ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS {
                    ghostty_cell_get(cell, GHOSTTY_CELL_DATA_PROTECTED, &protected)
                }
            }
            out.append(contentsOf: Array("\u{1B}[\(saved.y + 1);\(saved.x + 1)H".utf8))
            appendSGR(&out, style)
            if protected { out.append(contentsOf: Array("\u{1B}[1\"q".utf8)) }
            out.append(contentsOf: Array("\u{1B}7\u{1B}[0m\u{1B}[H".utf8))
        }

        // 在备用屏上时 formatter 只看得到备用屏：先让一个克隆像程序退出时那样离开备用屏，把主屏（含回滚）发过去，再进备用屏。
        if isAlternate(source) {
            let (leave, enter): (String, String)
            if modeOn(source, 1049) { (leave, enter) = ("\u{1B}[?1049l", "\u{1B}[?1049h") }
            else if modeOn(source, 1047) { (leave, enter) = ("\u{1B}[?1047l", "\u{1B}[?1047h") }
            else { (leave, enter) = ("\u{1B}[?47l", "\u{1B}[?47h") }
            let primary = try decode(snapshot, continuationBytes: continuationBytes)
            defer { ghostty_terminal_free(primary) }
            write(primary, "\u{18}")
            write(primary, leave)
            let at = cursor(primary)
            appendImages(&out, primary)
            try appendFormatted(&out, primary, unwrap: unwrap)
            // 滚动区域不分屏：主屏那段刚设过，备用屏那段要先写行再设，这里先清掉（DECSTBM 会把光标送回左上角，
            // 所以在 1049 存光标之前把主屏的光标放回去）。
            out.append(contentsOf: Array("\u{1B}[r\u{1B}[\(at.y + 1);\(at.x + 1)H".utf8))
            out.append(contentsOf: Array(enter.utf8))
        }
        appendImages(&out, source)
        try appendFormatted(&out, source, unwrap: unwrap)

        // 源终端解析到一半的那个序列 / 半个 UTF-8 字符。
        var pointer: UnsafeMutablePointer<UInt8>?
        var length = 0
        if ghostty_terminal_continuation_alloc(source, nil, &pointer, &length) == GHOSTTY_SUCCESS, let pointer, length > 0 {
            out.append(pointer, count: length)
            ghostty_free(nil, pointer, length)
        }
        return out
    }

    /// 活动屏上用 Unicode 占位符显示的 Kitty 图片：重传一遍，再放一次虚拟放置。程序只传一次图，之后格子里只有占位符
    ///（formatter 照原样带出来），接收端没有图就画成空框，要等程序下次重传才出来。都带 `q=2`（不应答），不动光标。
    private static func appendImages(_ out: inout Data, _ terminal: OpaquePointer) {
        for image in placeholderImages(terminal) {
            var rest = image.pixels[...]
            var head = "a=t,q=2,f=\(image.bytesPerPixel * 8),s=\(image.width),v=\(image.height),i=\(image.id),"
            repeat {
                // 协议规定一块最多 4096 个 base64 字符，除最后一块外是 4 的倍数。
                let chunk = rest.prefix(3072)
                rest = rest.dropFirst(3072)
                out.append(contentsOf: "\u{1B}_G\(head)m=\(rest.isEmpty ? 0 : 1);".utf8)
                out.append(Data(chunk).base64EncodedData())
                out.append(contentsOf: "\u{1B}\\".utf8)
                head = "q=2,"
            } while !rest.isEmpty
            for placement in image.placements {
                out.append(contentsOf: "\u{1B}_Ga=p,U=1,q=2,i=\(image.id),\(placement.controls)\u{1B}\\".utf8)
            }
        }
    }

    /// 一张用占位符显示的图片：解码后的像素和它的虚拟放置。
    nonisolated struct PlaceholderImage: Sendable, Equatable {
        nonisolated struct Placement: Sendable, Equatable {
            var id: UInt32 = 0
            var columns: UInt32 = 0
            var rows: UInt32 = 0
            /// 只显示图片的这一块（全 0 = 整张）。
            var source: (x: UInt32, y: UInt32, width: UInt32, height: UInt32) = (0, 0, 0, 0)

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.id == rhs.id && lhs.columns == rhs.columns && lhs.rows == rhs.rows && lhs.source == rhs.source
            }

            fileprivate var controls: String {
                [("p", id), ("c", columns), ("r", rows), ("x", source.x), ("y", source.y), ("w", source.width), ("h", source.height)]
                    .filter { $0.1 > 0 }.map { "\($0.0)=\($0.1)" }.joined(separator: ",")
            }
        }

        var id: UInt32
        var width: UInt32
        var height: UInt32
        /// 3 = RGB，4 = RGBA。
        var bytesPerPixel: Int
        var pixels: Data
        var placements: [Placement]
    }

    /// 活动屏上用占位符显示、像素已经到齐的图片。
    var placeholderImages: [PlaceholderImage] {
        lock.lock()
        defer { lock.unlock() }
        return Self.placeholderImages(handle)
    }

    private static func placeholderImages(_ terminal: OpaquePointer) -> [PlaceholderImage] {
        var graphics: GhosttyKittyGraphics?
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS, &graphics) == GHOSTTY_SUCCESS, let graphics else { return [] }
        var iterator: GhosttyKittyGraphicsPlacementIterator?
        guard ghostty_kitty_graphics_placement_iterator_new(nil, &iterator) == GHOSTTY_SUCCESS else { return [] }
        defer { ghostty_kitty_graphics_placement_iterator_free(iterator) }
        guard ghostty_kitty_graphics_get(graphics, GHOSTTY_KITTY_GRAPHICS_DATA_PLACEMENT_ITERATOR, &iterator) == GHOSTTY_SUCCESS else { return [] }

        var placements: [UInt32: [PlaceholderImage.Placement]] = [:]
        while ghostty_kitty_graphics_placement_next(iterator) {
            var isVirtual = false
            ghostty_kitty_graphics_placement_get(iterator, GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_IS_VIRTUAL, &isVirtual)
            guard isVirtual else { continue }
            func value(_ key: GhosttyKittyGraphicsPlacementData) -> UInt32 {
                var value: UInt32 = 0
                ghostty_kitty_graphics_placement_get(iterator, key, &value)
                return value
            }
            placements[value(GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_IMAGE_ID), default: []].append(.init(
                id: value(GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_PLACEMENT_ID),
                columns: value(GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_COLUMNS),
                rows: value(GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_ROWS),
                source: (value(GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_SOURCE_X), value(GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_SOURCE_Y),
                         value(GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_SOURCE_WIDTH), value(GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_SOURCE_HEIGHT))))
        }
        // 存储里没有固定的先后，按编号排，同一个状态出同样的流。
        return placements.sorted { $0.key < $1.key }.compactMap { id, placements in
            guard let image = ghostty_kitty_graphics_image(graphics, id) else { return nil }
            var width: UInt32 = 0, height: UInt32 = 0
            var format = GHOSTTY_KITTY_IMAGE_FORMAT_RGBA
            var pixels = GhosttyString()
            ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH, &width)
            ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT, &height)
            ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_FORMAT, &format)
            // 灰度的协议传不了；影子的 PNG 都解成 RGBA，不会有。
            guard format == GHOSTTY_KITTY_IMAGE_FORMAT_RGB || format == GHOSTTY_KITTY_IMAGE_FORMAT_RGBA,
                  ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_PIXELS, &pixels) == GHOSTTY_SUCCESS,
                  let base = pixels.ptr, pixels.len > 0 else { return nil }
            return PlaceholderImage(id: id, width: width, height: height, bytesPerPixel: format == GHOSTTY_KITTY_IMAGE_FORMAT_RGB ? 3 : 4,
                                    pixels: Data(bytes: base, count: pixels.len), placements: placements.sorted { $0.id < $1.id })
        }
    }

    /// formatter 的 VT 输出：活动屏（含回滚）、不去行尾空白、除调色板外的全部附加状态。`unwrap`：软折行并回一行。
    private static func appendFormatted(_ out: inout Data, _ terminal: OpaquePointer, unwrap: Bool) throws {
        var formatter: OpaquePointer?
        var result = ghostty_formatter_terminal_new(nil, &formatter, terminal)
        guard result == GHOSTTY_SUCCESS, let formatter else { throw SnapshotError.format(result.rawValue) }
        defer { ghostty_formatter_free(formatter) }
        result = configure(formatter, emit: GHOSTTY_FORMATTER_FORMAT_VT, unwrap: unwrap, trim: false,
                           extras: GhosttyFormatterExtras(GHOSTTY_FORMATTER_EXTRAS_ALL) & ~GhosttyFormatterExtras(GHOSTTY_FORMATTER_EXTRA_PALETTE))
        guard result == GHOSTTY_SUCCESS else { throw SnapshotError.format(result.rawValue) }
        var pointer: UnsafeMutablePointer<UInt8>?
        var length = 0
        result = ghostty_formatter_format_alloc(formatter, nil, &pointer, &length)
        guard result == GHOSTTY_SUCCESS else { throw SnapshotError.format(result.rawValue) }
        if let pointer, length > 0 {
            out.append(pointer, count: length)
            ghostty_free(nil, pointer, length)
        }
    }

    /// formatter 的选项（Ghostty `cf5519b2` 起逐项 `ghostty_formatter_set`，不再在创建时整体传结构体）。
    private static func configure(_ formatter: OpaquePointer, emit: GhosttyFormatterFormat, unwrap: Bool, trim: Bool,
                                  extras: GhosttyFormatterExtras) -> GhosttyResult {
        var emit = emit, unwrap = unwrap, trim = trim, extras = extras
        let results = [
            ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EMIT, &emit),
            ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap),
            ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_TRIM, &trim),
            ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EXTRAS, &extras),
        ]
        return results.first { $0 != GHOSTTY_SUCCESS } ?? GHOSTTY_SUCCESS
    }

    private static func appendColorOverride(_ out: inout Data, _ terminal: OpaquePointer,
                                            effective: GhosttyTerminalData, fallback: GhosttyTerminalData, osc: Int) {
        var color = GhosttyColorRgb()
        guard ghostty_terminal_get(terminal, effective, &color) == GHOSTTY_SUCCESS else { return }
        var base = GhosttyColorRgb()
        if ghostty_terminal_get(terminal, fallback, &base) == GHOSTTY_SUCCESS,
           base.r == color.r, base.g == color.g, base.b == color.b { return }
        out.append(contentsOf: Array(String(format: "\u{1B}]%d;rgb:%02x/%02x/%02x\u{07}", osc, color.r, color.g, color.b).utf8))
    }

    private static func appendPaletteOverrides(_ out: inout Data, _ terminal: OpaquePointer) {
        var current = [GhosttyColorRgb](repeating: GhosttyColorRgb(), count: 256)
        var base = [GhosttyColorRgb](repeating: GhosttyColorRgb(), count: 256)
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE, &current) == GHOSTTY_SUCCESS,
              ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT, &base) == GHOSTTY_SUCCESS else { return }
        for index in 0..<256 where current[index].r != base[index].r || current[index].g != base[index].g
            || current[index].b != base[index].b {
            let color = current[index]
            out.append(contentsOf: Array(String(format: "\u{1B}]4;%d;rgb:%02x/%02x/%02x\u{07}", index, color.r, color.g, color.b).utf8))
        }
    }

    /// 能重建一个 `GhosttyStyle` 的 SGR（给 DECSC 存的画笔用）。
    private static func appendSGR(_ out: inout Data, _ style: GhosttyStyle) {
        var text = "\u{1B}[0"
        // `GhosttyStyle.flags` 的位（vt/style.h 里定死的布局；那几个 GHOSTTY_STYLE_FLAG_* 宏带类型转换，Swift 导不进来）：
        // 0 粗、1 斜、2 淡、3 闪、4 反显、5 隐藏、6 删除线、7 上划线，8–10 下划线样式。
        let bits = Int(style.flags)
        let flags: [(Int, Int)] = [(0, 1), (1, 3), (2, 2), (3, 5), (4, 7), (5, 8), (6, 9), (7, 53)]
        for (bit, code) in flags where bits & (1 << bit) != 0 { text += ";\(code)" }
        let underline = (bits >> 8) & 0x7
        if underline != 0 { text += ";4:\(underline)" }
        func color(_ base: Int, _ value: GhosttyStyleColor) {
            if Int(value.tag) == Int(GHOSTTY_STYLE_COLOR_PALETTE.rawValue) {
                text += ";\(base):5:\(value.value.palette)"
            } else if Int(value.tag) == Int(GHOSTTY_STYLE_COLOR_RGB.rawValue) {
                text += ";\(base):2::\(value.value.rgb.r):\(value.value.rgb.g):\(value.value.rgb.b)"
            }
        }
        color(38, style.fg_color)
        color(48, style.bg_color)
        color(58, style.underline_color)
        text += "m"
        out.append(contentsOf: Array(text.utf8))
    }

    // MARK: 事件（OSC 回调）

    /// 终端在解析中碰到的、宿主要处理的事。`feed` 里同步发出（见类型注释的线程模型）；事件带的都是拷出来的值。
    nonisolated enum Event: Sendable {
        /// OSC 7501 的一条状态上报（vt 已按规格校验、解好 base64）。RIS 也会来一条 `.clear(id: nil)`。
        case programStatus(ProgramStatusMessage)
        /// 程序用 `OSC 7501 ; ?` 问支不支持。`reply` 是 vt 拟好的应答（结束符和请求一致），宿主决定发不发。
        case programStatusQuery(reply: Data)
        /// 主屏上出现了新的 shell 提示符（OSC 133 A）。
        case promptStarted
        /// vt 不认识的 OSC：`payload` 是 `ESC ]` 和结束符之间的全部内容（含开头的编号，例如 `6973;S;1a2b`）。
        /// `cursor` 标着这条序列到达时光标所在的位置。
        case unknownOSC(payload: Data, cursor: Marker?)
        /// 桌面通知（OSC 9 / 777）。OSC 9 没有标题，`title` 是空串；`9;4` 进度条不走这里。
        case notification(title: String, body: String)
        /// OSC 0 / 2 改了标题。
        case titleChanged(String)
        case bell
    }

    /// 事件出口。第二个参数：事件来自历史字节（`feed(_:asHistory:)`）——那是过去的事，宿主只拿程序状态记账。
    func setEventHandler(_ handler: (@Sendable (Event, _ isHistory: Bool) -> Void)?) {
        lock.lock()
        eventHandler = handler
        lock.unlock()
    }

    /// 只有以这些开头的未知 OSC 才发 `.unknownOSC`（例如 `"6973;"`）；默认一条都不发。没命中的不拷内容、不打光标标记、
    /// 不往外送——别的程序的私有 OSC（iTerm2 的 1337、各家 shell 集成）可能很多、很长。
    func reportUnknownOSC(withPrefixes prefixes: [String]) {
        lock.lock()
        unknownOSCPrefixes = prefixes.map { Array($0.utf8) }
        lock.unlock()
    }

    /// 程序要写剪贴板（OSC 52 等）：参数是要写的文字（vt 已解好 base64；只取纯文本那一份，清空剪贴板的请求不转）。
    /// 和事件一样在 `feed` 里同步调用；历史字节（`feed(_:asHistory:)`）里的不调。读剪贴板（OSC 52 `?`）不接：vt 不答，程序读不到。
    /// 单独一个回调而不是 `Event` 的一种：两端按 `Event` 穷举分发，加一种会让没接的那一端编不过。
    func setClipboardWriteHandler(_ handler: (@Sendable (String) -> Void)?) {
        lock.lock()
        clipboardWriteHandler = handler
        lock.unlock()
    }

    /// vt 对 `OSC 7501 ; ?` 的应答都以它开头。
    fileprivate static let programStatusReplyPrefix = Data("\u{1B}]7501;?".utf8)
    /// 未知 OSC 最多留多少字节（超出的那条带着截断标记，直接丢）。
    private static let unknownSequenceBytes = 64 << 10

    /// 调用方持锁（都在 `feed` 的回调里）。
    fileprivate func emit(_ event: Event) {
        eventHandler?(event, feedingHistory)
    }

    private static func string(_ value: GhosttyString) -> String {
        guard let pointer = value.ptr, value.len > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: value.len), as: UTF8.self)
    }

    private func installEventCallbacks() {
        let programStatus: GhosttyTerminalProgramStatusFn = { _, userdata, report in
            guard let userdata, let report = report?.pointee else { return }
            let shadow = Unmanaged<ShadowTerminal>.fromOpaque(userdata).takeUnretainedValue()
            let id = ShadowTerminal.string(report.id)
            let state: ProgramState
            switch report.state {
            case GHOSTTY_PROGRAM_STATUS_STATE_CLEAR:
                shadow.emit(.programStatus(.clear(id: id.isEmpty ? nil : id)))
                return
            case GHOSTTY_PROGRAM_STATUS_STATE_IDLE: state = .idle
            case GHOSTTY_PROGRAM_STATUS_STATE_WORKING: state = .working
            case GHOSTTY_PROGRAM_STATUS_STATE_DONE: state = .done
            case GHOSTTY_PROGRAM_STATUS_STATE_BLOCKED: state = .blocked
            case GHOSTTY_PROGRAM_STATUS_STATE_ERROR: state = .error
            default: return
            }
            let kind: ProgramBlockKind?
            switch report.kind {
            case GHOSTTY_PROGRAM_STATUS_KIND_PERMISSION: kind = .permission
            case GHOSTTY_PROGRAM_STATUS_KIND_QUESTION: kind = .question
            case GHOSTTY_PROGRAM_STATUS_KIND_AUTH: kind = .auth
            default: kind = nil
            }
            func text(_ value: GhosttyString) -> String? {
                let text = ShadowTerminal.string(value)
                return text.isEmpty ? nil : text
            }
            shadow.emit(.programStatus(.report(id: id, record: ProgramStatusRecord(
                state: state, kind: state == .blocked ? kind : nil,
                progress: report.progress >= 0 ? Int(report.progress) : nil,
                app: text(report.app), title: text(report.title), message: text(report.message)))))
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS, unsafeBitCast(programStatus, to: UnsafeRawPointer.self))

        let prompt: GhosttyTerminalSemanticPromptFn = { terminal, userdata, event in
            guard let terminal, let userdata, let event = event?.pointee,
                  event.kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, !ShadowTerminal.isAlternate(terminal) else { return }
            Unmanaged<ShadowTerminal>.fromOpaque(userdata).takeUnretainedValue().emit(.promptStarted)
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, unsafeBitCast(prompt, to: UnsafeRawPointer.self))

        let unknown: GhosttyTerminalUnknownSequenceFn = { terminal, userdata, sequence in
            guard let terminal, let userdata, let sequence = sequence?.pointee,
                  sequence.tag == GHOSTTY_TERMINAL_UNKNOWN_SEQUENCE_OSC else { return }
            let osc = sequence.value.osc
            guard !osc.truncated, let pointer = osc.content.ptr, osc.content.len > 0 else { return }
            let shadow = Unmanaged<ShadowTerminal>.fromOpaque(userdata).takeUnretainedValue()
            // 历史里的未知 OSC（命令跟踪标记这类）是过去的事，宿主不要：连拷贝都省掉。没登记的开头同样。
            guard !shadow.feedingHistory, shadow.eventHandler != nil,
                  shadow.unknownOSCPrefixes.contains(where: { prefix in
                      osc.content.len >= prefix.count && memcmp(pointer, prefix, prefix.count) == 0
                  })
            else { return }
            let payload = Data(bytes: pointer, count: osc.content.len)
            shadow.emit(.unknownOSC(payload: payload, cursor: shadow.makeCursorMarker(terminal)))
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_UNKNOWN_SEQUENCE, unsafeBitCast(unknown, to: UnsafeRawPointer.self))
        var unknownBytes = Self.unknownSequenceBytes
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_UNKNOWN_MAX_BYTES, &unknownBytes)

        let notification: GhosttyTerminalDesktopNotificationFn = { _, userdata, notification in
            guard let userdata, let notification = notification?.pointee else { return }
            Unmanaged<ShadowTerminal>.fromOpaque(userdata).takeUnretainedValue().emit(
                .notification(title: ShadowTerminal.string(notification.title), body: ShadowTerminal.string(notification.body)))
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION,
                             unsafeBitCast(notification, to: UnsafeRawPointer.self))

        let title: GhosttyTerminalTitleChangedFn = { terminal, userdata in
            guard let terminal, let userdata else { return }
            Unmanaged<ShadowTerminal>.fromOpaque(userdata).takeUnretainedValue().emit(
                .titleChanged(ShadowTerminal.string(terminal, GHOSTTY_TERMINAL_DATA_TITLE)))
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, unsafeBitCast(title, to: UnsafeRawPointer.self))

        let clipboardWrite: GhosttyTerminalClipboardWriteFn = { _, userdata, request in
            guard let userdata, let request else { return }
            let shadow = Unmanaged<ShadowTerminal>.fromOpaque(userdata).takeUnretainedValue()
            var result = GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED
            if !shadow.feedingHistory, let handler = shadow.clipboardWriteHandler,
               request.pointee.location == GHOSTTY_CLIPBOARD_LOCATION_STANDARD,
               let contents = request.pointee.contents, request.pointee.contents_len > 0 {
                let items = UnsafeBufferPointer(start: contents, count: request.pointee.contents_len)
                let text = items.first { ShadowTerminal.string($0.mime).hasPrefix("text/plain") } ?? items.first
                if let text {
                    handler(ShadowTerminal.string(text.data))
                    result = GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS
                }
            }
            var reply = GhosttyClipboardWriteReply(size: MemoryLayout<GhosttyClipboardWriteReply>.size,
                                                   result: result, remember: false)
            request.pointee.reply?(request, &reply)
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE,
                             unsafeBitCast(clipboardWrite, to: UnsafeRawPointer.self))

        let bell: GhosttyTerminalBellFn = { _, userdata in
            guard let userdata else { return }
            Unmanaged<ShadowTerminal>.fromOpaque(userdata).takeUnretainedValue().emit(.bell)
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_BELL, unsafeBitCast(bell, to: UnsafeRawPointer.self))
    }

    // MARK: 标记

    /// 屏幕上的一个位置，内容滚动、改尺寸重排时跟着走（vt 的 tracked grid ref）。所在的行被回滚上限裁掉、屏幕被
    /// 整个清掉、或者终端被 `restore(snapshot:)` 换掉之后就失效了（读的时候按「从头开始、有截断」处理）。
    nonisolated final class Marker: @unchecked Sendable {
        fileprivate let ref: OpaquePointer
        private let owner: ShadowTerminal
        /// 打标记时光标在第几列。
        let column: Int

        fileprivate init(ref: OpaquePointer, owner: ShadowTerminal, column: Int) {
            self.ref = ref
            self.owner = owner
            self.column = column
        }

        deinit {
            // 释放要动终端里的跟踪表，和喂字节互斥。
            owner.lock.lock()
            ghostty_tracked_grid_ref_free(ref)
            owner.lock.unlock()
        }
    }

    /// 在光标处打一个标记。
    func markCursor() -> Marker? {
        lock.lock()
        defer { lock.unlock() }
        return makeCursorMarker(handle)
    }

    /// 在活动区第 `row` 行的行首打一个标记；越界返回 nil。
    func markRow(_ row: Int) -> Marker? {
        lock.lock()
        defer { lock.unlock() }
        guard row >= 0, row < Int(Self.rows(handle)) else { return nil }
        var point = GhosttyPoint()
        point.tag = GHOSTTY_POINT_TAG_ACTIVE
        point.value.coordinate = GhosttyPointCoordinate(x: 0, y: UInt32(row))
        var ref: OpaquePointer?
        guard ghostty_terminal_grid_ref_track(handle, point, &ref) == GHOSTTY_SUCCESS, let ref else { return nil }
        return Marker(ref: ref, owner: self, column: 0)
    }

    /// 调用方持锁。
    private func makeCursorMarker(_ terminal: OpaquePointer) -> Marker? {
        let at = Self.cursor(terminal)
        var point = GhosttyPoint()
        point.tag = GHOSTTY_POINT_TAG_ACTIVE
        point.value.coordinate = GhosttyPointCoordinate(x: 0, y: UInt32(at.y))
        var ref: OpaquePointer?
        guard ghostty_terminal_grid_ref_track(terminal, point, &ref) == GHOSTTY_SUCCESS, let ref else { return nil }
        return Marker(ref: ref, owner: self, column: Int(at.x))
    }

    /// 调用方持锁。标记所在的行在活动屏（含回滚）里是第几行；失效了返回 nil。
    private func screenRow(of marker: Marker) -> Int? {
        var coordinate = GhosttyPointCoordinate()
        guard ghostty_tracked_grid_ref_point(marker.ref, GHOSTTY_POINT_TAG_SCREEN, &coordinate) == GHOSTTY_SUCCESS else { return nil }
        return Int(coordinate.y)
    }

    // MARK: 回显

    /// 活动区里一段被 shell 行编辑器回显出来的文字（`locateEcho`）。坐标都是活动区的格子坐标（左上角 0,0）。
    nonisolated struct EchoSpan: Sendable, Equatable {
        /// `prefix` 第一格。
        var startRow: Int
        var startColumn: Int
        /// `suffix` 最后一格所在的行。
        var endRow: Int
        /// `prefix` 与 `suffix` 之间每个字占几格（1 或 2），按先后。
        var middleWidths: [Int]
        var cols: Int
        var cursor: Cursor
    }

    /// 光标之前的活动区里，最后一处「`prefix` …… `suffix`」（两头只能是 ASCII，中间任意）。软折行跨行照样连着找；
    /// 宽字的占位格不算字。在备用屏上、找不到时返回 nil。
    func locateEcho(prefix: String, suffix: String) -> EchoSpan? {
        let prefixScalars = prefix.unicodeScalars.map(\.value), suffixScalars = suffix.unicodeScalars.map(\.value)
        guard !prefixScalars.isEmpty, !suffixScalars.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard !Self.isAlternate(handle) else { return nil }
        let cols = Int(Self.cols(handle))
        let at = Self.cursor(handle)
        var pending = false, visible = true
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &pending)
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE, &visible)
        guard cols > 0 else { return nil }

        // 光标之前的每个字：码点（空格子当空格）、所在格、宽度。
        var cells: [(codepoint: UInt32, row: Int, column: Int, width: Int)] = []
        for row in 0...Int(at.y) {
            let end = row == Int(at.y) ? Int(at.x) : cols
            for column in 0..<end {
                guard var ref = Self.gridRef(handle, x: UInt16(column), y: UInt32(row)) else { continue }
                var cell: GhosttyCell = 0
                guard ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS else { continue }
                var wide = GHOSTTY_CELL_WIDE_NARROW
                ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide)
                if wide == GHOSTTY_CELL_WIDE_SPACER_TAIL || wide == GHOSTTY_CELL_WIDE_SPACER_HEAD { continue }
                var codepoint: UInt32 = 0
                ghostty_cell_get(cell, GHOSTTY_CELL_DATA_CODEPOINT, &codepoint)
                cells.append((codepoint == 0 ? 0x20 : codepoint, row, column,
                              wide == GHOSTTY_CELL_WIDE_WIDE ? 2 : 1))
            }
        }

        func lastMatch(_ needle: [UInt32], endingBy limit: Int) -> Int? {
            guard limit >= needle.count else { return nil }
            var start = limit - needle.count
            while start >= 0 {
                if needle.indices.allSatisfy({ cells[start + $0].codepoint == needle[$0] }) { return start }
                start -= 1
            }
            return nil
        }
        guard let suffixStart = lastMatch(suffixScalars, endingBy: cells.count),
              let prefixStart = lastMatch(prefixScalars, endingBy: suffixStart) else { return nil }
        let middle = cells[(prefixStart + prefixScalars.count)..<suffixStart]
        return EchoSpan(
            startRow: cells[prefixStart].row, startColumn: cells[prefixStart].column,
            endRow: cells[suffixStart + suffixScalars.count - 1].row,
            middleWidths: middle.map(\.width), cols: cols,
            cursor: Cursor(x: Int(at.x), y: Int(at.y), pendingWrap: pending, visible: visible))
    }

    // MARK: 读文字

    /// 程序用 OSC 7 报的当前目录（原样的 `file://…`）；没报过是空串。
    var workingDirectory: String {
        lock.lock()
        defer { lock.unlock() }
        return Self.string(handle, GHOSTTY_TERMINAL_DATA_PWD)
    }

    /// 光标此刻在 shell 提示符或输入区里（靠 OSC 133 的标记；没有标记或在备用屏上是 false）。
    var isCursorAtPrompt: Bool {
        lock.lock()
        defer { lock.unlock() }
        var value = false
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_CURSOR_AT_PROMPT, &value)
        return value
    }

    /// 活动区第 `row` 行第 `column` 列那一格带的超链接（OSC 8）；没有返回 nil。
    func hyperlink(column: Int, row: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard column >= 0, row >= 0, var ref = Self.gridRef(handle, x: UInt16(clamping: column), y: UInt32(row)) else { return nil }
        var length = 0
        _ = ghostty_grid_ref_hyperlink_uri(&ref, nil, 0, &length)
        guard length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        guard ghostty_grid_ref_hyperlink_uri(&ref, &buffer, buffer.count, &length) == GHOSTTY_SUCCESS else { return nil }
        return String(decoding: buffer.prefix(length), as: UTF8.self)
    }

    /// kitty 键盘协议当前的标志位；0 = 程序没开。
    var kittyKeyboardFlags: UInt8 {
        lock.lock()
        defer { lock.unlock() }
        var flags: UInt8 = 0
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &flags)
        return flags
    }

    /// DEC 私有模式开没开（`CSI ? n h`）。
    func isModeSet(_ mode: UInt16) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return Self.modeOn(handle, mode)
    }

    /// 括号粘贴（mode 2004）。
    var bracketedPasteMode: Bool { isModeSet(2004) }

    /// 活动屏（含回滚）最后的 `count` 行：一行终端一段文字（软折行不并），行尾空白去掉，末尾的空行不算。
    /// `truncated`：上面还有内容没给出。
    func recentLines(_ count: Int) -> (lines: [String], truncated: Bool) {
        guard count > 0 else { return ([], false) }
        lock.lock()
        defer { lock.unlock() }
        var total = 0
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &total)
        guard total > 0 else { return ([], false) }
        // 末尾的空白可以不止一屏（`clear` 之后、全屏程序退出还原主屏之后），所以不够就把窗口往上放大再读。
        var window = count + Int(Self.rows(handle))
        while true {
            let start = max(0, total - window)
            let lines = Self.plainLines(handle, rows: start..<total, unwrap: false)
            if lines.count >= count || start == 0 {
                return (Array(lines.suffix(count)), start > 0 || lines.count > count)
            }
            window *= 4
        }
    }

    /// 两个标记之间的文字：从 `start` 所在行，到 `end` 所在行（`end` 的列不在行首时含这一行；`end` 为 nil = 到光标）。
    /// 软折行拼回一行。`truncated`：`start` 已经失效（被回滚上限裁掉了），从现存的第一行读起。在备用屏上读不到（空串）。
    func text(from start: Marker, to end: Marker?) -> (text: String, truncated: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !Self.isAlternate(handle) else { return ("", false) }
        var total = 0
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &total)
        let first = screenRow(of: start)
        var last: Int
        var column: Int
        if let end {
            guard let row = screenRow(of: end) else { return ("", first == nil) }
            (last, column) = (row, end.column)
        } else {
            let at = Self.cursor(handle)
            (last, column) = (total - Int(Self.rows(handle)) + Int(at.y), Int(at.x))
        }
        if column == 0 { last -= 1 }
        let from = first ?? 0
        guard last >= from, last < total else { return ("", first == nil) }
        return (Self.plainLines(handle, rows: from..<(last + 1), unwrap: true).joined(separator: "\n"), first == nil)
    }

    /// 活动屏第 `rows` 行（从回滚顶算起）的纯文本，一行一段、行尾空白去掉、末尾的空行不给。调用方持锁。
    private static func plainLines(_ terminal: OpaquePointer, rows: Range<Int>, unwrap: Bool) -> [String] {
        let cols = cols(terminal)
        guard cols > 0, !rows.isEmpty else { return [] }
        func ref(x: UInt16, y: Int) -> GhosttyGridRef? {
            var point = GhosttyPoint()
            point.tag = GHOSTTY_POINT_TAG_SCREEN
            point.value.coordinate = GhosttyPointCoordinate(x: x, y: UInt32(y))
            var ref = GhosttyGridRef()
            guard ghostty_terminal_grid_ref(terminal, point, &ref) == GHOSTTY_SUCCESS else { return nil }
            return ref
        }
        guard let start = ref(x: 0, y: rows.lowerBound), let end = ref(x: cols - 1, y: rows.upperBound - 1) else { return [] }
        let text = formatPlain(terminal, from: start, to: end, unwrap: unwrap)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { trimmingTrailingWhitespace(String($0)) }
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        return lines
    }

    /// 引擎自己报的版本串（`ghostty_build_info`）。这个版本的 vt 只报「0.1.0-dev」，区分不了补丁，
    /// 所以判断两端是不是同一个引擎用 `TerminalEngineVersion.current`。
    static var buildVersion: String {
        var value = GhosttyString(ptr: nil, len: 0)
        guard ghostty_build_info(GHOSTTY_BUILD_INFO_VERSION_STRING, &value) == GHOSTTY_SUCCESS else { return "" }
        return string(value)
    }

    // MARK: 读终端的小工具（调用方持锁，或终端是自己独占的克隆）

    private static func write(_ terminal: OpaquePointer, _ text: String) {
        let bytes = Array(text.utf8)
        ghostty_terminal_vt_write(terminal, bytes, bytes.count)
    }

    private static func cols(_ terminal: OpaquePointer) -> UInt16 {
        var value: UInt16 = 0
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLS, &value)
        return value
    }

    private static func rows(_ terminal: OpaquePointer) -> UInt16 {
        var value: UInt16 = 0
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ROWS, &value)
        return value
    }

    private static func cursor(_ terminal: OpaquePointer) -> (x: UInt16, y: UInt16) {
        var x: UInt16 = 0, y: UInt16 = 0
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &x)
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y)
        return (x, y)
    }

    private static func isAlternate(_ terminal: OpaquePointer) -> Bool {
        var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen)
        return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE
    }

    private static func modeOn(_ terminal: OpaquePointer, _ value: UInt16) -> Bool {
        var mode = GhosttyTerminalModeConfig(mode: ghostty_mode_new(value, false), value: false)
        return ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode) == GHOSTTY_SUCCESS && mode.value
    }

    private static func string(_ terminal: OpaquePointer, _ key: GhosttyTerminalData) -> String {
        var value = GhosttyString(ptr: nil, len: 0)
        guard ghostty_terminal_get(terminal, key, &value) == GHOSTTY_SUCCESS, let pointer = value.ptr, value.len > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: value.len), as: UTF8.self)
    }

    private static func gridRef(_ terminal: OpaquePointer, x: UInt16, y: UInt32,
                                tag: GhosttyPointTag = GHOSTTY_POINT_TAG_ACTIVE) -> GhosttyGridRef? {
        var point = GhosttyPoint()
        point.tag = tag
        point.value.coordinate = GhosttyPointCoordinate(x: x, y: y)
        var ref = GhosttyGridRef()
        guard ghostty_terminal_grid_ref(terminal, point, &ref) == GHOSTTY_SUCCESS else { return nil }
        return ref
    }

    private static func viewportLines(_ terminal: OpaquePointer) -> [String] {
        let cols = cols(terminal), rows = rows(terminal)
        guard cols > 0 else { return [] }
        var lines: [String] = []
        lines.reserveCapacity(Int(rows))
        for y in 0..<UInt32(rows) {
            guard let start = gridRef(terminal, x: 0, y: y), let end = gridRef(terminal, x: cols - 1, y: y) else {
                lines.append("")
                continue
            }
            lines.append(lineText(terminal, from: start, to: end))
        }
        return lines
    }

    /// 一行（`start` 到 `end` 两格之间）的纯文字，行尾空白去掉。
    private static func lineText(_ terminal: OpaquePointer, from start: GhosttyGridRef, to end: GhosttyGridRef) -> String {
        trimmingTrailingWhitespace(formatPlain(terminal, from: start, to: end, unwrap: false))
    }

    /// `start`…`end` 之间的纯文字（formatter 的 plain 输出，去掉行尾空格；`unwrap`：软折行并回一行）。
    private static func formatPlain(_ terminal: OpaquePointer, from start: GhosttyGridRef, to end: GhosttyGridRef,
                                    unwrap: Bool) -> String {
        var selection = GhosttySelection()
        selection.start = start
        selection.end = end
        selection.rectangle = false
        return withUnsafePointer(to: &selection) { selectionPointer in
            var formatter: OpaquePointer?
            guard ghostty_formatter_terminal_new(nil, &formatter, terminal) == GHOSTTY_SUCCESS,
                  let formatter else { return "" }
            defer { ghostty_formatter_free(formatter) }
            guard configure(formatter, emit: GHOSTTY_FORMATTER_FORMAT_PLAIN, unwrap: unwrap, trim: true,
                            extras: GhosttyFormatterExtras(GHOSTTY_FORMATTER_EXTRAS_NONE)) == GHOSTTY_SUCCESS,
                  ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, selectionPointer) == GHOSTTY_SUCCESS
            else { return "" }
            var pointer: UnsafeMutablePointer<UInt8>?
            var length = 0
            guard ghostty_formatter_format_alloc(formatter, nil, &pointer, &length) == GHOSTTY_SUCCESS,
                  let pointer, length > 0 else { return "" }
            defer { ghostty_free(nil, pointer, length) }
            return String(decoding: UnsafeBufferPointer(start: pointer, count: length), as: UTF8.self)
        }
    }

    static func trimmingTrailingWhitespace(_ line: String) -> String {
        var end = line.endIndex
        while end > line.startIndex {
            let before = line.index(before: end)
            guard line[before] == " " || line[before] == "\n" || line[before] == "\r" else { break }
            end = before
        }
        return String(line[..<end])
    }
}
#endif
