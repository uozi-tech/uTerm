#if os(macOS)
import AppKit
import SwiftUI
import UDesignKit

/// 「我的 Mac」详情里的跨屏拖拽窗口配置区：总开关（默认开）、是否允许对方的键鼠操作本机（默认允许）、
/// 可交互双屏排布画布（4 向拖拽摆放 + 连续对齐偏移磁吸）+ 四向快捷切换 + 一键收回全部窗口。
struct RemoteScreenBridgeSection: View {
    let mac: RemoteMacDirectory.Mac
    let client: RemoteMacClient?

    @State private var store = RemoteScreenBridgeStore.shared
    /// 拖拽双屏画布期间的临时预览态（松手才落盘并同步对端，避免高频写入）。
    @State private var dragEdge: RemoteScreenEdge?
    @State private var dragOffset: Double?
    /// 拖拽起点相对对端屏卡片中心的偏移，避免点偏卡片中心 2–3 px 就跳出 38+ pt 错位。
    @State private var dragGrabDelta: CGPoint?

    private var peerIDString: String {
        (mac.deviceID ?? UUID(uuidString: mac.id))?.uuidString ?? mac.id
    }

    private var config: RemoteScreenBridgeConfig {
        store.config(for: peerIDString)
    }

    private var displayedEdge: RemoteScreenEdge {
        dragEdge ?? config.peerEdge
    }

    private var displayedOffset: Double {
        dragOffset ?? config.alignmentOffset
    }

    private var localScreenSize: CGSize {
        let screens = RemoteScreenBridgeGeometry.physicalScreens()
        let seam = RemoteScreenBridgeGeometry.seamScreen(for: displayedEdge, in: screens) ?? screens.first
        return seam?.frame.size ?? CGSize(width: 1512, height: 982)
    }

    private var peerScreenSize: CGSize {
        config.effectivePeerBounds.frame.size
    }

    private var macNeedsUpdate: Bool {
        client?.state == .connected && client?.path == .localNetwork && client?.supportsScreenBridge == false
    }

