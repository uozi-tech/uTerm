import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// 编码器吐出的一帧（AVCC 码流 + 关键帧时的参数集）。
nonisolated struct RemoteEncodedFrame: Sendable {
    var isKeyframe: Bool
    var parameterSets: [Data]
    var data: Data
    /// 这一帧是长期参考帧，手机确认后要交回 `acknowledgeLTR`。
    var ltrToken: UInt64? = nil
    /// 低延迟硬件编码器在样本附件中回报的真实帧平均 QP（`EncodedFrameAvgQP`）。
    var averageQP: Int? = nil
}

/// 把 VideoToolbox / CoreFoundation 的对象带进 `encodeQueue` 上的闭包。这些对象没标 `Sendable`，但交过去之后只在
/// `encodeQueue` 上用（VT 会话本身也允许跨线程调用），调用方不再碰它们。
nonisolated private struct EncodeQueueHandoff<Value>: @unchecked Sendable {
    let value: Value
}

nonisolated enum RemoteVideoEncoderError: Error, Equatable {
    case create(OSStatus)
    case encode(OSStatus)
    /// 码控为守住码率主动丢了这一帧（低延迟模式在码率吃紧时会这么做）。参考链没断，不需要关键帧。
    case dropped
    case noOutput
}

/// 远程桌面视频硬编（`VTCompressionSession`，低延迟码控）。
///
/// 参数依据调研 §3.3 的实测：
/// - `EnableLowLatencyRateControl`：单帧编码 p50 从 10–14 ms 降到 6 ms，码流小一半多；HEVC 在这台机器上也可用。
///   代价是**静默降成 4:2:0**（喂 4:4:4 也一样），所以采集直接要 4:2:0，不白费一次色彩转换。
/// - `RealTime`、不重排（没有 B 帧，编一帧出一帧）、无限 GOP（低延迟模式本身就是），关键帧只按需强制。
/// - 码率由 `RemoteRateController` 动态改；QP 上限由 `RemoteQualityCap` 动态改（低延迟码控自己选的 QP 偏高，
///   不压上限它不肯花码率）；静止精修时临时再压低 `MaxAllowedFrameQP`（只有低延迟模式认这个键）。
///
/// 旁路精修（`Purpose.still`）是另一个会话：普通码控、按画质（`stillQuality`）而不是码率编单帧关键帧。
/// 它不进主流的参考链，主流的码控也就不用为这一大帧还账（主流里精修时，之后 30 帧会被码控丢掉一半）。
///
/// 线程：`encode` 可在任意一条串行队列上调；完成回调在 VideoToolbox 自己的线程上。
nonisolated final class RemoteVideoEncoder: @unchecked Sendable {
    enum Purpose {
        /// 主流：低延迟码控，按码率。
        case stream
        /// 旁路精修：普通码控，按画质，每帧都是关键帧。
        case still
    }

    /// 旁路精修的画质。调研 §14 实测（2144×1206 真实桌面，10-bit）：0.75 → 234 KB、41.5 dB；
    /// 0.85 再大 60% 只多 0.5 dB。主流 10 Mbps 静止时是 36 dB。
    static let stillQuality = 0.75
    /// 精修帧的 QP 上限：越低越清楚、越大。28 在 1080p 桌面上一帧约百来 KB，肉眼看不出块效应。
    static let refineMaxQP = 28
    /// 平时不限 QP（H.264 / HEVC 的上限都是 51）。
    static let unrestrictedQP = 51

    let codec: RemoteVideoCodec
    let width: Int
    let height: Int
    /// 实际是否开上了低延迟码控（老机器不支持时退回普通模式）。
    let isLowLatency: Bool
    /// 实际是否开上了 HEVC 4:4:4 全色度编码（`'xf44'` / `'444f'`）。
    let chroma444: Bool
    /// 开上了长期参考帧（只有低延迟模式支持）。
    let usesLTR: Bool
    /// Apple Silicon `HEVC_Main10_AutoLevel` 低延迟码控按 Level 5.1 像素率（497,664,000 px/s）校验 `ExpectedFrameRate`：
    /// `2852×1604` 下写 `120`（548.9M px/s）会触发固件整帧全丢，钳在像素率上限内（如 `108`）时实送 120Hz 零丢帧。
    static let main10LowLatencyMaxPixelRate = 497_664_000
    private let clampMain10ExpectedFrameRate: Bool
    private let session: VTCompressionSession
    /// 独立硬编提交串行队列：`VTCompressionSessionEncodeFrame` 在硬件池忙时可能短暂等待数毫秒，隔离出 `link.queue` 后确保 120Hz 滚轮输入与 ACK 永远零阻塞。
    private let encodeQueue = DispatchQueue(label: "com.uozi.uTerm.remote.encode", qos: .userInteractive)
    private let lock = NSLock()
    private var acknowledgedLTR: [UInt64] = []
    /// 手机确认过至少一个长期参考帧。没有时不能要 LTR 刷新，见 `encode`。
    private var hasAcknowledgedLTR = false
    private var refineFramesInFlight = 0
    /// 旁路精修当前的画质（`Purpose.still` 才用）。
    private var stillQuality = RemoteVideoEncoder.stillQuality
    /// 主流平时的 QP 上限；精修帧编完恢复到它。
    private var streamMaxQP = RemoteVideoEncoder.unrestrictedQP

    private static let profileHEVCMain444: String = symbolString("kVTProfileLevel_HEVC_Main444_AutoLevel")
        ?? "HEVC_Main444_AutoLevel"
    private static let profileHEVCMain44410: String = symbolString("kVTProfileLevel_HEVC_Main44410_AutoLevel")
        ?? "HEVC_Main44410_AutoLevel"
    private static let sampleAttachmentAvgQP: String = symbolString("kVTSampleAttachmentKey_EncodedFrameAvgQP")
        ?? "EncodedFrameAvgQP"
    fileprivate static let propertyMaxEncoderPixelRate: String = symbolString("kVTCompressionPropertyKey_MaxEncoderPixelRate")
        ?? "MaxEncoderPixelRate"
    fileprivate static let propertyNumberOfCores: String = symbolString("kVTCompressionPropertyKey_NumberOfCores")
        ?? "NumberOfCores"
    fileprivate static let propertyOutputBitDepth: String = symbolString("kVTCompressionPropertyKey_OutputBitDepth")
        ?? "OutputBitDepth"

    /// HEVC 4:4:4 的 profile：10-bit 用 Main44410，8-bit 用 Main444。
    fileprivate static func profile444(tenBit: Bool) -> CFString {
        (tenBit ? profileHEVCMain44410 : profileHEVCMain444) as CFString
    }

    private static func symbolString(_ name: String) -> String? {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return sym.assumingMemoryBound(to: CFString.self).pointee as String
    }

    /// 本机硬件编码器在低延迟模式下是否支持 HEVC 4:4:4（Apple Silicon 支持 Full-Range `'xf44'` / `'444f'`）。
    static func supportsHEVC444HardwareEncode(tenBit: Bool) -> Bool {
        tenBit ? supportsMain44410Encode : supportsMain444Encode
    }

    private static let supportsMain44410Encode: Bool = probeHEVC444Encode(tenBit: true)
    private static let supportsMain444Encode: Bool = probeHEVC444Encode(tenBit: false)

    private static func probeHEVC444Encode(tenBit: Bool) -> Bool {
        var session: VTCompressionSession?
        guard create(codec: .hevc, width: 256, height: 256, lowLatency: true, session: &session) == noErr,
              let session else { return false }
        defer { VTCompressionSessionInvalidate(session) }
        return VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                                    value: profile444(tenBit: tenBit)) == noErr
    }

    /// 每个进程第一次用硬件编码器都要现连系统的编码服务，之后再建就快了：M5 Pro 上首次建低延迟会话 180–370 ms、
    /// 查能力 70–100 ms，第二次起各 1 ms 左右，换尺寸、闲 25 秒都不会重新变慢（2026-12-28 实测）。
    /// 所以先在后台把开流要用的几样各走一遍，编一小帧就放掉。每个进程只做一次，重复调等的是同一次。
    /// 返回用了多少毫秒；没编出来（没有硬件编码器）时为 nil。
    @discardableResult
    static func prewarm() async -> Int? { await warmed.value }

    private static let warmed = Task.detached(priority: .userInitiated) { () -> Int? in
        let started = DispatchTime.now().uptimeNanoseconds
        let encoded = await encodeWarmupFrame()
        _ = RemoteEncoderCapabilities.hardwareLimits(codec: .hevc, tenBit: true, chroma444: false)
        _ = supportsHEVC444HardwareEncode(tenBit: true)
        let millis = Int((DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000)
        AppLogger.notice("远程桌面：预热硬件编码器 \(encoded ? "完成" : "没成")，\(millis) ms", category: RemoteLog.category)
        return encoded ? millis : nil
    }

    private static func encodeWarmupFrame() async -> Bool {
        let width = 1280, height = 720
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer, let encoder = try? RemoteVideoEncoder(codec: .hevc, width: width, height: height, bitrate: 8_000_000,
                                                                frameRate: 60, tenBit: true, ltr: true) else { return false }
        let encoded = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = RemoteOnce(continuation)
            encoder.encode(buffer, presentationNanos: 1, forceKeyframe: true, refine: false) { result in
                if case .success = result { once.resume(true) } else { once.resume(false) }
            }
        }
        return withExtendedLifetime(encoder) { encoded }
    }

    /// - Parameter tenBit: HEVC Main10 / Main444 10。低延迟模式认它，编码耗时不变，同码率画质高 1.4–2.6 dB（调研 §14）。
    ///   H.264 没有 10-bit 硬编，忽略。
    /// - Parameter chroma444: HEVC 4:4:4 全色度（配合 Full-Range `'xf44'` / `'444f'` 输入表面，保留真正 `chroma_format_idc = 3`）。
    /// - Parameter ltr: 长期参考帧。丢帧时可以发一个只参考已确认帧的 P 帧恢复，比关键帧小 5–8 倍（调研 §15）。
    init(codec: RemoteVideoCodec, width: Int, height: Int, bitrate: Int, frameRate: Int, tenBit: Bool = false,
         chroma444: Bool = false, purpose: Purpose = .stream, ltr: Bool = false) throws {
        self.codec = codec
        self.width = width
        self.height = height
        var created: VTCompressionSession?
        var lowLatency = purpose == .stream
        var status = Self.create(codec: codec, width: width, height: height, lowLatency: lowLatency, session: &created)
        if status != noErr, lowLatency {
            lowLatency = false
            status = Self.create(codec: codec, width: width, height: height, lowLatency: false, session: &created)
        }
        guard status == noErr, let created else { throw RemoteVideoEncoderError.create(status) }
        session = created
        isLowLatency = lowLatency
        usesLTR = ltr && lowLatency
            && VTSessionSetProperty(created, key: kVTCompressionPropertyKey_EnableLTR, value: kCFBooleanTrue) == noErr
        var applied444 = false
        if chroma444, codec == .hevc {
            applied444 = VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel,
                                              value: Self.profile444(tenBit: tenBit)) == noErr
        }
        self.chroma444 = applied444
        let clampMain10 = lowLatency && !applied444 && tenBit && codec == .hevc
        self.clampMain10ExpectedFrameRate = clampMain10
        set(kVTCompressionPropertyKey_RealTime, (purpose == .stream ? kCFBooleanTrue : kCFBooleanFalse)!)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        let initialFrameRate = Self.effectiveExpectedFrameRate(frameRate, width: width, height: height,
                                                               clampMain10: clampMain10)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, initialFrameRate as CFNumber)
        if purpose == .stream {
            set(Self.propertyNumberOfCores as CFString, 4 as CFNumber)
        }
        if !applied444, tenBit, codec == .hevc {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main10_AutoLevel)
        }
        // 采集出的是 Display P3 码值（sRGB 曲线），按 709 矩阵转 YUV（见 `ScreenCaptureFrameSource`）。
        // 在码流里如实标出来，手机才按 P3 显示；标成 709 原色时饱和度约低 17%（调研 §14.3）。
        // 这几个值 VideoToolbox 会写进 VUI，解码输出原样带回。
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_P3_D65)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        if !lowLatency {
            // 普通模式下才需要自己关掉周期关键帧；低延迟模式本身是无限 GOP。
            set(kVTCompressionPropertyKey_MaxKeyFrameInterval, Int32.max as CFNumber)
        }
        switch purpose {
        case .stream: setBitrate(bitrate)
        case .still:
            set(kVTCompressionPropertyKey_Quality, Self.stillQuality as CFNumber)
            // 每帧都是关键帧：不留参考帧，会话占的显存 / 内存少一截（5K 虚拟屏上每张参考帧几十 MB）。
            set(kVTCompressionPropertyKey_AllowTemporalCompression, kCFBooleanFalse)
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    /// 收尾排在 `encodeQueue` 上、不等它：最后一个引用可能正是在 `encodeQueue` 或 VideoToolbox 的输出回调里放掉的，
    /// 在那里 `sync` 会自己等自己（或在回调里收尾自己的会话）。排着的编码先跑完，再完成余下的帧、作废会话。
    deinit {
        let handoff = EncodeQueueHandoff(value: session)
        encodeQueue.async {
            VTCompressionSessionCompleteFrames(handoff.value, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(handoff.value)
        }
    }

    private static func create(codec: RemoteVideoCodec, width: Int, height: Int, lowLatency: Bool,
                               session: inout VTCompressionSession?) -> OSStatus {
        var specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        if lowLatency {
            specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
        }
        return VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                          codecType: codec.codecType,
                                          encoderSpecification: specification as CFDictionary,
                                          imageBufferAttributes: nil, compressedDataAllocator: nil,
                                          outputCallback: nil, refcon: nil, compressionSessionOut: &session)
    }

    @discardableResult
    private func set(_ key: CFString, _ value: CFTypeRef) -> OSStatus {
        VTSessionSetProperty(session, key: key, value: value)
    }

    /// 建好之后改属性一律排在 `encodeQueue` 上，和编码调用保持先后顺序。
    private func setOnEncodeQueue(_ key: CFString, _ value: CFTypeRef) {
        let handoff = EncodeQueueHandoff(value: (session: session, key: key, value: value))
        encodeQueue.async { VTSessionSetProperty(handoff.value.session, key: handoff.value.key, value: handoff.value.value) }
    }

    /// 改目标码率（bit/s）。同时设峰值限制：1 秒内不超过 1.5 倍，防止一次画面突变吐出一大帧把链路塞住。
    func setBitrate(_ bitrate: Int) {
        setOnEncodeQueue(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
    }

    /// 旁路精修（`Purpose.still`）的画质：窄链路上降一档换一张发得完的（见 `RemoteDesktopStreamer.refineQuality`）。
    /// 跟上次一样就不写。
    func setStillQuality(_ quality: Double) {
        lock.lock()
        let changed = stillQuality != quality
        stillQuality = quality
        lock.unlock()
        if changed { setOnEncodeQueue(kVTCompressionPropertyKey_Quality, quality as CFNumber) }
    }

    static func effectiveExpectedFrameRate(_ frameRate: Int, width: Int, height: Int, clampMain10: Bool) -> Int {
        let positive = max(1, frameRate)
        guard clampMain10 else { return positive }
        // 编码器按 16 对齐后的尺寸算，而且到线就算超：3840×2160@60 正好等于上限，整帧全丢、看的那端一直没画面；
        // 2852×1604 按裸尺寸算能写 108，实际只能写 107（2026-12-17 M3 Ultra、M5 Pro 实测）。
        let pixels = max(1, ((width + 15) & ~15) * ((height + 15) & ~15))
        let cap = max(30, (main10LowLatencyMaxPixelRate - 1) / pixels)
        return min(positive, cap)
    }

    func setFrameRate(_ frameRate: Int) {
        let clamped = Self.effectiveExpectedFrameRate(frameRate, width: width, height: height,
                                                      clampMain10: clampMain10ExpectedFrameRate)
        setOnEncodeQueue(kVTCompressionPropertyKey_ExpectedFrameRate, clamped as CFNumber)
    }

    /// 主流的 QP 上限。精修帧在编时先记下，等它编完再生效。
    func setMaxQP(_ qp: Int) {
        lock.lock()
        streamMaxQP = qp
        let apply = refineFramesInFlight == 0
        lock.unlock()
        // 放开写 51；写 nil 清属性不管用，上限照旧生效。
        if apply { setOnEncodeQueue(kVTCompressionPropertyKey_MaxAllowedFrameQP, qp as CFNumber) }
    }

    /// 手机解出了这个长期参考帧。下一次编码时告诉编码器（双路确认幂等去重）。
    func acknowledgeLTR(_ token: UInt64) {
        lock.lock()
        if !acknowledgedLTR.contains(token) {
            acknowledgedLTR.append(token)
        }
        hasAcknowledgedLTR = true
        lock.unlock()
    }

    /// 编一帧。`refine` = 静止精修：这一帧临时放开画质（压低 QP 上限），编完恢复。
    /// `forceLTRRefresh` = 只参考已确认的长期参考帧。一个都没确认时直接改要关键帧：VideoToolbox 虽然也出关键帧，
    /// 但之后的每一帧都跟关键帧一样大（实测 3024×1964 只变 4% 的画面，普通帧 182–307 KB，正常 2–10 KB），
    /// 窄链路上一帧接一帧收不齐、再要刷新，就此卡死（2026-11-08 mini：刚连上第一帧丢了）。
    func encode(_ image: CVPixelBuffer, presentationNanos: UInt64, forceKeyframe: Bool, forceLTRRefresh: Bool = false,
                refine: Bool,
                completion: @escaping @Sendable (Result<RemoteEncodedFrame, RemoteVideoEncoderError>) -> Void) {
        var options: [CFString: Any] = [:]
        var forceKeyframe = forceKeyframe
        if usesLTR {
            lock.lock()
            let acknowledged = acknowledgedLTR
            acknowledgedLTR = []
            let canRefresh = hasAcknowledgedLTR
            lock.unlock()
            if forceLTRRefresh, !canRefresh { forceKeyframe = true }
            if !acknowledged.isEmpty {
                options[kVTEncodeFrameOptionKey_AcknowledgedLTRTokens] = acknowledged.map { $0 as NSNumber } as CFArray
            }
            if forceLTRRefresh, !forceKeyframe { options[kVTEncodeFrameOptionKey_ForceLTRRefresh] = kCFBooleanTrue }
        }
        if forceKeyframe { options[kVTEncodeFrameOptionKey_ForceKeyFrame] = kCFBooleanTrue }
        let properties: CFDictionary? = options.isEmpty ? nil : options as CFDictionary
        let pts = CMTime(value: CMTimeValue(presentationNanos), timescale: 1_000_000_000)
        let codec = self.codec
        let handoff = EncodeQueueHandoff(value: (session: session, image: image, properties: properties))
        let refineQP: Int?
        if refine {
            lock.lock()
            refineFramesInFlight += 1
            refineQP = min(Self.refineMaxQP, streamMaxQP)
            lock.unlock()
        } else {
            refineQP = nil
        }
        encodeQueue.async { [weak self] in
            let (session, image, properties) = handoff.value
            if let refineQP {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: refineQP as CFNumber)
            }
            let status = VTCompressionSessionEncodeFrame(session, imageBuffer: image, presentationTimeStamp: pts,
                                                         duration: .invalid, frameProperties: properties,
                                                         infoFlagsOut: nil) { [weak self] status, flags, sample in
                if refine { self?.refineFinished() }
                guard status == noErr else {
                    completion(.failure(.encode(status)))
                    return
                }
                if sample == nil, flags.contains(.frameDropped) {
                    completion(.failure(.dropped))
                    return
                }
                guard let sample, let frame = Self.extract(sample, codec: codec) else {
                    completion(.failure(.noOutput))
                    return
                }
                completion(.success(frame))
            }
            if status != noErr {
                if refine { self?.refineFinished() }
                completion(.failure(.encode(status)))
            }
        }
    }

    private func refineFinished() {
        lock.lock()
        refineFramesInFlight -= 1
        let restore = refineFramesInFlight == 0
        let qp = streamMaxQP
        lock.unlock()
        if restore { setOnEncodeQueue(kVTCompressionPropertyKey_MaxAllowedFrameQP, qp as CFNumber) }
    }

    /// 从编码输出里取出 AVCC 码流；关键帧再带上参数集（解码端靠它建格式描述）。
    static func extract(_ sample: CMSampleBuffer, codec: RemoteVideoCodec) -> RemoteEncodedFrame? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return nil }
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { return nil }
        var isKeyframe = true
        var ltrToken: UInt64?
        var averageQP: Int?
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            if let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool { isKeyframe = !notSync }
            if let token = first[kVTSampleAttachmentKey_RequireLTRAcknowledgementToken] as? NSNumber {
                ltrToken = token.uint64Value
            }
            if let qp = first[sampleAttachmentAvgQP as CFString] as? NSNumber {
                averageQP = qp.intValue
            }
        }
        var parameterSets: [Data] = []
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sample) {
            parameterSets = Self.parameterSets(format, codec: codec)
            if parameterSets.isEmpty { return nil }
        }
        return RemoteEncodedFrame(isKeyframe: isKeyframe, parameterSets: parameterSets, data: data,
                                  ltrToken: ltrToken, averageQP: averageQP)
    }

    static func parameterSets(_ format: CMFormatDescription, codec: RemoteVideoCodec) -> [Data] {
        var count = 0
        var status: OSStatus
        switch codec {
        case .hevc:
            status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                                        parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                                        nalUnitHeaderLengthOut: nil)
        case .h264:
            status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                                        parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                                        nalUnitHeaderLengthOut: nil)
        }
        guard status == noErr, count > 0 else { return [] }
        var sets: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            switch codec {
            case .hevc:
                status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index,
                                                                            parameterSetPointerOut: &pointer,
                                                                            parameterSetSizeOut: &size,
                                                                            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            case .h264:
                status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                                                                            parameterSetPointerOut: &pointer,
                                                                            parameterSetSizeOut: &size,
                                                                            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            }
            guard status == noErr, let pointer, size > 0 else { return [] }
            sets.append(Data(bytes: pointer, count: size))
        }
        return sets
    }
}

