#if os(macOS)
import SwiftUI
import UDesignKit

/// Mac 远程桌面增强性能探针：
/// - 支持「紧凑胶囊 ↔ 展开实时仪表盘」一键切换，默认右上角偏下避开远端菜单栏。
/// - 支持在画布内自由拖拽定位（双击标题或点复位图标回默认位置），不抢占卡片外的画布键鼠事件。
/// - 实时绘制最近 60 秒的延迟（p50/p95）、帧率、带宽折线图，并呈现 RDMA QP0 RTT、QP1 帧直传 p95/峰值、
///   B1 GPU 差分 + B2 LZ4 综合带宽节省、像素格式（10-bit P3 / 8-bit BGRA / HEVC 4:4:4）与健康计数。
struct RemoteDesktopMacPerformanceHUD: View {
    let session: RemoteDesktopSession
    let client: RemoteMacClient
    let canvasSize: CGSize
    @Binding var isExpanded: Bool
    let onClose: () -> Void

    @State private var dragOffset: CGSize = .zero
    @State private var activeDrag: CGSize = .zero

    private var stats: RemoteDesktopReceiverStats.Snapshot { session.stats }
    private var history: [RemoteDesktopPerformanceSample] { session.performanceHistory }
    private var isRDMA: Bool { session.isUsingRDMA }
    private var linkGbps: Int? { client.rdmaLinkGbps }

    private var totalOffset: CGSize {
        let raw = CGSize(width: dragOffset.width + activeDrag.width,
                         height: dragOffset.height + activeDrag.height)
        return clampedOffset(raw)
    }

    private var isMoved: Bool {
        abs(dragOffset.width) > 4 || abs(dragOffset.height) > 4
    }

    var body: some View {
        Group {
            if isExpanded {
                expandedCard
            } else {
                compactPill
            }
        }
        .offset(totalOffset)
        .padding(.top, 34)
        .padding(.trailing, 12)
        .padding(.leading, 12)
        .padding(.bottom, 12)
        .animation(.snappy(duration: 0.2), value: isExpanded)
    }

    // MARK: - 紧凑胶囊

