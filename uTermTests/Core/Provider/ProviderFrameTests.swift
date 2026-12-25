import CoreMedia
import CoreVideo
import VideoToolbox
import XCTest
@testable import uTerm

final class ProviderFrameTests: XCTestCase {
    func testHeaderIsSixteenBigEndianBytes() throws {
        let data = ProviderTestFixture.frame(type: 3, flags: 1, epoch: 0x0102, seq: 0x0A0B0C0D,
                                             capture: 1_791_813_337_231_632, payload: Data([9, 8, 7]))
        guard case .video(let header, let payload) = try ProviderFrame.parse(data) else { return XCTFail("应当是画面帧") }
        XCTAssertEqual(header, ProviderFrameHeader(type: 3, flags: 1, epoch: 0x0102, seq: 0x0A0B0C0D,
                                                   captureMicros: 1_791_813_337_231_632))
        XCTAssertTrue(header.isKeyframe)
        XCTAssertEqual(payload, Data([9, 8, 7]))
        XCTAssertEqual(data.count, ProviderFrameHeader.size + 3)
    }

    func testControlFramesAndWhatCannotBeParsed() throws {
        XCTAssertEqual(try ProviderFrame.parse(ProviderTestFixture.jsonFrame(
            type: 1, ["protocol": 1, "version": "1.0.0", "codecs": ["hevc"]])), .hello(codecs: ["hevc"]))
        XCTAssertEqual(try ProviderFrame.parse(ProviderTestFixture.jsonFrame(type: 7, ["id": 4, "us": 1_791_813_337_000_000])),
                       .pong(id: 4, serverMicros: 1_791_813_337_000_000))
        XCTAssertEqual(try ProviderFrame.parse(ProviderTestFixture.jsonFrame(type: 5, ["sent": 3])),
                       .stats(ProviderStreamStats()))
        let statsWithSystem = try ProviderFrame.parse(ProviderTestFixture.jsonFrame(type: 5, [
            "encodeMsP50": 1.8, "guestMsP50": 3.4,
            "system": [
                "cpu": 0.42, "cores": 8, "load": 2.5,
                "memoryUsed": 8_589_934_592, "memoryTotal": 17_179_869_184,
                "diskAvailable": 107_374_182_400, "diskTotal": 536_870_912_000,
                "uptime": 3600,
            ],
        ]))
        guard case .stats(let parsedStats) = statsWithSystem else { return XCTFail("应当是统计帧") }
        XCTAssertEqual(parsedStats.encodeMsP50, 1.8)
        XCTAssertEqual(parsedStats.guestMsP50, 3.4)
        XCTAssertEqual(parsedStats.system?.cores, 8)
        XCTAssertEqual(parsedStats.system?.cpu ?? -1, 0.42, accuracy: 0.001)
        XCTAssertEqual(parsedStats.system?.memoryTotal, 17_179_869_184)
        XCTAssertEqual(parsedStats.system?.uptime, 3600)
        // 格式异常的 system 子字段不连累整帧解析。
        let malformedSystem = try ProviderFrame.parse(ProviderTestFixture.jsonFrame(type: 5, [
            "encodeMsP50": 2.0, "system": ["cpu": "bad"],
        ]))
        guard case .stats(let partialStats) = malformedSystem else { return XCTFail("应当容错解出统计帧") }
        XCTAssertEqual(partialStats.encodeMsP50, 2.0)
        XCTAssertNil(partialStats.system)
        XCTAssertEqual(try ProviderFrame.parse(ProviderTestFixture.frame(type: 42)), .unknown(42), "不认识的帧类型忽略")
        XCTAssertEqual(try ProviderFrame.parse(ProviderTestFixture.jsonFrame(type: 6, ["code": "helper_failed", "message": "x"])),
                       .error(ProviderStreamNotice(code: "helper_failed", message: "x", cause: nil, helperCode: nil)))

        guard case .config(let epoch, let config) = try ProviderFrame.parse(ProviderTestFixture.jsonFrame(type: 2, epoch: 3, [
            "codec": "hevc", "codecString": "hvc1.1.6.L93.B0", "description": "AQID", "codedWidth": 644, "codedHeight": 1398,
            "source": ["width": 1290, "height": 2796, "coordinateScale": 3], "maxFps": 60, "newField": true,
        ])) else { return XCTFail("应当是 config") }
        XCTAssertEqual(epoch, 3)
        XCTAssertEqual(config.displaySize, CGSize(width: 430, height: 932), "显示尺寸是源像素除以点像素比")

        XCTAssertThrowsError(try ProviderFrame.parse(Data(repeating: 0, count: 15))) {
            XCTAssertEqual($0 as? ProviderFrameError, .truncated)
        }
        XCTAssertThrowsError(try ProviderFrame.parse(ProviderTestFixture.frame(type: 2, payload: Data("not json".utf8)))) {
            XCTAssertEqual($0 as? ProviderFrameError, .malformedPayload)
        }
        XCTAssertThrowsError(try ProviderFrame.parse(Data(repeating: 0, count: ProviderProtocol.maxFrameBytes + 1))) {
            XCTAssertEqual($0 as? ProviderFrameError, .oversized)
        }
    }

