import Accelerate
import CoreVideo
import Foundation
import zlib

// One JSON command per line from the owning Rex viewer. The adapter is the
// sole writer to the pane while live, so text cannot split a Kitty transfer.
struct Command: Decodable {
    let op: String
    var viewport: Viewport?
    var chrome: String?
    var x, y: Double?
    var button: Int?
    var key, text: String?
}

// Rows and columns are 1-based in Rex and Kitty. Use the same cell rectangle for
// placement and hit testing, including any rounding to whole terminal cells.
struct Viewport: Equatable, Decodable {
    let columns: Int
    let rows: Int
    let top: Int
    let cw: Int
    let ch: Int

    func fit(_ size: CGSize) -> Placement? {
        guard (1...4096).contains(columns), (1...4096).contains(rows), (1...4096).contains(top),
              (1...1024).contains(cw), (1...1024).contains(ch),
              size.width > 0, size.height > 0 else { return nil }
        let scale = min(CGFloat(columns * cw) / size.width, CGFloat(rows * ch) / size.height)
        let width = min(columns, max(1, Int((size.width * scale / CGFloat(cw)).rounded())))
        let height = min(rows, max(1, Int((size.height * scale / CGFloat(ch)).rounded())))
        return Placement(column: 1 + (columns - width) / 2, row: top + (rows - height) / 2,
                         columns: width, rows: height, cw: cw, ch: ch)
    }
}

struct Placement: Equatable {
    let column, row, columns, rows, cw, ch: Int

    var pixels: CGRect {
        CGRect(x: (column - 1) * cw, y: (row - 1) * ch, width: columns * cw, height: rows * ch)
    }

    // Bound encoding and PTY traffic even on a large Retina display.
    func resolution(for size: CGSize) -> (width: Int, height: Int) {
        let scale = min(2, pixels.width / size.width, pixels.height / size.height,
                        1600 / size.width, 1200 / size.height)
        return (max(2, Int((size.width * scale).rounded())), max(2, Int((size.height * scale).rounded())))
    }

    func point(at point: CGPoint, in window: CGRect, clamp: Bool = false) -> CGPoint? {
        let rect = pixels
        guard clamp || rect.contains(point) else { return nil }
        let x = min(max(point.x - rect.minX, 0), rect.width - 0.5)
        let y = min(max(point.y - rect.minY, 0), rect.height - 0.5)
        return CGPoint(x: window.minX + x / rect.width * window.width,
                       y: window.minY + y / rect.height * window.height)
    }
}

enum Kitty {
    // Replacing an image by ID replaces its placements. Keep unrelated pane images intact.
    static let id = 718042
    static let remove = "\u{1b}_Ga=d,d=I,i=\(id),q=2;\u{1b}\\"

    static func transmission(_ rgb: Data, width: Int, height: Int, at target: Placement) -> Data? {
        guard !rgb.isEmpty else { return nil }
        var length = compressBound(uLong(rgb.count))
        var bytes = Data(count: Int(length))
        let status = rgb.withUnsafeBytes { source in
            bytes.withUnsafeMutableBytes { destination in
                compress2(destination.bindMemory(to: Bytef.self).baseAddress, &length,
                          source.bindMemory(to: Bytef.self).baseAddress, uLong(rgb.count), Z_BEST_SPEED)
            }
        }
        guard status == Z_OK else { return nil }
        bytes.count = Int(length)
        let payload = bytes.base64EncodedData()
        let esc = "\u{1b}"
        var result = Data("\(esc)7\(esc)[\(target.row);\(target.column)H".utf8)
        result.reserveCapacity(payload.count + payload.count / 100 + 180)
        // Direct transfer works for a phone client and through a remote Rex connection.
        var params = "a=T,f=24,o=z,t=d,s=\(width),v=\(height),i=\(id),p=1,c=\(target.columns),r=\(target.rows),C=1,"
        for offset in stride(from: 0, to: payload.count, by: 4096) {
            let end = min(offset + 4096, payload.count)
            result.append(contentsOf: "\(esc)_G\(params)q=2,m=\(end < payload.count ? 1 : 0);".utf8)
            result.append(payload[offset..<end])
            result.append(contentsOf: [27, 92])
            params = ""
        }
        result.append(contentsOf: [27, 56])
        return result
    }

    static func frame(_ image: CVPixelBuffer, at target: Placement) -> Data? {
        guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        guard let base = CVPixelBufferGetBaseAddress(image) else { return nil }
        var source = vImage_Buffer(data: base, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                   rowBytes: CVPixelBufferGetBytesPerRow(image))
        var rgb = Data(count: width * height * 3)
        let status = rgb.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var dest = vImage_Buffer(data: bytes.baseAddress, height: source.height, width: source.width,
                                     rowBytes: width * 3)
            return vImageConvert_BGRA8888toRGB888(&source, &dest, vImage_Flags(kvImageNoFlags))
        }
        guard status == kvImageNoError else { return nil }
        return transmission(rgb, width: width, height: height, at: target)
    }
}
