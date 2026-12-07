import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

nonisolated enum RemoteVideoDecodeError: Error, Equatable {
    /// 还没收到关键帧（或上一个关键帧之后解码出过错），P 帧没有参考，解了也是花屏。
    case needsKeyframe
    case formatDescription(OSStatus)
    case session(OSStatus)
    case decode(OSStatus)
    case noImage
}

/// 远程桌面视频硬解（`VTDecompressionSession`），同步解：调一次 `decode` 拿回一张解好的画面。
///
/// 同步解码是有意的：低延迟流没有 B 帧、不重排，解码器不需要攒帧；同步调用让「这一帧解完了」
/// 的时刻确定，背压确认（`RemoteDesktopAck`）就在这之后发。不是线程安全的，由调用方在一条串行队列上用。
nonisolated final class RemoteVideoDecoder {
    /// nil = 跟着码流走：10-bit（HEVC Main10）出 x420，8-bit 出 420v。
    private let outputPixelFormat: OSType?
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Data] = []
    /// 解码出过错之后，要等下一个关键帧才继续。
    private(set) var awaitingKeyframe = true

    /// - Parameter outputPixelFormat: 解出来的像素格式。默认 nil：按码流的位深出 4:2:0（`AVSampleBufferDisplayLayer`
    ///   直接吃，零拷贝）——Main10 出 10-bit 的 x420，否则 8-bit 的 420v。写死 8-bit 会把 Mac 发来的 10-bit 码流
    ///   在解码这一步截成 8-bit（真机反馈「看着还是 8-bit」，渐变出色带）。测试比对像素时传 BGRA。
    init(outputPixelFormat: OSType? = nil) {
        self.outputPixelFormat = outputPixelFormat
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        format = nil
        parameterSets = []
        awaitingKeyframe = true
    }

    /// 前面有帧没收到，参考链断了。在关键帧或 LTR 刷新帧之前不能再解：实测把参考断掉的 P 帧喂给 HEVC 硬解，
    /// 它会一直报错（-12909），连之后的 LTR 刷新帧也解不开，所以必须跳过，不能指望解码器自己报错再恢复。
    func markReferenceLost() {
        awaitingKeyframe = true
    }

    func decode(_ frame: RemoteDesktopFrame) throws -> CVPixelBuffer {
        if frame.isKeyframe {
            try prepare(for: frame)
        } else if session == nil || (awaitingKeyframe && !frame.flags.contains(.ltrRefresh)) {
            throw RemoteVideoDecodeError.needsKeyframe
        }
        guard let session, let format else { throw RemoteVideoDecodeError.needsKeyframe }
        do {
            let sample = try Self.sampleBuffer(frame.data, format: format)
            let result = DecodeResult()
            let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [],
                                                          infoFlagsOut: nil) { status, _, image, _, _ in
                result.status = status
                result.image = image
            }
            // 同步解码时回调在返回前就已执行；保险起见再等一次（不重排的流里这一步立即返回）。
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            guard status == noErr else { throw RemoteVideoDecodeError.decode(status) }
            guard result.status == noErr else { throw RemoteVideoDecodeError.decode(result.status) }
            guard let output = result.image else { throw RemoteVideoDecodeError.noImage }
            awaitingKeyframe = false
            return output
        } catch {
            awaitingKeyframe = true
            if Self.sessionIsGone(error) { dropSession() }
            throw error
        }
    }

    /// iOS 在 App 退到后台时会收走硬解会话，之后每次解码都报 `kVTInvalidSessionErr`。会话对象还在，
    /// `prepare` 见参数集没变就直接复用它——下一个关键帧照样失败，失败确认又让 Mac 补关键帧，循环下去画面
    /// 一直不出、链路上全是关键帧（白耗电）。报这个错就扔掉会话，下一个关键帧重建。
    static func sessionIsGone(_ error: Error) -> Bool {
        guard case RemoteVideoDecodeError.decode(let status) = error else { return false }
        return status == kVTInvalidSessionErr
    }

    private func dropSession() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        parameterSets = []
    }

    /// 关键帧：参数集变了（开流、Mac 换了分辨率）就重建格式描述；会话接不了新格式就重建会话。
    private func prepare(for frame: RemoteDesktopFrame) throws {
        if frame.parameterSets == parameterSets, session != nil { return }
        let description = try Self.formatDescription(codec: frame.codec, parameterSets: frame.parameterSets)
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: description) {
            format = description
            parameterSets = frame.parameterSets
            return
        }
        if let session {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        var attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: outputPixelFormat ?? Self.displayPixelFormat(for: description),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        #if os(iOS)
        attributes[kCVPixelBufferMetalCompatibilityKey] = true
        #endif
        let specification: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: description,
                                                  decoderSpecification: specification as CFDictionary,
                                                  imageBufferAttributes: attributes as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &created)
        guard status == noErr, let created else { throw RemoteVideoDecodeError.session(status) }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
        format = description
        parameterSets = frame.parameterSets
    }

    /// 显示用的输出格式：码流是 4:4:4 就出全色度（`'xf44'` / `'444f'`），否则出 4:2:0（`'x420'` / `'420v'`）；
    /// 10-bit 码流保持 10-bit，不在解码时截掉色度或位深精度。
    static func displayPixelFormat(for description: CMFormatDescription) -> OSType {
        let tenBit = bitDepth(of: description) > 8
        if chromaFormat(of: description) == 3 {
            return tenBit ? kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
                : kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
        }
        return tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    /// 码流的色度采样格式（ISO/IEC 14496-15 `hvcC` 第 16 字节低 2 位：1 = 4:2:0，2 = 4:2:2，3 = 4:4:4）。
    static func chromaFormat(of description: CMFormatDescription) -> Int {
        guard let atoms = CMFormatDescriptionGetExtension(
                  description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                  as? [String: Any],
              let hvcC = atoms["hvcC"] as? Data, hvcC.count > 16 else { return 1 }
        return Int(hvcC[hvcC.startIndex + 16] & 0x03)
    }

    /// 本机硬件解码器是否支持 HEVC Main 4:4:4 10-bit（或 8-bit）硬解。
    ///
    /// Apple Silicon Mac 全系支持 Main 4:4:4 10 硬解；iOS / iPadOS 按芯片代数不同动态探测一次并缓存。
    /// 必须传 `RequireHardwareAcceleratedVideoDecoder`：软解 4K60 4:4:4 会拉高发热与延迟，没有硬解就退回 10-bit 4:2:0。
    static let supportsHEVC444TenBitHardwareDecode: Bool = probeHEVC444HardwareDecode(tenBit: true)
    static let supportsHEVC444HardwareDecode: Bool = supportsHEVC444TenBitHardwareDecode || probeHEVC444HardwareDecode(tenBit: false)

    /// 用真实 64×64 HEVC RExt Main 4:4:4 10 / Main 4:4:4 参数集探测硬解能力。
    private static func probeHEVC444HardwareDecode(tenBit: Bool) -> Bool {
        let parameterSets: [Data] = tenBit ? hevcMain44410ProbeParameterSets : hevcMain444ProbeParameterSets
        guard let description = try? formatDescription(codec: .hevc, parameterSets: parameterSets) else { return false }
        let pixelFormat: OSType = tenBit
            ? kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
            : kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
        var attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        #if os(iOS)
        attributes[kCVPixelBufferMetalCompatibilityKey] = true
        #endif
        let specification: [CFString: Any] = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true,
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: description,
                                                  decoderSpecification: specification as CFDictionary,
                                                  imageBufferAttributes: attributes as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &created)
        guard status == noErr, let created else { return false }
        defer { VTDecompressionSessionInvalidate(created) }
        var hardwareRef: CFTypeRef?
        let copyStatus = withUnsafeMutablePointer(to: &hardwareRef) {
            VTSessionCopyProperty(created, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                  allocator: nil, valueOut: $0)
        }
        if copyStatus == noErr, let hardware = hardwareRef as? Bool {
            return hardware
        }
        return true
    }

    /// 64×64 HEVC Main 4:4:4 10（`profile_idc = 4, chroma_format_idc = 3, bit_depth = 10`）最小合法 VPS/SPS/PPS。
    private static let hevcMain44410ProbeParameterSets: [Data] = [
        Data([64, 1, 12, 3, 255, 255, 4, 8, 0, 0, 3, 0, 188, 8, 0, 0, 3, 0, 0, 123, 0, 0, 4, 48, 36]),
        Data([66, 1, 3, 4, 8, 0, 0, 3, 0, 188, 8, 0, 0, 3, 0, 0, 123, 0, 0, 144, 2, 132, 8, 56, 24, 118,
              196, 2, 29, 200, 164, 16, 92, 252, 39, 161, 125, 67, 122, 161, 253, 84, 17, 234, 168, 39, 213,
              84, 21, 234, 170, 130, 253, 85, 84, 25, 234, 170, 168, 55, 213, 85, 84, 29, 234, 170, 170, 131,
              253, 85, 85, 84, 8, 122, 170, 170, 170, 83, 112, 192, 208, 16, 63, 132, 2, 8]),
        Data([68, 1, 192, 114, 240, 91, 36]),
    ]

    /// 64×64 HEVC Main 4:4:4 8-bit（`profile_idc = 4, chroma_format_idc = 3, bit_depth = 8`）最小合法 VPS/SPS/PPS。
    private static let hevcMain444ProbeParameterSets: [Data] = [
        Data([64, 1, 12, 3, 255, 255, 4, 8, 0, 0, 3, 0, 188, 8, 0, 0, 3, 0, 0, 120, 149, 2, 64]),
        Data([66, 1, 3, 4, 8, 0, 0, 3, 0, 188, 8, 0, 0, 3, 0, 0, 120, 144, 2, 132, 8, 56, 24, 232,
              196, 2, 29, 200, 164, 16, 92, 252, 39, 161, 125, 67, 122, 161, 253, 84, 17, 234, 168, 39, 213,
              84, 21, 234, 170, 130, 253, 85, 84, 25, 234, 170, 168, 55, 213, 85, 84, 29, 234, 170, 170, 131,
              253, 85, 85, 84, 8, 122, 170, 170, 170, 83, 112, 192, 208, 16, 63, 132, 2, 8]),
        Data([68, 1, 192, 114, 240, 91, 36]),
    ]

    /// 码流的亮度位深。HEVC 读 hvcC 里的 bitDepthLumaMinus8（第 17 字节低 3 位）；读不到时看 profile 是不是
    /// Main10（第 1 字节低 5 位 = 2）。H.264 远控只用 8-bit。
    static func bitDepth(of description: CMFormatDescription) -> Int {
        if let bits = CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int, bits > 0 {
            return bits
        }
        guard let atoms = CMFormatDescriptionGetExtension(
                  description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                  as? [String: Any],
              let hvcC = atoms["hvcC"] as? Data, hvcC.count > 17 else { return 8 }
        let bytes = [UInt8](hvcC)
        let luma = Int(bytes[17] & 0x07) + 8
        if luma > 8 { return luma }
        return bytes[1] & 0x1F == 2 ? 10 : 8
    }

    /// 解码回调的落点（回调的闭包是 `@Sendable` 的，不能直接改局部变量）。
    private final class DecodeResult: @unchecked Sendable {
        var status: OSStatus = noErr
        var image: CVPixelBuffer?
    }

    static func formatDescription(codec: RemoteVideoCodec, parameterSets: [Data]) throws -> CMVideoFormatDescription {
        // 空的一段取不到 baseAddress（下面会强解包）：坏帧当解码失败处理，不能让 App 崩掉。
        guard !parameterSets.isEmpty, !parameterSets.contains(where: \.isEmpty) else {
            throw RemoteVideoDecodeError.formatDescription(-1)
        }
        // 指针只在闭包里有效：先把每段拷进连续内存，再一次性取指针数组。
        let buffers = parameterSets.map { [UInt8]($0) }
        var description: CMFormatDescription?
        let status: OSStatus = withPointers(buffers) { pointers, sizes in
            switch codec {
            case .hevc:
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: nil, parameterSetCount: buffers.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
            case .h264:
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: buffers.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else { throw RemoteVideoDecodeError.formatDescription(status) }
        return description
    }

    private static func withPointers<R>(_ buffers: [[UInt8]],
                                        _ body: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>) -> R) -> R {
        var pointers: [UnsafePointer<UInt8>] = []
        func recurse(_ index: Int) -> R {
            if index == buffers.count {
                let sizes = buffers.map(\.count)
                return pointers.withUnsafeBufferPointer { p in
                    sizes.withUnsafeBufferPointer { s in body(p.baseAddress!, s.baseAddress!) }
                }
            }
            return buffers[index].withUnsafeBufferPointer { buffer in
                pointers.append(buffer.baseAddress!)
                return recurse(index + 1)
            }
        }
        return recurse(0)
    }

    /// AVCC 码流 → 一个样本（拷进 CMBlockBuffer 自己的内存，`Data` 的生命周期不用操心）。
    static func sampleBuffer(_ data: Data, format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        guard !data.isEmpty else { throw RemoteVideoDecodeError.decode(-1) }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block)
        guard status == noErr, let block else { throw RemoteVideoDecodeError.decode(status) }
        status = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: data.count)
        }
        guard status == noErr else { throw RemoteVideoDecodeError.decode(status) }
        var sample: CMSampleBuffer?
        var size = data.count
        status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                           sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                           sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw RemoteVideoDecodeError.decode(status) }
        return sample
    }

    /// 解好的画面 → 给 `AVSampleBufferDisplayLayer` 的样本：带 `DisplayImmediately`，到了就显示，不排队等时间戳。
    static func displaySample(_ image: CVPixelBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                           formatDescriptionOut: &format) == noErr,
              let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}