    func testRecordsThatCannotBeUsedAreRefused() {
        XCTAssertThrowsError(try ProviderCodecRecord.parameterSets(codec: .hevc, record: Data([1, 2, 3])))
        XCTAssertThrowsError(try ProviderCodecRecord.parameterSets(codec: .h264, record: Data([2, 100, 0, 32, 0xFF, 0xE0, 0])))
        // 长度字节数写的是 2 而不是 4：解出来只会是花屏。
        XCTAssertThrowsError(try ProviderCodecRecord.parameterSets(
            codec: .h264, record: Data([1, 100, 0, 32, 0xFD, 0xE1, 0, 1, 0x67, 1, 0, 1, 0x68]))) {
            XCTAssertEqual($0 as? ProviderFrameError, .unsupportedRecord)
        }
        XCTAssertEqual(try ProviderCodecRecord.parameterSets(
            codec: .h264, record: Data([1, 100, 0, 32, 0xFF, 0xE1, 0, 1, 0x67, 1, 0, 1, 0x68])), [Data([0x67]), Data([0x68])])
    }

    // MARK: - 对着系统编码器产出的记录

    private func encode(_ encoder: RemoteVideoEncoder, _ image: CVPixelBuffer, nanos: UInt64, keyframe: Bool) throws -> RemoteEncodedFrame {
        let done = expectation(description: "encoded")
        nonisolated(unsafe) var output: Result<RemoteEncodedFrame, RemoteVideoEncoderError>?
        encoder.encode(image, presentationNanos: nanos, forceKeyframe: keyframe, refine: false) { result in
            output = result
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        return try XCTUnwrap(output).get()
    }

    /// 系统按参数集建出格式描述时自己写的那份 avcC / hvcC，和 Provider 从编码器的格式描述里取出来发给客户端的
    /// 是同一种东西、由同一段系统代码生成。
    private func systemRecord(codec: RemoteVideoCodec, parameterSets: [Data]) throws -> Data {
        let description = try RemoteVideoDecoder.formatDescription(codec: codec, parameterSets: parameterSets)
        let atoms = try XCTUnwrap(CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any])
        return try XCTUnwrap(atoms[codec == .hevc ? "hvcC" : "avcC"] as? Data)
    }

