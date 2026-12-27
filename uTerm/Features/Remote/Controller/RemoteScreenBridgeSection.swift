import AppKit
import SwiftUI
import UDesignKit

/// 「我的 Mac」详情里的跨屏拖拽窗口配置区：总开关（默认开）、是否允许对方的键鼠操作本机（默认允许）、
/// 可交互双屏排布画布（4 向拖拽摆放 + 连续对齐偏移磁吸）+ 四向快捷切换 + 一键收回全部窗口。
final class RemoteScreenBridgeSection: SettingsSectionView {
    init(mac: RemoteMacDirectory.Mac, client: @escaping () -> RemoteMacClient?) {
        super.init()
        let store = RemoteScreenBridgeStore.shared, model = RemoteScreenBridgeArrangement(mac: mac)
        let title = UDLabel(String(localized: "跨屏拖拽窗口"), style: .label, color: UDNSColor.text3)
        title.markAsHeading()
        let outdated = UDSettingsNoteView(tone: .warning, text: String(localized: "请将那台 Mac 上的 uTerm 更新到最新版以启用跨屏拖拽。"))
        let main = row(String(localized: "与这台 Mac 跨屏拖拽窗口"), String(localized: "关掉后两个方向都停，借出的窗口会收回。"),
                       toggle(get: { model.config.enabled }, set: { RemoteScreenBridgeCoordinator.shared.setEnabled($0, for: mac) }))
        let pointer = row(String(localized: "允许用它的键鼠操作本机"),
                          String(localized: "打开后，「\(mac.name)」的鼠标推过屏幕边缘就能操作这台 Mac，键盘也跟着过来。只在这里能改。"),
                          toggle(get: { store.isPointerControlAllowed(model.peerIDString) }, set: { RemoteScreenBridgeCoordinator.shared.setPointerControlAllowed($0, for: mac) }))
        let offOnPeer = UDSettingsNoteView(tone: .warning, text: String(localized: "「\(mac.name)」上关着跨屏拖拽，打开后两边才能用。"))

        // 画的是两块屏幕在桌上的左右：从右到左的界面语言下也不能镜像。
        let canvas = RemoteScreenBridgeCanvas(model: model).pinned(height: 148)
        let edges = RemoteScreenEdge.allCases.map { edge in
            EdgeButton(model.edgeLabel(edge), symbol: model.edgeSymbol(edge)) { model.selectEdge(edge) }
        }
        let picker = NSStackView(views: edges)
        picker.distribution = .fillEqually
        picker.spacing = 6
        picker.userInterfaceLayoutDirection = .leftToRight

        let center = UDButtonView(String(localized: "居中对齐"), style: .link) { model.centerAlignment() }
        let offset = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
        let recall = UDButtonView(String(localized: "收回全部窗口"), style: .secondary, height: 28) { RemoteScreenBridgeCoordinator.shared.recallAll(for: mac) }
        let transport = UDLabel(style: .label, color: UDNSColor.text2, yieldsWidth: true)
        let help = UDLabel(String(localized: "需通过雷电线 / RDMA 直连（支持降级至局域网有线或 Wi-Fi）；拖到屏幕边缘即可无缝跨屏拼接，修改布局会自动同步到「\(mac.name)」。"),
                           style: .label, color: UDNSColor.text3, yieldsWidth: true)
        let arrangement = UDDialogStack.group([offOnPeer, canvas, picker, UDDialogStack.row([center, offset, UDDialogStack.spacer(), recall], spacing: 8), transport, help], spacing: 10)
        fill(with: UDDialogStack.group([title, outdated, main, pointer, arrangement], spacing: 10))

        observe {
            let config = model.config, client = client()
            outdated.isHidden = !(client?.state == .connected && client?.path == .localNetwork && client?.supportsScreenBridge == false)
            pointer.isHidden = !config.enabled
            arrangement.isHidden = !config.enabled
            offOnPeer.isHidden = !config.isOffOnPeer
            FormParts.show(Self.transportCaption(client), in: transport)
        }
        observe {
            for (edge, button) in zip(RemoteScreenEdge.allCases, edges) { button.isSelected = model.displayedEdge == edge }
            let isCentered = abs(model.displayedOffset - model.centeredOffset(for: model.displayedEdge)) < 1.5
            center.isEnabled = !isCentered
            offset.isHidden = isCentered
            offset.text = String(format: "%+.0f pt", model.displayedOffset)
        }
    }

    private func row(_ title: String, _ detail: String, _ toggle: UDToggleView) -> NSView {
        toggle.setAccessibilityLabel(title)
        return UDDialogStack.row([UDDialogStack.group([UDLabel(title, style: .note, yieldsWidth: true), UDLabel(detail, style: .label, color: UDNSColor.text3, yieldsWidth: true)], spacing: 2), toggle],
                                 spacing: 12)
    }