    private var compactPill: some View {
        let items = session.statItems
        return HStack(alignment: .center, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 11) {
                ForEach(items) { item in
                    if item.kind == .rdma {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Image(systemName: "bolt.horizontal.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(UD.success)
                            Text(verbatim: item.value)
                                .font(UD.font(10.5, weight: .semibold))
                                .foregroundStyle(UD.success)
                        }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            if !item.label.isEmpty {
                                Text(verbatim: item.label)
                                    .font(UD.font(10.5))
                                    .foregroundStyle(.white.opacity(0.65))
                            }
                            Text(verbatim: item.value)
                                .font(UD.mono(11, weight: .medium))
                                .foregroundStyle(Self.levelColor(item.level))
                            if !item.unit.isEmpty {
                                Text(verbatim: item.unit)
                                    .font(UD.mono(10))
                                    .foregroundStyle(.white.opacity(0.62))
                            }
                            if let detail = item.detail {
                                Text(verbatim: detail)
                                    .font(UD.mono(10))
                                    .foregroundStyle(.white.opacity(0.5))
                                    .padding(.leading, 2)
                            }
                        }
                    }
                }
            }
            MiniSparkline(values: history.map(\.fps),
                          color: isRDMA ? UD.success : UD.accent,
                          floorZero: true)
                .frame(width: 34, height: 13)
            Button {
                isExpanded = true
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 18, height: 18)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.udPlain)
            .help(String(localized: "展开性能探针"))
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.leading, 11)
        .padding(.trailing, 7)
        .padding(.vertical, 5)
        .background {
            Capsule()
                .fill(Color.black.opacity(0.80))
                .overlay { Capsule().strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
        }
        .gesture(dragGesture)
        .onTapGesture(count: 2) { resetPosition() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(RemoteDesktopStat.spokenText(items))
    }

    // MARK: - 展开专业探针卡片

    private var expandedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection
            kpiGrid
            chartsSection
            pipelineSection
            footerSection
        }
        .padding(12)
        .frame(width: 356)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: NSColor(calibratedWhite: 0.06, alpha: 0.86)))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.15), lineWidth: 0.6)
                }
                .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
        }
        .gesture(dragGesture)
    }

    // MARK: 顶栏（传输链路 + 管线规格 + 操控按钮）

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                transportPill
                if let modeTag = streamModeLabel {
                    Text(verbatim: modeTag)
                        .font(UD.font(10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.08), in: Capsule())
                }
                Spacer(minLength: 4)
                if isMoved {
                    hudIconButton("arrow.uturn.backward", help: String(localized: "恢复探针默认位置")) {
                        resetPosition()
                    }
                }
                hudIconButton("chevron.up", help: String(localized: "收起为单行胶囊")) {
                    isExpanded = false
                }
                hudIconButton("xmark", help: String(localized: "隐藏性能探针"), action: onClose)
            }
            Text(verbatim: pipelineSpecSummary)
                .font(UD.mono(10.5))
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { resetPosition() }
    }

    private var transportPill: some View {
        let color = transportColor
        return HStack(spacing: 4) {
            Image(systemName: isRDMA ? "bolt.horizontal.fill" : "network")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(color)
            Text(verbatim: transportTitle)
                .font(UD.font(11, weight: .semibold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background {
            Capsule()
                .fill(color.opacity(0.16))
                .overlay { Capsule().strokeBorder(color.opacity(0.32), lineWidth: 0.5) }
        }
    }

    private func hudIconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.72))
                .frame(width: 20, height: 20)
                .background(Color.white.opacity(0.08), in: Circle())
        }
        .buttonStyle(.udPlain)
        .help(help)
    }

    // MARK: 四宫格核心读数

    private var kpiGrid: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)
        return LazyVGrid(columns: columns, spacing: 6) {
            kpiTile(
                label: String(localized: "端到端延迟"),
                value: latencyValueText,
                unit: session.latency == nil ? "" : "ms",
                subtext: latencySubtext,
                color: latencyColor
            )
            kpiTile(
                label: String(localized: "链路往返"),
                value: networkKPI.value,
                unit: networkKPI.unit,
                subtext: networkKPI.subtext,
                color: networkKPI.color
            )
            kpiTile(
                label: String(localized: "实时帧率"),
                value: String(format: "%.0f", stats.framesPerSecond),
                unit: "fps",
                subtext: fpsSubtext,
                color: .white.opacity(0.95)
            )
            kpiTile(
                label: String(localized: "实时吞吐"),
                value: bitrateKPI.value,
                unit: bitrateKPI.unit,
                subtext: bitrateKPI.subtext,
                color: .white.opacity(0.95)
            )
        }
    }

    private func kpiTile(label: String, value: String, unit: String, subtext: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label)
                .font(UD.font(9.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(verbatim: value)
                    .font(UD.mono(15, weight: .semibold))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if !unit.isEmpty {
                    Text(verbatim: unit)
                        .font(UD.mono(9.5))
                        .foregroundStyle(.white.opacity(0.58))
                        .lineLimit(1)
                }
            }
            Text(verbatim: subtext)
                .font(UD.mono(9.5))
                .foregroundStyle(.white.opacity(0.48))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(0.055))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                }
        }
    }

    // MARK: 60 秒实时趋势图

    private var chartsSection: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                sparklineCard(
                    title: String(localized: "延迟趋势"),
                    readout: latencyChartReadout,
                    primary: history.map { $0.hasLatency ? $0.latencyP50Millis : $0.transferMillis },
                    secondary: history.contains(where: \.hasLatency) ? history.map(\.latencyP95Millis) : nil,
                    color: latencyColor,
                    secondaryColor: UD.warning.opacity(0.65),
                    floorZero: true
                )
                sparklineCard(
                    title: String(localized: "帧率趋势"),
                    readout: fpsChartReadout,
                    primary: history.map(\.fps),
                    secondary: nil,
                    color: UD.success,
                    secondaryColor: nil,
                    floorZero: true
                )
            }
            sparklineCard(
                title: String(localized: "带宽趋势"),
                readout: bitrateChartReadout,
                primary: history.map(\.megabitsPerSecond),
                secondary: nil,
                color: UD.accent,
                secondaryColor: nil,
                floorZero: true,
                height: 30
            )
        }
    }

    private func sparklineCard(title: String, readout: String,
                               primary: [Double], secondary: [Double]?,
                               color: Color, secondaryColor: Color?,
                               floorZero: Bool, height: CGFloat = 28) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: title)
                    .font(UD.font(9.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.58))
                Spacer(minLength: 4)
                Text(verbatim: readout)
                    .font(UD.mono(9.5))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            SparklineGraph(primary: primary, secondary: secondary,
                           capacity: RemoteDesktopPerformanceSample.maxHistoryCount,
                           color: color, secondaryColor: secondaryColor,
                           floorZero: floorZero)
                .frame(height: height)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(0.045))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5)
                }
        }
    }

    // MARK: RDMA / 编码管线明细

    private var pipelineSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: isRDMA ? String(localized: "帧直传 (QP1)") : String(localized: "视频解码"))
                    .font(UD.font(10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                Spacer(minLength: 4)
                Text(verbatim: transferTimingSummary)
                    .font(UD.mono(10.5))
                    .foregroundStyle(stats.decodeMillis >= RemoteDesktopStat.decodeWarningMillis ? UD.warning : .white.opacity(0.9))
            }

            if isRDMA, stats.avgRawBytesPerFrame > 0, stats.avgWireBytesPerFrame > 0 {
                rdmaEfficiencyRow
            } else if !isRDMA {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: String(localized: "编码管线"))
                        .font(UD.font(10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                    Spacer(minLength: 4)
                    Text(verbatim: hevcPipelineDetail)
                        .font(UD.mono(10.5))
                        .foregroundStyle(.white.opacity(0.82))
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(0.045))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5)
                }
        }
    }

    private var rdmaEfficiencyRow: some View {
        let raw = stats.avgRawBytesPerFrame
        let wire = stats.avgWireBytesPerFrame
        let wireRatio = min(1.0, max(0.02, Double(wire) / Double(max(1, raw))))
        let savingsPct = Int(((stats.wireSavingsRatio ?? 0) * 100).rounded())
        let multiple = stats.effectiveReductionMultiple ?? 1.0
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: String(localized: "差分 + LZ4"))
                    .font(UD.font(10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                Spacer(minLength: 4)
                Text(verbatim: "\(Self.formatBytes(wire)) / \(Self.formatBytes(raw))")
                    .font(UD.mono(10.5))
                    .foregroundStyle(.white.opacity(0.86))
                if savingsPct > 0 {
                    Text(verbatim: String(localized: "省 \(savingsPct)% (\(String(format: "%.1f", multiple))×)"))
                        .font(UD.mono(10, weight: .semibold))
                        .foregroundStyle(UD.success)
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.10))
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [UD.success, UD.accent],
                                startPoint: .leading, endPoint: .trailing
                            )
                        )
                        .frame(width: max(4, geo.size.width * wireRatio))
                }
            }
            .frame(height: 4)
        }
    }

    // MARK: 底栏（健康计数 + 音频缓冲）

    private var footerSection: some View {
        let totalSkipped = stats.skippedFrames + stats.presentSkippedFrames
        return HStack(spacing: 10) {
            footerCounter(String(localized: "已收"), value: "\(stats.totalFrames)", color: .white.opacity(0.78))
            footerCounter(String(localized: "丢帧"), value: "\(stats.lostFrames)",
                          color: stats.lostFrames > 0 ? UD.danger : .white.opacity(0.55))
            footerCounter(String(localized: "跳帧"), value: "\(totalSkipped)",
                          color: totalSkipped > 0 ? UD.warning : .white.opacity(0.55))
            if stats.decodeFailures > 0 {
                footerCounter(String(localized: "失败"), value: "\(stats.decodeFailures)", color: UD.danger)
            }
            Spacer(minLength: 4)
            if session.isAudioOn {
                let a = session.audioStats
                Text(verbatim: String(localized: "声音 \(a.bufferedMillis) ms"))
                    .font(UD.mono(10))
                    .foregroundStyle(.white.opacity(0.62))
            } else {
                Text(verbatim: String(localized: "拖拽可移动"))
                    .font(UD.font(9.5))
                    .foregroundStyle(.white.opacity(0.38))
            }
        }
    }

    private func footerCounter(_ label: String, value: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Text(verbatim: label)
                .font(UD.font(10))
                .foregroundStyle(.white.opacity(0.48))
            Text(verbatim: value)
                .font(UD.mono(10, weight: .medium))
                .foregroundStyle(color)
        }
    }

    // MARK: 格式化与派生数据

    private var transportTitle: String {
        if isRDMA {
            return RemoteDesktopStat.rdmaBadgeText(linkGbps: linkGbps)
        }
        if let path = client.path {
            return session.info?.videoDatagrams == true ? "\(path.label) · UDP" : path.label
        }
        return String(localized: "远程视频")
    }

    private var transportColor: Color {
        if isRDMA { return UD.success }
        switch client.path {
        case .localNetwork, .customAddress: return UD.accent
        case .direct: return Color.cyan
        case .relay: return UD.warning
        case nil: return .white.opacity(0.85)
        }
    }

    private var streamModeLabel: String? {
        if session.isVirtualDisplay { return String(localized: "虚拟扩展屏") }
        if session.windowID != nil { return String(localized: "独立窗口") }
        return nil
    }

    private var pipelineSpecSummary: String {
        var parts: [String] = []
        let w = stats.pixelWidth > 0 ? stats.pixelWidth : (session.info?.streamWidth ?? 0)
        let h = stats.pixelHeight > 0 ? stats.pixelHeight : (session.info?.streamHeight ?? 0)
        if w > 0 && h > 0 { parts.append("\(w)×\(h)") }
        if let fmt = stats.pixelFormatLabel {
            parts.append(fmt)
        } else if !isRDMA, let info = session.info {
            let codecName = info.codec.rawValue.uppercased()
            parts.append(info.chroma444 == true ? "\(codecName) 4:4:4" : codecName)
        }
        if let maxFPS = session.info?.frameRate, maxFPS > 0 {
            parts.append("\(maxFPS) Hz")
        }
        if stats.usingMetalDirect {
            parts.append(stats.usingMetalLanczos ? "Metal Lanczos-3" : "Metal 1:1")
        } else {
            parts.append("AVSampleBuffer")
        }
        return parts.joined(separator: " · ")
    }

    private var latencyValueText: String {
        guard let latency = session.latency else { return "—" }
        return "\(latency.p50Millis)"
    }

    private var latencySubtext: String {
        guard let latency = session.latency else { return String(localized: "等待采样") }
        return "p95 \(latency.p95Millis) ms"
    }

    private var latencyColor: Color {
        guard let latency = session.latency else { return .white.opacity(0.9) }
        if latency.p50Millis >= RemoteDesktopStat.latencyPoorMillis { return UD.danger }
        if latency.p50Millis >= RemoteDesktopStat.latencyWarningMillis { return UD.warning }
        return isRDMA && latency.p50Millis <= 10 ? UD.success : .white.opacity(0.95)
    }

    private var networkKPI: (value: String, unit: String, subtext: String, color: Color) {
        if isRDMA, let us = client.rdmaRoundTripMicros, us > 0 {
            if us < 1000 {
                return ("\(us)", "µs", "QP0 RDMA", UD.success)
            }
            let ms = Double(us) / 1000.0
            let level: RemoteDesktopStat.Level = ms >= 200 ? .poor : ms >= 100 ? .warning : .normal
            return (String(format: "%.1f", ms), "ms", "QP0 RDMA", Self.levelColor(level))
        }
        if let ms = session.externalRoundTripMillis ?? client.roundTripMillis {
            let level: RemoteDesktopStat.Level = ms >= 200 ? .poor : ms >= 100 ? .warning : .normal
            return ("\(ms)", "ms", client.path?.label ?? String(localized: "控制链路"), Self.levelColor(level))
        }
        return ("—", "", String(localized: "测速中"), .white.opacity(0.6))
    }

    private var fpsSubtext: String {
        let peak = history.map(\.fps).max() ?? stats.framesPerSecond
        if peak >= 1 {
            return String(localized: "峰值 \(String(format: "%.0f", peak))")
        }
        if let cap = session.info?.frameRate, cap > 0 {
            return String(localized: "上限 \(cap) Hz")
        }
        return "—"
    }

    private var bitrateKPI: (value: String, unit: String, subtext: String) {
        let mbps = stats.megabitsPerSecond
        let value: String
        let unit: String
        if isRDMA, mbps >= 1000 {
            value = String(format: "%.2f", mbps / 1000.0)
            unit = "Gbps"
        } else {
            value = String(format: "%.1f", mbps)
            unit = "Mbps"
        }
        if isRDMA, let gbps = linkGbps, gbps > 0 {
            let pct = (mbps / (Double(gbps) * 1000.0)) * 100.0
            return (value, unit, String(localized: "占 \(String(format: "%.1f", pct))%"))
        }
        let peak = history.map(\.megabitsPerSecond).max() ?? mbps
        if isRDMA, peak >= 1000 {
            return (value, unit, String(localized: "峰值 \(String(format: "%.1f", peak / 1000.0))G"))
        }
        return (value, unit, String(localized: "峰值 \(String(format: "%.0f", peak))M"))
    }

    private var latencyChartReadout: String {
        if let latency = session.latency {
            let peakP95 = history.filter(\.hasLatency).map(\.latencyP95Millis).max() ?? Double(latency.p95Millis)
            return "\(latency.p50Millis) / \(Int(peakP95.rounded())) ms"
        }
        return String(format: "%.1f ms", stats.decodeMillis)
    }

    private var fpsChartReadout: String {
        let peak = history.map(\.fps).max() ?? stats.framesPerSecond
        return "\(String(format: "%.0f", stats.framesPerSecond)) / \(String(format: "%.0f", peak)) fps"
    }

    private var bitrateChartReadout: String {
        let peak = history.map(\.megabitsPerSecond).max() ?? stats.megabitsPerSecond
        return "\(Self.formatRate(stats.megabitsPerSecond, preferGbps: isRDMA)) · "
            + String(localized: "峰 \(Self.formatRate(peak, preferGbps: isRDMA))")
    }

    private var transferTimingSummary: String {
        String(localized: "均 \(String(format: "%.1f", stats.decodeMillis)) · p95 \(String(format: "%.1f", stats.decodeP95Millis)) · 峰 \(String(format: "%.1f", stats.decodeMaxMillis)) ms")
    }

    private var hevcPipelineDetail: String {
        let codec = session.info?.codec.rawValue.uppercased() ?? "HEVC"
        let chroma = session.info?.chroma444 == true ? "4:4:4" : "4:2:0"
        let transport = session.info?.videoDatagrams == true ? "UDP" : "TCP"
        return "\(codec) \(chroma) · \(transport)"
    }

    // MARK: 拖拽与位置限制

    /// 使用 `.global` 坐标系避免 `.offset(totalOffset)` 反过来移动 `.local` 手势原点引起的 60Hz 往返抖动。
    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                activeDrag = value.translation
            }
            .onEnded { value in
                dragOffset = clampedOffset(CGSize(
                    width: dragOffset.width + value.translation.width,
                    height: dragOffset.height + value.translation.height
                ))
                activeDrag = .zero
            }
    }

    private func resetPosition() {
        withAnimation(.snappy(duration: 0.22)) {
            dragOffset = .zero
            activeDrag = .zero
        }
    }

    private func clampedOffset(_ offset: CGSize) -> CGSize {
        guard canvasSize.width > 120, canvasSize.height > 120 else { return offset }
        let hudW: CGFloat = isExpanded ? 368 : 420
        let hudH: CGFloat = isExpanded ? 290 : 40
        // 锚点在 topTrailing：向左拖为负，最大左移到画布左边；向下拖为正，最大下移到画布底边。
        let minX = -max(0, canvasSize.width - min(hudW, canvasSize.width) - 24)
        let maxX: CGFloat = 0
        let minY: CGFloat = -24
        let maxY = max(0, canvasSize.height - min(hudH, canvasSize.height) - 48)
        return CGSize(
            width: min(maxX, max(minX, offset.width)),
            height: min(maxY, max(minY, offset.height))
        )
    }

    // MARK: 静态辅助

    private static func levelColor(_ level: RemoteDesktopStat.Level) -> Color {
        switch level {
        case .normal: return .white.opacity(0.94)
        case .warning: return UD.warning
        case .poor: return UD.danger
        }
    }

    nonisolated static func formatBytes(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
        }
        if bytes >= 1024 {
            return "\(bytes / 1024) KB"
        }
        return "\(bytes) B"
    }

    nonisolated static func formatRate(_ mbps: Double, preferGbps: Bool) -> String {
        if preferGbps, mbps >= 1000 {
            return String(format: "%.2f Gbps", mbps / 1000.0)
        }
        return String(format: "%.1f Mbps", mbps)
    }

    /// 始终保留完整时间窗长度（默认 60 秒）：刚连上样本不足时在左侧以 0 预填充，新数据从右缘平稳左移，不拉伸也不突变。
    nonisolated static func zeroPrefilledSeries(_ values: [Double], capacity: Int) -> [Double] {
        guard capacity > 0 else { return [] }
        if values.count >= capacity {
            return Array(values.suffix(capacity))
        }
        return Array(repeating: 0.0, count: capacity - values.count) + values
    }
}

