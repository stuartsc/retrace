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

    func testAnUnchangedScreenIsNotShrunkAgain() throws {
        var converter = ScreenPixelConverter()
        let small = Resolution(width: 192, height: 120), smaller = Resolution(width: 160, height: 100)
        let picture = Picture(width: 320, height: 200, padding: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: Self.premultiplied)
        func address(_ data: Data) -> UnsafeRawPointer? { data.withUnsafeBytes { $0.baseAddress } }
        let first = try XCTUnwrap(converter.bgraData(from: picture.image, size: small))
        XCTAssertEqual(first.count, 192 * 120 * 4)
        let firstBytes = Data(Array(first))
        var again = picture; again.bytes = Data(Array(picture.bytes))
        let second = try XCTUnwrap(converter.bgraData(from: again.image, size: small))
        XCTAssertEqual(address(first), address(second), "the same bytes, not a second scaling")

        let changed = try XCTUnwrap(converter.bgraData(from: picture.changing(rows: 100..<140).image, size: small))
        XCTAssertFalse(changed == first)
        XCTAssertTrue(first == firstBytes, "a frame already handed on must never change")
        var fresh = ScreenPixelConverter()
        XCTAssertTrue(changed == fresh.bgraData(from: picture.changing(rows: 100..<140).image, size: small), "the whole picture is shrunk, not only the changed rows")

        XCTAssertEqual(converter.bgraData(from: picture.changing(rows: 100..<140).image, size: smaller)?.count, 160 * 100 * 4)
        converter.reset()
        let afterReset = try XCTUnwrap(converter.bgraData(from: picture.image, size: small))
        XCTAssertNotEqual(address(afterReset), address(first), "reset forgets the shrunk picture too")
        XCTAssertTrue(afterReset == first)
    }

    func testAScreenWithinTheLimitKeepsItsExactBytes() throws {
        var converter = ScreenPixelConverter()
        let picture = Picture(width: 320, height: 200, padding: 28, space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: Self.premultiplied)
        XCTAssertTrue(converter.bgraData(from: picture.image, size: Resolution(width: 320, height: 200)) == wholeDraw(picture.image))
    }

    func testShrinkingKeepsFlatColourAndPositionRightToTheEdges() throws {
        // Left half one colour, right half another, in the display's own order of rows and channels.
        var picture = Picture(width: 640, height: 360, padding: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: Self.premultiplied)
        let left: [UInt8] = [200, 100, 50, 255], right: [UInt8] = [10, 20, 240, 255]
        picture.bytes = Data((0..<360).flatMap { row in (0..<640).flatMap { $0 < 320 && row < 180 ? left : right } })
        var converter = ScreenPixelConverter()
        let pixels = [UInt8](try XCTUnwrap(converter.bgraData(from: picture.image, size: Resolution(width: 384, height: 216))))
        for (x, y, expected) in [(0, 0, left), (180, 100, left), (0, 100, left), (383, 0, right), (383, 215, right), (0, 215, right), (200, 50, right), (50, 120, right)] {
            let at = (y * 384 + x) * 4
            for channel in 0..<4 {
                XCTAssertEqual(Int(pixels[at + channel]), Int(expected[channel]), accuracy: 1, "\(x),\(y) channel \(channel)")
            }
        }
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
        func allThreads(_ work: () -> Void) -> Double {
            let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID); work()
            return Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start) / 1e6
        }
        let shrinking = allThreads { _ = converter.bgraData(from: tenth.image, size: .uhd4K) }
        let shrunk = allThreads { _ = converter.bgraData(from: tenth.image, size: .uhd4K) }
        print(String(format: "ScreenPixelConverter to 3840x2160 ms: comparing and shrinking %.1f, unchanged %.1f", shrinking, shrunk))
        print(String(format: "ScreenPixelConverter ms: whole draw %.1f, first %.1f, unchanged %.1f, a tenth changed %.1f", old, first, same, some))
    }
}
