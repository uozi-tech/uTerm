import AppKit
import SwiftUI
import UDesignKit

/// 「打开窗口」：那台 Mac 上能单独看的窗口排成一面带缩略图的墙（照 AltTab 的样子），点一个、或方向键选中按 ↩，
/// 就以独立窗口打开。浮在屏幕中间，失去焦点或按 Esc 收起。
@MainActor
@Observable
final class RemoteWindowWallModel {
    /// 取那台 Mac 的连接（还没连上的由这里去连）。
    private let connect: @MainActor () async -> RemoteMacClient
    private(set) var windows: [RemoteDesktopWindowSummary] = []
    private(set) var icons = RemoteDesktopWindowIcons()
    private(set) var thumbnails: [UInt32: Image] = [:]
    private(set) var loading = true
    private(set) var note: String?
    var query = "" {
        didSet { if query != oldValue { selection = shown.first?.id } }
    }
    var selection: UInt32?
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    init(connect: @escaping @MainActor () async -> RemoteMacClient) {
        self.connect = connect
    }

    convenience init(mac: RemoteMacDirectory.Mac, directory: RemoteMacDirectory) {
        self.init {
            let client = directory.acquireClient(for: mac)
            if client.state != .connected { await client.connect() }
            return client
        }
    }

    /// 不连 Mac，直接摆上这些（截图用例）。
    func seed(_ list: RemoteDesktopWindowList, thumbnails: [UInt32: Image]) {
        windows = list.windows
        icons = RemoteDesktopWindowIcons(list)
        self.thumbnails = thumbnails
        selection = shown.first?.id
        loading = false
    }

    /// 过滤之后、按显示顺序的窗口（同一个 App 的挨在一起）。
    var shown: [RemoteDesktopWindowSummary] {
        RemoteDesktopWindowGrouping.groups(windows, matching: query).flatMap(\.windows)
    }

    func reload() {
        loadTask?.cancel()
        loadTask = Task { [weak self] in await self?.load() }
    }

    func stop() {
        loadTask?.cancel()
        loadTask = nil
    }

