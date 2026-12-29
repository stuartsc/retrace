import Accelerate
import CoreGraphics
import Foundation
import Shared

/// Turns a picture of the screen into the BGRA bytes that are stored.
///
/// A display hands over pixels in its own colour profile, so every pixel goes through
/// a colour conversion: about 300 ms of processor time for a 6400x3600 screen on an M1 Max. Most of a
/// screen is the same as it was at the last capture, so only the bands of rows that
/// changed are converted, and the rest is copied from the last result. The bytes are
/// identical to converting the whole picture.
struct ScreenPixelConverter {
    static let bandRows = 64

    private struct Last {
        let image: CGImage
        let source: CFData
        let converted: Data
        var shrunk: (size: Resolution, pixels: Data)?
    }

    private var last: Last?
    private(set) var lastConvertedRows = 0

    /// Forget the last screen, so its pixels are not kept once recording stops.
    mutating func reset() { last = nil }

    /// The picture at the size it is stored. An unchanged screen is not shrunk again.
    mutating func bgraData(from image: CGImage, size: Resolution) -> Data? {
        guard let converted = bgraData(from: image) else { return nil }
        if size.width == image.width, size.height == image.height { return converted }
        if let shrunk = last?.shrunk, shrunk.size == size { return shrunk.pixels }
        guard let pixels = Self.shrink(converted, width: image.width, height: image.height, to: size) else { return nil }
        last?.shrunk = (size, pixels)
        return pixels
    }

    mutating func bgraData(from image: CGImage) -> Data? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        // One copy of the picture: comparing and drawing must see the same bytes.
        guard image.bitsPerPixel == 32, image.bitsPerComponent == 8, !image.isMask, image.decode == nil,
              let source = image.dataProvider?.data, CFDataGetLength(source) >= image.bytesPerRow * height,
              let copy = Self.picture(like: image, source: source, rows: 0..<height) else {
            last = nil
            lastConvertedRows = height
            return Self.convert([(0..<height, image)], width: width, height: height, unchanged: nil)
        }

        let previous = last.flatMap { Self.sameLayout($0.image, copy) ? $0 : nil }
        let changed = previous.map { Self.changedRows(source, $0.source, bytesPerRow: image.bytesPerRow, height: height) } ?? [0..<height]
        lastConvertedRows = changed.reduce(0) { $0 + $1.count }
        if changed.isEmpty, let previous { return previous.converted }

        let pieces = changed.compactMap { rows in Self.picture(like: copy, source: source, rows: rows).map { (rows, $0) } }
        guard pieces.count == changed.count,
              let converted = Self.convert(pieces, width: width, height: height, unchanged: previous?.converted) else { return nil }
        last = Last(image: copy, source: source, converted: converted)
        return converted
    }

    private static func sameLayout(_ first: CGImage, _ second: CGImage) -> Bool {
        first.width == second.width && first.height == second.height && first.bytesPerRow == second.bytesPerRow &&
            first.bitmapInfo == second.bitmapInfo && first.renderingIntent == second.renderingIntent &&
            first.colorSpace == second.colorSpace
    }

    /// Whole bands that differ, with neighbours joined so each run is drawn once.
    private static func changedRows(_ new: CFData, _ old: CFData, bytesPerRow: Int, height: Int) -> [Range<Int>] {
        guard let newBytes = CFDataGetBytePtr(new), let oldBytes = CFDataGetBytePtr(old) else { return [0..<height] }
        return stride(from: 0, to: height, by: bandRows).reduce(into: []) { runs, start in
            let end = min(start + bandRows, height)
            guard memcmp(newBytes + start * bytesPerRow, oldBytes + start * bytesPerRow, (end - start) * bytesPerRow) != 0 else { return }
            if let run = runs.last, run.upperBound == start { runs[runs.count - 1] = run.lowerBound..<end } else { runs.append(start..<end) }
        }
    }

    /// Some rows of the copied bytes, described exactly as the display described them.
    private static func picture(like image: CGImage, source: CFData, rows: Range<Int>) -> CGImage? {
        guard let bytes = CFDataGetBytePtr(source), let space = image.colorSpace else { return nil }
        let retained = Unmanaged.passRetained(source)
        guard let provider = CGDataProvider(dataInfo: retained.toOpaque(), data: bytes + rows.lowerBound * image.bytesPerRow,
                                            size: rows.count * image.bytesPerRow,
                                            releaseData: { info, _, _ in info.map { Unmanaged<CFData>.fromOpaque($0).release() } }) else {
            retained.release()
            return nil
        }
        return CGImage(width: image.width, height: rows.count, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: image.bytesPerRow,
                       space: space, bitmapInfo: image.bitmapInfo, provider: provider, decode: nil,
                       shouldInterpolate: image.shouldInterpolate, intent: image.renderingIntent)
    }

    private static func shrink(_ pixels: Data, width: Int, height: Int, to size: Resolution) -> Data? {
        let bytesPerRow = size.width * 4
        let shrunk = UnsafeMutableRawPointer.allocate(byteCount: bytesPerRow * size.height, alignment: 64)
        let error = pixels.withUnsafeBytes { bytes in
            var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: width * 4)
            var target = vImage_Buffer(data: shrunk, height: vImagePixelCount(size.height),
                                       width: vImagePixelCount(size.width), rowBytes: bytesPerRow)
            // The order of the four channels makes no difference to scaling.
            return vImageScale_ARGB8888(&source, &target, nil, vImage_Flags(kvImageHighQualityResampling))
        }
        guard error == kvImageNoError else {
            shrunk.deallocate()
            return nil
        }
        return Data(bytesNoCopy: shrunk, count: bytesPerRow * size.height, deallocator: .free)
    }

    private static func convert(_ pieces: [(rows: Range<Int>, image: CGImage)], width: Int, height: Int, unchanged: Data?) -> Data? {
        let bytesPerRow = width * 4 // BGRA = 4 bytes per pixel
        let size = bytesPerRow * height
        // Draw into manually-owned memory rather than Swift Data's mutable storage.
        // Crash reports showed CoreGraphics aborting inside this draw during rapid
        // window-change captures; a stable raw buffer avoids Data storage movement.
        let pixels = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 64)
        if let unchanged, unchanged.count == size {
            unchanged.withUnsafeBytes { pixels.copyMemory(from: $0.baseAddress!, byteCount: size) }
        } else {
            pixels.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        }
        for (rows, image) in pieces {
            let start = pixels + rows.lowerBound * bytesPerRow
            // Drawing blends over what is there; a changed band starts empty, as a new picture does.
            if unchanged != nil { memset(start, 0, rows.count * bytesPerRow) }
            guard let context = CGContext(
                data: start, width: width, height: rows.count, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else {
                pixels.deallocate()
                return nil
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: rows.count))
        }
        return Data(bytesNoCopy: pixels, count: size, deallocator: .free)
    }
}
