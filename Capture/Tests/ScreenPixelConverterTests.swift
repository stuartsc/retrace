import CoreGraphics
import Foundation
import Shared
import XCTest
@testable import Capture

/// The stored pixels must be exactly what one whole CoreGraphics draw gives.
final class ScreenPixelConverterTests: XCTestCase {
    private static let premultiplied = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    private static let skipped = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    private static let redacted = CGImageAlphaInfo.premultipliedLast.rawValue

    private struct Picture {
        let width: Int, height: Int, padding: Int
        let space: CGColorSpace
        let bitmapInfo: UInt32
        var bytes: Data
        var bytesPerRow: Int { width * 4 + padding }

        init(width: Int, height: Int, padding: Int, space: CGColorSpace, bitmapInfo: UInt32, opaque: Bool = true) {
            (self.width, self.height, self.padding, self.space, self.bitmapInfo) = (width, height, padding, space, bitmapInfo)
            var state: UInt64 = 88_172_645_463_325_252
            var filled = [UInt8](repeating: 0, count: (width * 4 + padding) * height)
            for row in 0..<height {
                for column in 0..<width {
                    state ^= state << 13; state ^= state >> 7; state ^= state << 17
                    let offset = row * (width * 4 + padding) + column * 4
                    let alpha = opaque ? 255 : Int(state >> 40 & 255)
                    for channel in 0..<3 { filled[offset + channel] = UInt8(Int(state >> (8 * channel) & 255) * alpha / 255) }
                    filled[offset + 3] = UInt8(alpha)
                }
            }
            bytes = Data(filled)
        }

        var image: CGImage {
            CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                    space: space, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                    provider: CGDataProvider(data: bytes as CFData)!, decode: nil, shouldInterpolate: true,
                    intent: .defaultIntent)!
        }

        func changing(rows: Range<Int>) -> Picture {
            var copy = self
            for row in rows {
                for column in 0..<width { copy.bytes[row * bytesPerRow + column * 4 + 1] ^= 0x15 }
            }
            return copy
        }
    }

    /// The conversion every earlier recording went through.
    private func wholeDraw(_ image: CGImage) -> Data {
        var pixels = [UInt8](repeating: 0, count: image.width * 4 * image.height)
        pixels.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                      bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: Self.premultiplied)!
                .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return Data(pixels)
    }

    private var spaces: [(String, CGColorSpace)] {
        [("sRGB", CGColorSpace(name: CGColorSpace.sRGB)!), ("Display P3", CGColorSpace(name: CGColorSpace.displayP3)!),
         ("Adobe RGB", CGColorSpace(name: CGColorSpace.adobeRGB1998)!), ("this display", CGDisplayCopyColorSpace(CGMainDisplayID()))]
    }

    func testEveryFrameMatchesAWholeDrawAcrossColourSpacesPaddingAndOddSizes() throws {
        for (name, space) in spaces {
            for layout in [Self.premultiplied, Self.skipped, Self.redacted] {
                for (width, height, padding) in [(333, 257, 60), (1, 1, 0), (7, 129, 4), (640, 64, 0), (641, 65, 28)] {
                    for opaque in [true, false] {
                        let label = "\(name) \(layout) \(width)x\(height)+\(padding) opaque=\(opaque)"
                        var converter = ScreenPixelConverter()
                        let first = Picture(width: width, height: height, padding: padding, space: space, bitmapInfo: layout, opaque: opaque)
                        let last = height - 1
                        // First frame, nothing changed, one row, a band edge, the last row, everything.
                        let frames = [first, first, first.changing(rows: 0..<1), first.changing(rows: min(63, last)..<min(65, height)),
                                      first.changing(rows: last..<height), first.changing(rows: 0..<height)]
                        for (index, picture) in frames.enumerated() {
                            let converted = try XCTUnwrap(converter.bgraData(from: picture.image), label)
                            XCTAssertTrue(converted == wholeDraw(picture.image), "\(label) frame \(index)")
                        }
                    }
                }
            }
        }
    }

    func testAnUnchangedScreenConvertsNothingAndSharesTheSameBytes() throws {
        var converter = ScreenPixelConverter()
        let picture = Picture(width: 320, height: 200, padding: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: Self.premultiplied)
        let first = try XCTUnwrap(converter.bgraData(from: picture.image))
        XCTAssertEqual(converter.lastConvertedRows, 200)
        var again = picture; again.bytes = Data(Array(picture.bytes))
        let second = try XCTUnwrap(converter.bgraData(from: again.image))
        XCTAssertEqual(converter.lastConvertedRows, 0)
        XCTAssertEqual(first.withUnsafeBytes { $0.baseAddress }, second.withUnsafeBytes { $0.baseAddress })
    }

    func testOnlyTheChangedPartIsConvertedAndEarlierFramesKeepTheirPixels() throws {
        var converter = ScreenPixelConverter()
        let picture = Picture(width: 320, height: 640, padding: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: Self.premultiplied)
        let first = try XCTUnwrap(converter.bgraData(from: picture.image))
        let before = wholeDraw(picture.image)
        let changed = picture.changing(rows: 100..<101)
        let second = try XCTUnwrap(converter.bgraData(from: changed.image))
        XCTAssertEqual(converter.lastConvertedRows, ScreenPixelConverter.bandRows)
        XCTAssertTrue(second == wholeDraw(changed.image))
        XCTAssertTrue(first == before, "a frame already handed on must never change")
    }

    func testAChangedDisplaySizeOrColourProfileStartsAgain() throws {
        var converter = ScreenPixelConverter()
        let p3 = Picture(width: 320, height: 200, padding: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: Self.premultiplied)
        let adobe = Picture(width: 320, height: 200, padding: 0, space: CGColorSpace(name: CGColorSpace.adobeRGB1998)!, bitmapInfo: Self.premultiplied)
        let taller = Picture(width: 320, height: 201, padding: 0, space: CGColorSpace(name: CGColorSpace.adobeRGB1998)!, bitmapInfo: Self.premultiplied)
        for picture in [p3, adobe, taller, p3] {
            XCTAssertTrue(try XCTUnwrap(converter.bgraData(from: picture.image)) == wholeDraw(picture.image))
            XCTAssertEqual(converter.lastConvertedRows, picture.height)
        }
        converter.reset()
        _ = converter.bgraData(from: p3.image)
        XCTAssertEqual(converter.lastConvertedRows, p3.height, "reset forgets the last screen")
    }

    /// Prints the processor time per main-screen frame, for the change log. No timing is asserted.
    func testProcessorTimePerFrame() throws {
        let (width, height) = (6_400, 3_600)
        let picture = Picture(width: width, height: height, padding: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: Self.premultiplied)
        func milliseconds(_ work: () -> Void) -> Double {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID); work()
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
        }
        var converter = ScreenPixelConverter()
        let old = milliseconds { _ = wholeDraw(picture.image) }
        let first = milliseconds { _ = converter.bgraData(from: picture.image) }
        let copy = Data(Array(picture.bytes))
        var again = picture; again.bytes = copy
        let same = milliseconds { _ = converter.bgraData(from: again.image) }
        let tenth = picture.changing(rows: 1_000..<1_360)
        let some = milliseconds { _ = converter.bgraData(from: tenth.image) }
        print(String(format: "ScreenPixelConverter ms: whole draw %.1f, first %.1f, unchanged %.1f, a tenth changed %.1f", old, first, same, some))
    }
}