    private static func transportCaption(_ client: RemoteMacClient?) -> String? {
        guard let client, client.state == .connected, client.path == .localNetwork else { return nil }
        guard client.isRDMAActive else { return String(localized: "当前通道：局域网直连（以太网 / Wi-Fi 降级）") }
        if let gbps = client.rdmaLinkGbps, gbps > 0 { return String(localized: "当前通道：雷电 RDMA 直连（\(gbps) Gbps）") }
        return String(localized: "当前通道：雷电 RDMA 直连")
    }

    private final class EdgeButton: BorderedRow {
        private let icon: UDSymbolView
        private let label: UDLabel

        init(_ title: String, symbol: String, onPress: @escaping () -> Void) {
            icon = UDSymbolView(symbol, size: 10, weight: .medium, color: UDNSColor.text2)
            label = UDLabel(title, style: .label, color: UDNSColor.text2, lines: 1)
            super.init(title, onPress: onPress)
            radius = 6
            label.setAccessibilityElement(false)
            _ = pinned(height: 26)
            let content = UDDialogStack.row([icon, label], spacing: 4)
            content.translatesAutoresizingMaskIntoConstraints = false
            addSubview(content)
            NSLayoutConstraint.activate([content.centerXAnchor.constraint(equalTo: centerXAnchor), content.centerYAnchor.constraint(equalTo: centerYAnchor)])
        }

        override func stateChanged() {
            super.stateChanged()
            icon.color = isSelected ? UDNSColor.accentInk : UDNSColor.text2
            label.color = isSelected ? UDNSColor.accentInk : UDNSColor.text2
        }
    }
}

/// 两块屏幕怎么摆：对端在哪一边、对齐偏多少，拖动时的临时值（松手才落盘并同步对端，避免高频写入）。
@MainActor
@Observable
final class RemoteScreenBridgeArrangement {
    let mac: RemoteMacDirectory.Mac
    private let store = RemoteScreenBridgeStore.shared
    private var dragEdge: RemoteScreenEdge?
    private var dragOffset: Double?

    init(mac: RemoteMacDirectory.Mac) { self.mac = mac }

    var peerIDString: String {
        (mac.deviceID ?? UUID(uuidString: mac.id))?.uuidString ?? mac.id
    }

    var config: RemoteScreenBridgeConfig {
        store.config(for: peerIDString)
    }

    var displayedEdge: RemoteScreenEdge {
        dragEdge ?? config.peerEdge
    }

    var displayedOffset: Double {
        dragOffset ?? config.alignmentOffset
    }

    var localScreenSize: CGSize {
        let screens = RemoteScreenBridgeGeometry.physicalScreens()
        let seam = RemoteScreenBridgeGeometry.seamScreen(for: displayedEdge, in: screens) ?? screens.first
        return seam?.frame.size ?? CGSize(width: 1512, height: 982)
    }

    var peerScreenSize: CGSize {
        config.effectivePeerBounds.frame.size
    }

    struct CanvasLayout {
        let scale: CGFloat
        let localRect: CGRect
        let peerRect: CGRect
        let seamLine: CGRect?
    }