    private var transportCaption: String? {
        guard let client, client.state == .connected, client.path == .localNetwork else { return nil }
        if client.isRDMAActive {
            if let gbps = client.rdmaLinkGbps, gbps > 0 {
                return String(localized: "当前通道：雷电 RDMA 直连（\(gbps) Gbps）")
            }
            return String(localized: "当前通道：雷电 RDMA 直连")
        }
        return String(localized: "当前通道：局域网直连（以太网 / Wi-Fi 降级）")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("跨屏拖拽窗口")
                .font(.system(size: 10.5))
                .foregroundStyle(UD.text3)
                .tracking(0.5)
                .accessibilityAddTraits(.isHeader)

            if macNeedsUpdate {
                SettingsInlineNote(tone: .warning,
                                   text: String(localized: "请将那台 Mac 上的 uTerm 更新到最新版以启用跨屏拖拽。"))
            }
            VStack(spacing: 0) {
                toggleRow(String(localized: "与这台 Mac 跨屏拖拽窗口"),
                          detail: String(localized: "关掉后两个方向都停，借出的窗口会收回。"),
                          isOn: Binding(get: { config.enabled },
                                        set: { RemoteScreenBridgeCoordinator.shared.setEnabled($0, for: mac) }))
                if config.enabled {
                    toggleRow(String(localized: "允许用它的键鼠操作本机"),
                              detail: String(localized: "打开后，「\(mac.name)」的鼠标推过屏幕边缘就能操作这台 Mac，键盘也跟着过来。只在这里能改。"),
                              isOn: Binding(get: { store.isPointerControlAllowed(peerIDString) },
                                            set: { RemoteScreenBridgeCoordinator.shared.setPointerControlAllowed($0, for: mac) }))
                }
            }
            if config.enabled { arrangement }
        }
    }

    private func toggleRow(_ title: String, detail: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12)).foregroundStyle(UD.text)
                Text(detail).font(.system(size: 11)).foregroundStyle(UD.text4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            UDToggle(isOn).accessibilityLabel(Text(verbatim: title))
        }
        .padding(.vertical, 5)
    }

    private var arrangement: some View {
        VStack(alignment: .leading, spacing: 10) {
            if config.isOffOnPeer {
                SettingsInlineNote(tone: .warning, text: String(localized: "「\(mac.name)」上关着跨屏拖拽，打开后两边才能用。"))
            }
            // 画的是两块屏幕在桌上的左右：从右到左的界面语言下也不能镜像。
            Group {
                arrangementCanvas
                edgePicker
            }
            .environment(\.layoutDirection, .leftToRight)
            HStack(spacing: 8) {
                UDButton(title: String(localized: "居中对齐"), style: .link) {
                    centerAlignment()
                }
                .disabled(abs(displayedOffset - centeredOffset(for: displayedEdge)) < 1.5)
                if abs(displayedOffset - centeredOffset(for: displayedEdge)) >= 1.5 {
                    Text(String(format: "%+.0f pt", displayedOffset))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(UD.text4)
                }
                Spacer(minLength: 0)
                UDButton(title: String(localized: "收回全部窗口"), style: .secondary) {
                    RemoteScreenBridgeCoordinator.shared.recallAll(for: mac)
                }
            }
            if let transportCaption {
                Text(transportCaption)
                    .font(.system(size: 11))
                    .foregroundStyle(UD.text3)
            }
            Text("需通过雷电线 / RDMA 直连（支持降级至局域网有线或 Wi-Fi）；拖到屏幕边缘即可无缝跨屏拼接，修改布局会自动同步到「\(mac.name)」。")
                .font(.system(size: 11))
                .foregroundStyle(UD.text4)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var arrangementCanvas: some View {
        GeometryReader { geo in
            let layout = computeCanvasLayout(in: geo.size)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(UD.bg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(UD.border, lineWidth: 1)
                    )

                // 本机显示器（居中锚定）
                displayCard(
                    title: String(localized: "本机"),
                    subtitle: "\(Int(localScreenSize.width))×\(Int(localScreenSize.height))",
                    isPeer: false,
                    rect: layout.localRect
                )

                // 对端显示器（可自由拖到四边并微调对齐偏移）
                displayCard(
                    title: mac.name,
                    subtitle: "\(Int(peerScreenSize.width))×\(Int(peerScreenSize.height))",
                    isPeer: true,
                    rect: layout.peerRect
                )
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            if dragGrabDelta == nil {
                                let dx = min(max(value.startLocation.x - layout.peerRect.midX, -layout.peerRect.width / 2), layout.peerRect.width / 2)
                                let dy = min(max(value.startLocation.y - layout.peerRect.midY, -layout.peerRect.height / 2), layout.peerRect.height / 2)
                                dragGrabDelta = CGPoint(x: dx, y: dy)
                            }
                            let grab = dragGrabDelta ?? .zero
                            let cardCenter = CGPoint(x: value.location.x - grab.x, y: value.location.y - grab.y)
                            updateArrangement(pointer: cardCenter, layout: layout)
                        }
                        .onEnded { _ in
                            commitDragIfNeeded()
                        }
                )

                // 发光接缝线
                if let seamLine = layout.seamLine {
                    Capsule()
                        .fill(UD.accent)
                        .frame(width: seamLine.width, height: seamLine.height)
                        .position(x: seamLine.midX, y: seamLine.midY)
                        .shadow(color: UD.accent.opacity(0.6), radius: 3)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(height: 148)
    }

    private func displayCard(title: String, subtitle: String, isPeer: Bool, rect: CGRect) -> some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(isPeer ? UD.text : UD.text2)
                .lineLimit(1)
                .truncationMode(.tail)
            if rect.height >= 34 {
                Text(subtitle)
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(UD.text4)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 4)
        .frame(width: rect.width, height: rect.height)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isPeer ? UD.accentSoft : Color.primary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .stroke(isPeer ? UD.accentLine : UD.border, lineWidth: isPeer ? 1.25 : 1)
        )
        .position(x: rect.midX, y: rect.midY)
        .contentShape(Rectangle())
    }

    private var edgePicker: some View {
        HStack(spacing: 6) {
            ForEach(RemoteScreenEdge.allCases, id: \.self) { edge in
                let active = displayedEdge == edge
                Button {
                    selectEdge(edge)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: edgeSymbol(edge))
                            .font(.system(size: 10, weight: .medium))
                        Text(edgeLabel(edge))
                            .font(.system(size: 11, weight: active ? .semibold : .regular))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .foregroundStyle(active ? UD.accentInk : UD.text2)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(active ? UD.accentSoft : Color.primary.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(active ? UD.accentLine : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 交互逻辑

    private struct CanvasLayout {
        let scale: CGFloat
        let localRect: CGRect
        let peerRect: CGRect
        let seamLine: CGRect?
    }

    private func computeCanvasLayout(in size: CGSize) -> CanvasLayout {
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

    private func updateArrangement(pointer: CGPoint, layout: CanvasLayout) {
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

    private func centeredOffset(for edge: RemoteScreenEdge) -> Double {
        let localSpan = Double(edge.isHorizontal ? localScreenSize.height : localScreenSize.width)
        let peerSpan = Double(edge.isHorizontal ? peerScreenSize.height : peerScreenSize.width)
        return ((localSpan - peerSpan) / 2).rounded()
    }

    private func commitDragIfNeeded() {
        defer {
            dragEdge = nil
            dragOffset = nil
            dragGrabDelta = nil
        }
        guard dragEdge != nil || dragOffset != nil else { return }
        var next = config
        next.peerEdge = displayedEdge
        next.alignmentOffset = displayedOffset
        RemoteScreenBridgeCoordinator.shared.setConfig(next, for: mac)
    }

    private func selectEdge(_ edge: RemoteScreenEdge) {
        var next = config
        next.peerEdge = edge
        next.alignmentOffset = centeredOffset(for: edge)
        RemoteScreenBridgeCoordinator.shared.setConfig(next, for: mac)
    }

    private func centerAlignment() {
        var next = config
        next.alignmentOffset = centeredOffset(for: next.peerEdge)
        RemoteScreenBridgeCoordinator.shared.setConfig(next, for: mac)
    }

    private func edgeLabel(_ edge: RemoteScreenEdge) -> String {
        switch edge {
        case .left: String(localized: "左侧", comment: "跨屏拖拽：另一台 Mac 位于本机屏幕的左侧")
        case .right: String(localized: "右侧", comment: "跨屏拖拽：另一台 Mac 位于本机屏幕的右侧")
        case .top: String(localized: "上方", comment: "跨屏拖拽：另一台 Mac 位于本机屏幕的上方")
        case .bottom: String(localized: "下方", comment: "跨屏拖拽：另一台 Mac 位于本机屏幕的下方")
        }
    }

    private func edgeSymbol(_ edge: RemoteScreenEdge) -> String {
        switch edge {
        case .left: "arrow.left"
        case .right: "arrow.right"
        case .top: "arrow.up"
        case .bottom: "arrow.down"
        }
    }
}
#endif