    private func roundTrip(codec: RemoteVideoCodec, width: Int, height: Int) throws {
        let encoder = try RemoteVideoEncoder(codec: codec, width: width, height: height, bitrate: 4_000_000, frameRate: 60)
        let decoder = RemoteVideoDecoder()
        var parameterSets: [Data] = []
        for seed in 1...5 {
            let encoded = try encode(encoder, RemoteDesktopFixture.makeFrame(width: width, height: height, seed: seed),
                                     nanos: UInt64(seed) * 16_000_000, keyframe: seed == 1)
            if encoded.isKeyframe {
                let record = try systemRecord(codec: codec, parameterSets: encoded.parameterSets)
                parameterSets = try ProviderCodecRecord.parameterSets(codec: codec, record: record)
                XCTAssertEqual(parameterSets, encoded.parameterSets, "\(codec) 从记录里取回的参数集与编码器给的一样")
            }
            // 经线上的帧头走一趟，再按客户端的路径解。
            let wire = ProviderTestFixture.frame(type: 3, flags: encoded.isKeyframe ? 1 : 0, epoch: 1, seq: UInt32(seed),
                                                 capture: UInt64(seed) * 16_000, payload: encoded.data)
            guard case .video(let header, let payload) = try ProviderFrame.parse(wire) else { return XCTFail("应当是画面帧") }
            let frame = ProviderVideoFrame(codec: codec, epoch: header.epoch, seq: header.seq, captureMicros: header.captureMicros,
                                           isKeyframe: header.isKeyframe, codedWidth: width, codedHeight: height,
                                           parameterSets: parameterSets, data: payload)
            let image = try decoder.decode(frame.decodable)
            XCTAssertEqual(CVPixelBufferGetWidth(image), width)
            XCTAssertEqual(CVPixelBufferGetHeight(image), height)
            let luma = RemoteDesktopFixture.blockLuma(image)
            for block in 0..<16 {
                XCTAssertEqual(luma[block], Double(RemoteDesktopFixture.lumaValue(block: block, seed: seed)), accuracy: 6,
                               "\(codec) 帧 \(seed) 色块 \(block)")
            }
        }
    }

    func testHEVCStreamDecodesThroughTheProviderPath() throws {
        try roundTrip(codec: .hevc, width: 644, height: 1398)
    }

    func testH264StreamDecodesThroughTheProviderPath() throws {
        try roundTrip(codec: .h264, width: 1280, height: 800)
    }

    // MARK: - 真机录下的样本（不进这个仓库）

    /// 把某个 Provider 的 `framed-ws-v1` 抓包（每条记录前有 4 字节大端长度）放进
    /// `NSTemporaryDirectory()/provider-samples/` 就会跑；没有就跳过。用它核对过一份真机的 HEVC 与 H.264 样本。
    func testRecordedSamplesDecodeWhenPresent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("provider-samples")
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "bin" }
        try XCTSkipIf(files.isEmpty, "没有样本：\(directory.path)")

        for file in files {
            var reader = RemoteByteReader(try Data(contentsOf: file))
            let decoder = RemoteVideoDecoder()
            var config: ProviderStreamConfig?
            var parameterSets: [Data] = []
            var decoded = 0
            while let length = try? reader.u32(), let record = try? reader.bytes(Int(length)) {
                switch try ProviderFrame.parse(record) {
                case .config(_, let next):
                    config = next
                    let codec = try XCTUnwrap(RemoteVideoCodec(rawValue: next.codec))
                    parameterSets = try ProviderCodecRecord.parameterSets(
                        codec: codec, record: try XCTUnwrap(Data(base64Encoded: next.description ?? "")))
                case .video(let header, let payload):
                    let config = try XCTUnwrap(config, "画面帧之前要有 config")
                    let frame = ProviderVideoFrame(
                        codec: try XCTUnwrap(RemoteVideoCodec(rawValue: config.codec)), epoch: header.epoch, seq: header.seq,
                        captureMicros: header.captureMicros, isKeyframe: header.isKeyframe, codedWidth: config.codedWidth,
                        codedHeight: config.codedHeight, parameterSets: parameterSets, data: payload)
                    let image = try decoder.decode(frame.decodable)
                    XCTAssertEqual(CVPixelBufferGetWidth(image), config.codedWidth, file.lastPathComponent)
                    XCTAssertEqual(CVPixelBufferGetHeight(image), config.codedHeight, file.lastPathComponent)
                    decoded += 1
                default:
                    break
                }
            }
            XCTAssertGreaterThan(decoded, 0, file.lastPathComponent)
            print("provider sample \(file.lastPathComponent): decoded \(decoded) frames")
        }
    }
}