/// 硬件视频编码引擎的像素吞吐上限与核心数探测（对应 Apple `ScreensharingAgent` 的 `GetHEVCEncoderMaxSupportedFrameRate`）。
///
/// 在基础硬编会话上读取 `MaxEncoderPixelRate`（如 Apple Silicon 单核媒体引擎为 497,664,000 px/s，即 4K60 / 1440p120）与
/// `NumberOfCores`，结合主控端屏幕刷新率（ProMotion 120 Hz / 普通 60 Hz）和当前流分辨率协商安全满帧率：
/// - 分辨率在硬件 120 fps 吞吐预算内（如 2144×1206、折叠屏单屏、紧凑远程窗口）且主控端是 ProMotion 时放行 120 fps；
/// - 4K / 5K 全屏超预算时自动收回到 60 fps（多路并发争用单核媒体引擎超限时进一步退到 30 fps），防止硬编队列积压涨延迟。
nonisolated enum RemoteEncoderCapabilities {
    struct HardwareLimits: Equatable, Sendable {
        var maxPixelRate: Int64
        var cores: Int
    }

    /// `AppleVideoEncoder`（`ave.hevc`）在 `VTSessionCopyProperty` 中只公开 `NumberOfCores`，不公开 `MaxEncoderPixelRate`。
    /// 实测 Apple Silicon 单核硬编吞吐：
    /// - HEVC 4:4:4（10-bit `xf44` / 8-bit `444f`）：约 470–560 Mpx/s（`2852×1604` 120Hz 协商通过；单核 4K `3840×2160` 4:4:4 自动钳回 60Hz 防积压，双核 Max/Ultra 放行 120Hz）。
    /// - HEVC 4:2:0 / H.264：> 2,000 Mpx/s（4K/5K 120Hz 均游刃有余）。
    static let default444PixelRatePerCore: Int64 = 560_000_000
    static let default420PixelRatePerCore: Int64 = 2_000_000_000

    private struct CacheKey: Hashable {
        var codec: RemoteVideoCodec
        var tenBit: Bool
        var chroma444: Bool
    }

    private final class LimitsCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [CacheKey: HardwareLimits?] = [:]

        func lookup(_ key: CacheKey) -> HardwareLimits?? {
            lock.withLock { entries[key] }
        }

        func store(_ value: HardwareLimits?, for key: CacheKey) {
            lock.withLock { entries[key] = value }
        }
    }

    private static let cache = LimitsCache()

    static func hardwareLimits(codec: RemoteVideoCodec, tenBit: Bool, chroma444: Bool) -> HardwareLimits? {
        let key = CacheKey(codec: codec, tenBit: tenBit, chroma444: chroma444)
        if let cached = cache.lookup(key) {
            return cached
        }
        let probed = probeLimits(codec: codec, tenBit: tenBit, chroma444: chroma444)
        cache.store(probed, for: key)
        return probed
    }

    private static func probeLimits(codec: RemoteVideoCodec, tenBit: Bool, chroma444: Bool) -> HardwareLimits? {
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        var session: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: 1920, height: 1080, codecType: codec.codecType,
                                         encoderSpecification: specification as CFDictionary, imageBufferAttributes: nil,
                                         compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                         compressionSessionOut: &session) == noErr,
              let session else { return nil }
        defer { VTCompressionSessionInvalidate(session) }
        if codec == .hevc {
            if chroma444 {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                                     value: RemoteVideoEncoder.profile444(tenBit: tenBit))
            } else if tenBit {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                                     value: kVTProfileLevel_HEVC_Main10_AutoLevel)
            }
            let depth = tenBit ? 10 : 8
            VTSessionSetProperty(session, key: RemoteVideoEncoder.propertyOutputBitDepth as CFString, value: depth as CFNumber)
        }
        var coresRef: CFTypeRef?
        var cores = 1
        let coreStatus = withUnsafeMutablePointer(to: &coresRef) {
            VTSessionCopyProperty(session, key: RemoteVideoEncoder.propertyNumberOfCores as CFString,
                                  allocator: nil, valueOut: $0)
        }
        if coreStatus == noErr, let coresNumber = coresRef as? NSNumber, coresNumber.intValue > 0 {
            cores = coresNumber.intValue
        }
        var maxRateRef: CFTypeRef?
        let rateStatus = withUnsafeMutablePointer(to: &maxRateRef) {
            VTSessionCopyProperty(session, key: RemoteVideoEncoder.propertyMaxEncoderPixelRate as CFString,
                                  allocator: nil, valueOut: $0)
        }
        if rateStatus == noErr, let maxRateNumber = maxRateRef as? NSNumber, maxRateNumber.int64Value > 0 {
            return HardwareLimits(maxPixelRate: maxRateNumber.int64Value, cores: cores)
        }
        let perCore = (codec == .hevc && chroma444) ? default444PixelRatePerCore : default420PixelRatePerCore
        return HardwareLimits(maxPixelRate: Int64(cores) * perCore, cores: cores)
    }

    /// 纯规则：按流尺寸、主控端最高刷新率与硬件编码吞吐预算，给出协商后的满帧率（120 / 60 / 30）。
    static func negotiatedFrameRate(width: Int, height: Int, requestedMax: Int?,
                                    limits: HardwareLimits?, activeStreams: Int = 1) -> Int {
        let requested = min(120, max(30, requestedMax ?? 60))
        guard let limits, limits.maxPixelRate > 0 else { return min(requested, 60) }
        let effectiveRate = limits.cores <= 1 && activeStreams > 1
            ? limits.maxPixelRate / Int64(activeStreams) : limits.maxPixelRate
        let pixels = Int64(max(1, width * height))
        // Apple Silicon 单核媒体引擎（如 M4）名义 MaxEncoderPixelRate 为 497,664,000（4K60）：
        // Duo 全画布虚拟屏 2852×1844（5.26 Mpx）折合 94.6 fps，iPad Pro 2752×2064（5.68 Mpx）折合 87.6 fps；
        // 按 85 fps 门槛放行 Duo / iPad Pro 进入高刷档（M4 单核实测可跑 ~76–85 fps、Pro/Max 多核跑满 120 fps），同时把单核 4K（60.0）钳在 60Hz。
        if requested > 60, effectiveRate >= pixels * 85 { return 120 }
        if activeStreams > 1, effectiveRate < pixels * 45 { return 30 }
        return requested >= 60 ? 60 : 30
    }

    static func negotiatedFrameRate(codec: RemoteVideoCodec, width: Int, height: Int, tenBit: Bool, chroma444: Bool,
                                    requestedMax: Int?, activeStreams: Int = 1) -> Int {
        let limits = hardwareLimits(codec: codec, tenBit: tenBit, chroma444: chroma444)
        return negotiatedFrameRate(width: width, height: height, requestedMax: requestedMax,
                                   limits: limits, activeStreams: activeStreams)
    }
}