    func computeCanvasLayout(in size: CGSize) -> CanvasLayout {
        let pad: CGFloat = 14
        let availW = max(40, size.width - pad * 2)
        let availH = max(40, size.height - pad * 2)

        let local = CGRect(origin: .zero, size: localScreenSize)
        let peerVirtual = RemoteScreenBridgeGeometry.peerVirtualRect(
            localScreen: local, peerSize: peerScreenSize, edge: displayedEdge, alignmentOffset: displayedOffset
        )
        let union = local.union(peerVirtual)
        let scale = min(availW / max(1, union.width), availH / max(1, union.height), 0.068)

        let scaledUnionW = union.width * scale
        let scaledUnionH = union.height * scale
        let originX = (size.width - scaledUnionW) / 2 - union.minX * scale
        let originY = (size.height - scaledUnionH) / 2 - union.minY * scale

        let localRect = CGRect(
            x: originX + local.minX * scale,
            y: originY + local.minY * scale,
            width: max(38, local.width * scale),
            height: max(26, local.height * scale)
        )
        let peerW = max(38, peerVirtual.width * scale)
        let peerH = max(26, peerVirtual.height * scale)
        let peerOrigin: CGPoint
        switch displayedEdge {
        case .right:
            peerOrigin = CGPoint(x: localRect.maxX + 2, y: localRect.minY + CGFloat(displayedOffset) * scale)
        case .left:
            peerOrigin = CGPoint(x: localRect.minX - peerW - 2, y: localRect.minY + CGFloat(displayedOffset) * scale)
        case .bottom:
            peerOrigin = CGPoint(x: localRect.minX + CGFloat(displayedOffset) * scale, y: localRect.maxY + 2)
        case .top:
            peerOrigin = CGPoint(x: localRect.minX + CGFloat(displayedOffset) * scale, y: localRect.minY - peerH - 2)
        }
        let peerRect = CGRect(origin: peerOrigin, size: CGSize(width: peerW, height: peerH))

        let seamLine: CGRect?
        switch displayedEdge {
        case .right:
            let lo = max(localRect.minY, peerRect.minY)
            let hi = min(localRect.maxY, peerRect.maxY)
            seamLine = hi > lo + 4 ? CGRect(x: localRect.maxX, y: lo, width: 2.5, height: hi - lo) : nil
        case .left:
            let lo = max(localRect.minY, peerRect.minY)
            let hi = min(localRect.maxY, peerRect.maxY)
            seamLine = hi > lo + 4 ? CGRect(x: localRect.minX - 2.5, y: lo, width: 2.5, height: hi - lo) : nil
        case .bottom:
            let lo = max(localRect.minX, peerRect.minX)
            let hi = min(localRect.maxX, peerRect.maxX)
            seamLine = hi > lo + 4 ? CGRect(x: lo, y: localRect.maxY, width: hi - lo, height: 2.5) : nil
        case .top:
            let lo = max(localRect.minX, peerRect.minX)
            let hi = min(localRect.maxX, peerRect.maxX)
            seamLine = hi > lo + 4 ? CGRect(x: lo, y: localRect.minY - 2.5, width: hi - lo, height: 2.5) : nil
        }

        return CanvasLayout(scale: scale, localRect: localRect, peerRect: peerRect, seamLine: seamLine)
    }

    func updateArrangement(pointer: CGPoint, layout: CanvasLayout) {
        let dx = pointer.x - layout.localRect.midX
        let dy = pointer.y - layout.localRect.midY
        // 结合本机宽高比判定拖拽落入哪条边（避免 16:10 宽屏误跳上下边）。
        let nx = dx / max(1, layout.localRect.width / 2)
        let ny = dy / max(1, layout.localRect.height / 2)
        let nextEdge: RemoteScreenEdge = if abs(nx) >= abs(ny) {
            nx >= 0 ? .right : .left
        } else {
            ny >= 0 ? .bottom : .top
        }

        let rawOffset: Double
        if nextEdge.isHorizontal {
            let desiredPeerTop = pointer.y - layout.peerRect.height / 2
            rawOffset = Double((desiredPeerTop - layout.localRect.minY) / max(0.001, layout.scale))
        } else {
            let desiredPeerLeft = pointer.x - layout.peerRect.width / 2
            rawOffset = Double((desiredPeerLeft - layout.localRect.minX) / max(0.001, layout.scale))
        }

        let snapped = snapAlignment(rawOffset, for: nextEdge, scale: layout.scale)
        let clamped = RemoteScreenBridgeGeometry.clampedAlignmentOffset(
            snapped, localSize: localScreenSize, peerSize: peerScreenSize, edge: nextEdge
        )
        dragEdge = nextEdge
        dragOffset = clamped
    }

    private func snapAlignment(_ offset: Double, for edge: RemoteScreenEdge, scale: CGFloat) -> Double {
        let localSpan = Double(edge.isHorizontal ? localScreenSize.height : localScreenSize.width)
        let peerSpan = Double(edge.isHorizontal ? peerScreenSize.height : peerScreenSize.width)
        let anchors: [Double] = [0, (localSpan - peerSpan) / 2, localSpan - peerSpan]
        // 画布缩放约 0.055 时 1 px ≈ 18 pt，保证至少约 7 px 的画布磁吸区，拖到左右边不会因微小手抖残留几十 pt 错位。
        let tolerance = max(36.0, Double(7.0 / max(0.01, scale)))
        for anchor in anchors where abs(offset - anchor) <= tolerance {
            return anchor.rounded()
        }
        return offset.rounded()
    }

    func centeredOffset(for edge: RemoteScreenEdge) -> Double {
        let localSpan = Double(edge.isHorizontal ? localScreenSize.height : localScreenSize.width)
        let peerSpan = Double(edge.isHorizontal ? peerScreenSize.height : peerScreenSize.width)
        return ((localSpan - peerSpan) / 2).rounded()
    }

    func commitDrag() {
        defer {
            dragEdge = nil
            dragOffset = nil
        }
        guard dragEdge != nil || dragOffset != nil else { return }
        var next = config
        next.peerEdge = displayedEdge
        next.alignmentOffset = displayedOffset
        RemoteScreenBridgeCoordinator.shared.setConfig(next, for: mac)
    }

