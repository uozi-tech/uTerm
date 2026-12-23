import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import uTerm

/// 照 Claude Code 的样子造一张图片缩略图的字节：同步输出里分块传 PNG、放一次虚拟放置，再用 24 位前景色带图片号写占位符。
enum KittyImageFixture {
    static let columns = 12, rows = 4

    private static let diacritics: [Unicode.Scalar] = [0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F, 0x0346, 0x034A,
                                                       0x034B, 0x034C].map { Unicode.Scalar($0)! }

    /// 纯色 RGBA 图。
    static func pixels(_ rgba: [UInt8], side: Int) -> Data { Data((0..<side * side).flatMap { _ in rgba }) }

    static func png(_ rgba: [UInt8], side: Int) -> Data {
        let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                            provider: CGDataProvider(data: pixels(rgba, side: side) as CFData)!, decode: nil, shouldInterpolate: false,
                            intent: .defaultIntent)!
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        precondition(CGImageDestinationFinalize(destination))
        return out as Data
    }

    static func transmit(png: Data, id: Int) -> String {
        var out = ""
        var rest = Substring(png.base64EncodedString()), first = true
        while !rest.isEmpty {
            let chunk = rest.prefix(4096)
            rest = rest.dropFirst(4096)
            let more = rest.isEmpty ? 0 : 1
            let head = first ? "a=T,U=1,q=2,f=100,i=\(id),c=\(columns),r=\(rows),p=1,m=\(more)" : "m=\(more),q=2"
            out += "\u{1B}_G\(head);\(chunk)\u{1B}\\"
            first = false
        }
        return out + "\u{1B}_Ga=p,U=1,q=2,i=\(id),c=\(columns),r=\(rows),p=1\u{1B}\\"
    }

    static func placeholders(id: Int, row: Int) -> String {
        var out = "\u{1B}[38;2;\(id >> 16 & 255);\(id >> 8 & 255);\(id & 255)m"
        for r in 0..<rows {
            out += "\u{1B}[\(row + r);4H"
            for c in 0..<columns {
                out.unicodeScalars.append(Unicode.Scalar(0x10EEEE)!)
                out.unicodeScalars.append(diacritics[r])
                out.unicodeScalars.append(diacritics[c])
            }
        }
        return out + "\u{1B}[m"
    }

    static func thumbnail(id: Int, row: Int, rgba: [UInt8] = [255, 0, 255, 255], side: Int = 96) -> String {
        "\u{1B}[?2026h" + transmit(png: png(rgba, side: side), id: id) + placeholders(id: id, row: row) + "\u{1B}[?2026l"
    }
}
