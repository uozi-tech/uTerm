import Compression
import CoreGraphics
import Foundation

/// 只看一扇窗口时，菜单、弹出面板伸出窗口外的那一块：主画面一个像素都不动，主控端在窗口外面另画一层。
///
/// 线上是「4 字节小端的头长 + JSON 头 + LZFSE 压过的 BGRA（预乘透明度）」。被控端编、主程序原样转给独立窗口的代理进程、
/// 代理进程解，三处用同一份。没有像素 = 都收起来了。
nonisolated struct RemotePopupOverlay: Equatable, Sendable {
    /// 最大边长（像素）。再大的是对端乱填的。
    static let maxDimension = 8192

    /// 这一块的位置大小（点，相对窗口左上角；在窗口左边、上面时是负的）。
    var frame: CGRect
    /// 窗口此刻多大（点）：主控端按比例换算。
    var windowSize: CGSize
    var pixelWidth: Int
    var pixelHeight: Int
    /// `pixelWidth × pixelHeight × 4` 字节。
    var pixels: Data

    static let gone = RemotePopupOverlay(frame: .zero, windowSize: .zero, pixelWidth: 0, pixelHeight: 0, pixels: Data())
    var isGone: Bool { pixels.isEmpty }

    private struct Header: Codable {
        var x, y, width, height, windowWidth, windowHeight: Double
        var pixelWidth, pixelHeight: Int
    }

    func encoded() -> Data {
        let header = (try? JSONEncoder().encode(Header(
            x: frame.minX, y: frame.minY, width: frame.width, height: frame.height,
            windowWidth: windowSize.width, windowHeight: windowSize.height,
            pixelWidth: pixelWidth, pixelHeight: pixelHeight))) ?? Data()
        var length = UInt32(header.count).littleEndian
        var data = withUnsafeBytes(of: &length) { Data($0) }
        data.append(header)
        guard !pixels.isEmpty else { return data }
        // 压不小（满是噪点）时给的缓冲也够放：LZFSE 最坏情况只多出很少的块头。
        var packed = Data(count: pixels.count + 64 * 1024)
        let count = packed.withUnsafeMutableBytes { target in
            pixels.withUnsafeBytes { source in
                compression_encode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, target.count,
                                          source.bindMemory(to: UInt8.self).baseAddress!, source.count, nil, COMPRESSION_LZFSE)
            }
        }
        data.append(packed.prefix(count))
        return data
    }

    init?(decoding data: Data) {
        guard data.count >= 4 else { return nil }
        let length = Int(data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
        guard length > 0, length <= 4096, data.count >= 4 + length,
              let header = try? JSONDecoder().decode(Header.self, from: data.dropFirst(4).prefix(length)) else { return nil }
        let packed = data.dropFirst(4 + length)
        if packed.isEmpty {
            self = .gone
            return
        }
        let numbers = [header.x, header.y, header.width, header.height, header.windowWidth, header.windowHeight]
        guard numbers.allSatisfy({ $0.isFinite && abs($0) < 100_000 }), header.width > 0, header.height > 0,
              header.windowWidth > 0, header.windowHeight > 0,
              (1...Self.maxDimension).contains(header.pixelWidth), (1...Self.maxDimension).contains(header.pixelHeight) else { return nil }
        let size = header.pixelWidth * header.pixelHeight * 4
        var pixels = Data(count: size)
        let written = pixels.withUnsafeMutableBytes { target in
            packed.withUnsafeBytes { source in
                compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, target.count,
                                          source.bindMemory(to: UInt8.self).baseAddress!, source.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard written == size else { return nil }
        self.init(frame: CGRect(x: header.x, y: header.y, width: header.width, height: header.height),
                  windowSize: CGSize(width: header.windowWidth, height: header.windowHeight),
                  pixelWidth: header.pixelWidth, pixelHeight: header.pixelHeight, pixels: pixels)
    }

    init(frame: CGRect, windowSize: CGSize, pixelWidth: Int, pixelHeight: Int, pixels: Data) {
        self.frame = frame
        self.windowSize = windowSize
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.pixels = pixels
    }
}