    func selectEdge(_ edge: RemoteScreenEdge) {
        var next = config
        next.peerEdge = edge
        next.alignmentOffset = centeredOffset(for: edge)
        RemoteScreenBridgeCoordinator.shared.setConfig(next, for: mac)
    }

    func centerAlignment() {
        var next = config
        next.alignmentOffset = centeredOffset(for: next.peerEdge)
        RemoteScreenBridgeCoordinator.shared.setConfig(next, for: mac)
    }

    func edgeLabel(_ edge: RemoteScreenEdge) -> String {
        switch edge {
        case .left: String(localized: "左侧", comment: "跨屏拖拽：另一台 Mac 位于本机屏幕的左侧")
        case .right: String(localized: "右侧", comment: "跨屏拖拽：另一台 Mac 位于本机屏幕的右侧")
        case .top: String(localized: "上方", comment: "跨屏拖拽：另一台 Mac 位于本机屏幕的上方")
        case .bottom: String(localized: "下方", comment: "跨屏拖拽：另一台 Mac 位于本机屏幕的下方")
        }
    }

    func edgeSymbol(_ edge: RemoteScreenEdge) -> String {
        switch edge {
        case .left: "arrow.left"
        case .right: "arrow.right"
        case .top: "arrow.up"
        case .bottom: "arrow.down"
        }
    }
}

/// 本机居中，对端可以拖到四边并微调对齐。
private final class RemoteScreenBridgeCanvas: NSView {
    private let model: RemoteScreenBridgeArrangement
    private var observation: UDObservation?

    init(model: RemoteScreenBridgeArrangement) {
        self.model = model
        super.init(frame: .zero)
        observation = UDObservation { [weak self] in
            _ = (model.displayedEdge, model.displayedOffset, model.peerScreenSize)
            self?.needsDisplay = true
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(String(localized: "两块屏幕的摆放"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let start = convert(event.locationInWindow, from: nil), peer = model.computeCanvasLayout(in: bounds.size).peerRect
        guard peer.contains(start), let window else { return }
        // 相对卡片中心的偏移：点偏几像素不会让卡片跳一下。
        let grab = CGPoint(x: start.x - peer.midX, y: start.y - peer.midY)
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]), next.type == .leftMouseDragged {
            let point = convert(next.locationInWindow, from: nil)
            model.updateArrangement(pointer: CGPoint(x: point.x - grab.x, y: point.y - grab.y), layout: model.computeCanvasLayout(in: bounds.size))
            displayIfNeeded()
        }
        model.commitDrag()
    }

    override func draw(_ dirtyRect: NSRect) {
        func box(_ rect: CGRect, radius: CGFloat, fill: NSColor?, stroke: NSColor) {
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            fill?.setFill()
            if fill != nil { path.fill() }
            stroke.setStroke()
            path.stroke()
        }
        let layout = model.computeCanvasLayout(in: bounds.size)
        box(bounds, radius: 8, fill: nil, stroke: UDNSColor.border)
        box(layout.localRect, radius: 5, fill: UDNSColor.panel, stroke: UDNSColor.border)
        text(String(localized: "本机"), model.localScreenSize, in: layout.localRect, color: UDNSColor.text2)
        box(layout.peerRect, radius: 5, fill: NSColor(UD.accentSoft), stroke: UDNSColor.accentLine)
        text(model.mac.name, model.peerScreenSize, in: layout.peerRect, color: UDNSColor.text)
        if let seam = layout.seamLine {
            UDNSColor.accentInk.setFill()
            NSBezierPath(roundedRect: seam, xRadius: 1.25, yRadius: 1.25).fill()
        }
    }

    /// 名字，放得下时再写分辨率。
    private func text(_ name: String, _ size: CGSize, in rect: CGRect, color: NSColor) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        let title = NSAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: color, .paragraphStyle: paragraph])
        let detail = NSAttributedString(string: "\(Int(size.width))×\(Int(size.height))", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular), .foregroundColor: UDNSColor.text3, .paragraphStyle: paragraph,
        ])
        let showsDetail = rect.height >= 34, titleHeight = title.size().height, detailHeight = showsDetail ? detail.size().height + 1 : 0
        let top = rect.midY - (titleHeight + detailHeight) / 2
        title.draw(in: NSRect(x: rect.minX + 4, y: top, width: rect.width - 8, height: titleHeight))
        if showsDetail { detail.draw(in: NSRect(x: rect.minX + 2, y: top + titleHeight + 1, width: rect.width - 4, height: detailHeight)) }
    }
}