    private func load() async {
        loading = true
        note = nil
        let client = await connect()
        guard !Task.isCancelled else { return }
        guard client.state == .connected else {
            note = String(localized: "无法连接到这台 Mac。")
            loading = false
            return
        }
        do {
            let list = try await client.desktopWindows()
            guard !Task.isCancelled else { return }
            windows = list.windows
            note = list.message
            icons = RemoteDesktopWindowIcons(list)
            if selection == nil || !shown.contains(where: { $0.id == selection }) { selection = shown.first?.id }
            loading = false
            // 缩略图一批一批要，按显示顺序：先到的先看见。
            let ids = shown.map(\.id)
            let pixels = Int(RemoteWindowWallLayout.thumbnailHeight(count: ids.count) * 2.1 * 2)
            for start in stride(from: 0, to: ids.count, by: RemoteDesktopWindowListRequest.thumbnailBatch) {
                let batch = Array(ids[start..<min(ids.count, start + RemoteDesktopWindowListRequest.thumbnailBatch)])
                guard let found = try? await client.desktopWindowThumbnails(batch, pixels: pixels), !Task.isCancelled else { return }
                for (id, data) in found {
                    if let image = NSImage(data: data) { thumbnails[id] = Image(nsImage: image) }
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            note = error.localizedDescription
            loading = false
        }
    }
}

struct RemoteWindowWall: View {
    @Bindable var model: RemoteWindowWallModel
    /// 墙里能用的宽。
    let width: CGFloat
    let maxHeight: CGFloat
    let onPick: (RemoteDesktopWindowSummary) -> Void
    let onOpenScreen: () -> Void
    let onHeight: (CGFloat) -> Void

    static let padding: CGFloat = 22
    static let cellPadding: CGFloat = 8
    static let titleHeight: CGFloat = 22
    static let spacing: CGFloat = 6

    struct Metrics {
        var height: CGFloat
        var widths: [CGFloat]
        var rows: [[Int]]
    }

    static func metrics(_ windows: [RemoteDesktopWindowSummary], width: CGFloat) -> Metrics {
        let height = RemoteWindowWallLayout.thumbnailHeight(count: windows.count)
        let widths = windows.map {
            RemoteWindowWallLayout.thumbnailWidth(window: CGSize(width: $0.width, height: $0.height), height: height) + cellPadding * 2
        }
        return Metrics(height: height, widths: widths,
                       rows: RemoteWindowWallLayout.rows(widths: widths, maxWidth: width - padding * 2, spacing: spacing))
    }

    var body: some View {
        let shown = model.shown
        let metrics = Self.metrics(shown, width: width)
        let rowHeight = metrics.height + Self.titleHeight + 6 + Self.cellPadding * 2
        let wallHeight = CGFloat(metrics.rows.count) * rowHeight + CGFloat(max(0, metrics.rows.count - 1)) * Self.spacing
        let showsSearch = RemoteDesktopWindowGrouping.needsSearch(model.windows)
        let headerHeight: CGFloat = showsSearch ? 44 : 0
        let bodyHeight: CGFloat = shown.isEmpty ? 96 : min(wallHeight, maxHeight - headerHeight - Self.padding * 2)
        VStack(spacing: 0) {
            if showsSearch {
                HStack(spacing: 8) {
                    UDSearchField(text: $model.query, placeholder: String(localized: "搜索 App 或窗口"), showsHotkeyChip: false)
                        .frame(width: 280)
                    UDIconButton(systemImage: "arrow.clockwise") { model.reload() }
                        .disabled(model.loading)
                        .help(Text("刷新"))
                        .accessibilityLabel(Text("刷新"))
                }
                .frame(height: headerHeight, alignment: .top)
            }
            if shown.isEmpty {
                empty.frame(height: bodyHeight)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: Self.spacing) {
                            ForEach(Array(metrics.rows.enumerated()), id: \.offset) { _, row in
                                HStack(alignment: .top, spacing: Self.spacing) {
                                    ForEach(row, id: \.self) { index in
                                        cell(shown[index], width: metrics.widths[index] - Self.cellPadding * 2, height: metrics.height)
                                            .id(shown[index].id)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .scrollIndicators(wallHeight > bodyHeight ? .automatic : .hidden)
                    .frame(height: bodyHeight)
                    .onChange(of: model.selection) { _, selected in
                        if let selected { proxy.scrollTo(selected) }
                    }
                }
            }
        }
        .padding(Self.padding)
        .frame(width: width)
        .background {
            RoundedRectangle(cornerRadius: 28, style: .continuous).fill(.regularMaterial)
            RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .onChange(of: headerHeight + bodyHeight, initial: true) { _, height in onHeight(height + Self.padding * 2) }
    }

    @ViewBuilder private var empty: some View {
        if model.loading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在读取窗口…").font(.system(size: 13)).foregroundStyle(UD.text3)
            }
        } else {
            VStack(spacing: 10) {
                Text(model.note ?? String(localized: "没有可单独查看的窗口"))
                    .font(.system(size: 13))
                    .foregroundStyle(UD.text3)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                UDButton(title: String(localized: "整个屏幕"), style: .secondary, systemImage: "display", action: onOpenScreen)
            }
        }
    }

    private func cell(_ window: RemoteDesktopWindowSummary, width: CGFloat, height: CGFloat) -> some View {
        let selected = model.selection == window.id
        return Button {
            onPick(window)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    RemoteDesktopWindowIconView(image: model.icons[window.app], side: 18)
                    Text(verbatim: window.menuTitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(UD.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .frame(width: width, height: Self.titleHeight)
                thumbnail(window, width: width, height: height)
            }
            .padding(Self.cellPadding)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(selected ? UD.accent.opacity(0.14) : .clear)
                RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(selected ? UD.accent : .clear, lineWidth: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .onHover { if $0 { model.selection = window.id } }
        .accessibilityLabel(Text(verbatim: window.title.isEmpty ? window.app : "\(window.title), \(window.app)"))
    }

    @ViewBuilder
    private func thumbnail(_ window: RemoteDesktopWindowSummary, width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            if let image = model.thumbnails[window.id] {
                image.resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .shadow(color: .black.opacity(0.22), radius: 5, y: 2)
            } else {
                // 缩略图还没到（或那台 Mac 给不了）：先放图标占着。
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06))
                RemoteDesktopWindowIconView(image: model.icons[window.app], side: min(64, height * 0.4))
            }
        }
        .frame(width: width, height: height)
    }
}

/// 装窗口墙的浮动面板。
final class RemoteWindowWallPanel: NSPanel {
    private static var current: RemoteWindowWallPanel?
    private let model: RemoteWindowWallModel
    private let wallWidth: CGFloat
    private var keyMonitor: Any?
    private var onPick: (RemoteDesktopWindowSummary) -> Void = { _ in }

    static func present(mac: RemoteMacDirectory.Mac, directory: RemoteMacDirectory, over parent: NSWindow?,
                        onPick: @escaping (RemoteDesktopWindowSummary) -> Void, onOpenScreen: @escaping () -> Void) {
        current?.dismiss()
        guard let screen = parent?.screen ?? NSScreen.main else { return }
        let panel = RemoteWindowWallPanel(mac: mac, directory: directory, screen: screen, onPick: onPick, onOpenScreen: onOpenScreen)
        current = panel
        panel.makeKeyAndOrderFront(nil)
        panel.model.reload()
    }

    private init(mac: RemoteMacDirectory.Mac, directory: RemoteMacDirectory, screen: NSScreen,
                 onPick: @escaping (RemoteDesktopWindowSummary) -> Void, onOpenScreen: @escaping () -> Void) {
        model = RemoteWindowWallModel(mac: mac, directory: directory)
        let visible = screen.visibleFrame
        wallWidth = min(1560, visible.width - 96)
        let start = NSRect(x: visible.midX - wallWidth / 2, y: visible.midY - 80, width: wallWidth, height: 160)
        super.init(contentRect: start, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        animationBehavior = .utilityWindow
        self.onPick = { [weak self] window in
            self?.dismiss()
            onPick(window)
        }
        let wall = RemoteWindowWall(model: model, width: wallWidth, maxHeight: (visible.height * 0.86).rounded(),
                                    onPick: self.onPick,
                                    onOpenScreen: { [weak self] in
                                        self?.dismiss()
                                        onOpenScreen()
                                    },
                                    onHeight: { [weak self] in self?.fit(height: $0, in: visible) })
        contentView = NSHostingView(rootView: wall)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self else { return event }
            return self.handle(event) ? nil : event
        }
    }

    override var canBecomeKey: Bool { true }

    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }

    private func fit(height: CGFloat, in visible: NSRect) {
        let frame = NSRect(x: visible.midX - wallWidth / 2, y: (visible.midY - height / 2 + visible.height * 0.04).rounded(),
                           width: wallWidth, height: height)
        if frame != self.frame { setFrame(frame, display: true) }
        invalidateShadow()
    }

    /// 方向键、↩、Esc。搜索框里正在组字（输入法）时不拦。
    private func handle(_ event: NSEvent) -> Bool {
        if (firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
        let move: RemoteWindowWallLayout.Move
        switch event.keyCode {
        case 53: dismiss(); return true
        case 36, 76:
            guard let window = model.shown.first(where: { $0.id == model.selection }) else { return true }
            onPick(window)
            return true
        case 123: move = .left
        case 124: move = .right
        case 125: move = .down
        case 126: move = .up
        default: return false
        }
        // 搜索框里有字时，左右留给它挪光标。
        if move == .left || move == .right, !model.query.isEmpty, firstResponder is NSTextView { return false }
        let shown = model.shown
        guard !shown.isEmpty else { return true }
        let metrics = RemoteWindowWall.metrics(shown, width: wallWidth)
        let index = shown.firstIndex { $0.id == model.selection } ?? 0
        let next = RemoteWindowWallLayout.move(move, from: index, rows: metrics.rows, widths: metrics.widths, spacing: RemoteWindowWall.spacing)
        model.selection = shown[next].id
        return true
    }

    func dismiss() {
        guard Self.current === self || isVisible else { return }
        if Self.current === self { Self.current = nil }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        model.stop()
        orderOut(nil)
    }
}