// MARK: - 矢量实时折线图

private struct SparklineGraph: View {
    let primary: [Double]
    let secondary: [Double]?
    let capacity: Int
    let color: Color
    let secondaryColor: Color?
    let floorZero: Bool

    var body: some View {
        Canvas { context, size in
            guard size.width > 2, size.height > 2, capacity >= 2 else { return }
            let paddedPrimary = RemoteDesktopMacPerformanceHUD.zeroPrefilledSeries(primary, capacity: capacity)
            let paddedSecondary = secondary.map {
                RemoteDesktopMacPerformanceHUD.zeroPrefilledSeries($0, capacity: capacity)
            }

            let allValues = paddedPrimary + (paddedSecondary ?? [])
            let minVal = floorZero ? 0.0 : (allValues.min() ?? 0.0)
            let maxVal = max(minVal + 1.0, (allValues.max() ?? 1.0) * 1.12)
            let span = max(0.0001, maxVal - minVal)

            func point(at index: Int, value: Double) -> CGPoint {
                let x = size.width * CGFloat(index) / CGFloat(capacity - 1)
                let norm = min(1.0, max(0.0, (value - minVal) / span))
                let y = size.height - 1.5 - CGFloat(norm) * (size.height - 3.0)
                return CGPoint(x: x, y: y)
            }

            // 辅助淡虚线（如 p95 延迟）
            if let paddedSecondary, let secColor = secondaryColor {
                var secPath = Path()
                for (i, v) in paddedSecondary.enumerated() {
                    let p = point(at: i, value: v)
                    if i == 0 { secPath.move(to: p) } else { secPath.addLine(to: p) }
                }
                context.stroke(secPath, with: .color(secColor),
                               style: StrokeStyle(lineWidth: 1.0, lineCap: .round, lineJoin: .round, dash: [2.5, 2.5]))
            }

            // 主曲线 + 柔和垂直填充渐变
            var linePath = Path()
            var fillPath = Path()
            for (i, v) in paddedPrimary.enumerated() {
                let p = point(at: i, value: v)
                if i == 0 {
                    linePath.move(to: p)
                    fillPath.move(to: CGPoint(x: p.x, y: size.height))
                    fillPath.addLine(to: p)
                } else {
                    linePath.addLine(to: p)
                    fillPath.addLine(to: p)
                }
            }
            fillPath.addLine(to: CGPoint(x: size.width, y: size.height))
            fillPath.closeSubpath()

            let gradient = Gradient(colors: [color.opacity(0.28), color.opacity(0.0)])
            context.fill(fillPath,
                         with: .linearGradient(gradient,
                                               startPoint: CGPoint(x: 0, y: 0),
                                               endPoint: CGPoint(x: 0, y: size.height)))
            context.stroke(linePath, with: .color(color),
                           style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
        }
    }
}

private struct MiniSparkline: View {
    let values: [Double]
    let color: Color
    let floorZero: Bool

    var body: some View {
        SparklineGraph(primary: values, secondary: nil, capacity: 20,
                       color: color, secondaryColor: nil, floorZero: floorZero)
    }
}
#endif
