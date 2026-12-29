import CoreGraphics
import Shared
import XCTest
@testable import Capture

/// A picture never has more dots than the screen can really show, and what was masked stays masked.
final class StoredPictureSizeTests: XCTestCase {
    private func size(_ width: Int, _ height: Int) -> Resolution { Resolution(width: width, height: height) }

    func testEveryScreenKeepsWhatItsPanelCanShow() {
        let fourK = size(3840, 2160), fiveK = size(5120, 2880), laptop = size(3024, 1964), fullHD = size(1920, 1080)
        let cases: [(picture: Resolution, panel: Resolution?, expected: Resolution)] = [
            // Drawn larger than a 4K panel and shrunk by macOS to fit it.
            (size(6400, 3600), fourK, fourK), (size(6720, 3780), fourK, fourK), (size(6016, 3384), fourK, fourK),
            // A real 5K panel must not get softer than it is.
            (fiveK, fiveK, fiveK),
            (laptop, laptop, laptop), (size(2816, 1760), laptop, size(2816, 1760)), (fullHD, fullHD, fullHD),
            // Drawn larger than a 5K panel.
            (size(6400, 3600), fiveK, fiveK),
            // No panel size known: the configured maximum alone.
            (size(6400, 3600), nil, fourK), (fiveK, nil, fourK), (fullHD, nil, fullHD),
            // Other shapes, on their side, and wider than the configured maximum.
            (size(3600, 6400), fourK, size(2160, 3840)), (size(3600, 6400), size(2160, 3840), size(2160, 3840)),
            (size(5120, 1440), size(5120, 1440), size(5120, 1440)), (size(6880, 2880), size(3440, 1440), size(3840, 1606)),
            // Odd sides lose one dot; nothing grows.
            (size(1511, 945), nil, size(1510, 944)), (size(6401, 3601), fourK, size(3838, 2160)),
            (size(6399, 3601), fourK, size(3838, 2160))
        ]
        for (picture, panel, expected) in cases {
            let stored = StoredPictureSize.fitting(picture, panel: panel, maximum: .uhd4K)
            let label = "\(picture) on \(String(describing: panel))"
            XCTAssertEqual(stored, expected, label)
            XCTAssertTrue(stored.width.isMultiple(of: 2) && stored.height.isMultiple(of: 2), label)
            XCTAssertTrue(stored.width <= picture.width && stored.height <= picture.height, label)
        }
    }

    func testAConfiguredMaximumAboveThePanelStillCounts() {
        XCTAssertEqual(StoredPictureSize.fitting(size(6400, 3600), panel: size(3840, 2160), maximum: size(5120, 2880)), size(5120, 2880))
    }

    func testThePanelIsTheLargestModeMarkedNative() {
        let native: UInt32 = 0x0200_0000
        let modes = [(size: size(6400, 3600), ioFlags: UInt32(0x0000_0003)), (size: size(1920, 1080), ioFlags: native | 3),
                     (size: size(3840, 2160), ioFlags: native | 7), (size: size(6720, 3780), ioFlags: UInt32(0x0010_0003))]
        XCTAssertEqual(StoredPictureSize.nativeSize(among: modes), size(3840, 2160))
        XCTAssertNil(StoredPictureSize.nativeSize(among: modes.filter { $0.ioFlags & native == 0 }))
        XCTAssertNil(StoredPictureSize.nativeSize(among: []))
    }

    func testThePanelIsLookedUpOnlyWhenTheDisplayOrPictureSizeChanges() {
        let lookups = Lookups()
        var stored = StoredPictureSize(panelSize: { lookups.add($0); return Resolution(width: 3840, height: 2160) })
        let drawn = size(6400, 3600)
        for _ in 0..<5 { XCTAssertEqual(stored.size(for: drawn, displayID: 1, maximum: .uhd4K), .uhd4K) }
        XCTAssertEqual(lookups.displays, [1])
        XCTAssertEqual(stored.size(for: drawn, displayID: 1, maximum: size(5120, 2880)), size(5120, 2880), "a new setting applies at once")
        XCTAssertEqual(lookups.displays, [1])
        _ = stored.size(for: size(6016, 3384), displayID: 1, maximum: .uhd4K)
        _ = stored.size(for: size(6016, 3384), displayID: 2, maximum: .uhd4K)
        XCTAssertEqual(lookups.displays, [1, 1, 2])
        stored.reset()
        _ = stored.size(for: size(6016, 3384), displayID: 2, maximum: .uhd4K)
        XCTAssertEqual(lookups.displays, [1, 1, 2, 2])
    }

    func testRealDisplaysAnswerWithoutEnlargingTheirPicture() {
        var stored = StoredPictureSize()
        var displays = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        CGGetActiveDisplayList(16, &displays, &count)
        for display in displays.prefix(Int(count)) {
            guard let mode = CGDisplayCopyDisplayMode(display) else { continue }
            let picture = size(mode.pixelWidth, mode.pixelHeight)
            let result = stored.size(for: picture, displayID: display, maximum: .uhd4K)
            XCTAssertTrue(result.width <= picture.width && result.height <= picture.height)
            print("display drawn \(picture.width)x\(picture.height), panel \(String(describing: StoredPictureSize.nativeSize(ofDisplay: display))), stored \(result.width)x\(result.height)")
        }
    }

    /// Runs the recorder's own mask, convert and shrink step on a picture that still holds the
    /// hidden window's pixels. The real input never does. Only taking the picture is left out:
    /// that needs a live window list and permission to record the screen.
    func testAMaskedWindowStaysBlackAfterShrinkingAndLeavesNoneOfItsColour() async throws {
        let width = 1600, height = 900, points = CGRect(x: 0, y: 0, width: 800, height: 450)
        let hidden = CGRect(x: 201, y: 101, width: 301, height: 199), front = CGRect(x: 401, y: 51, width: 199, height: 120)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        func fill(_ rect: CGRect, _ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) {
            context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            context.fill(CGRect(x: rect.minX * 2, y: CGFloat(height) - rect.maxY * 2, width: rect.width * 2, height: rect.height * 2))
        }
        // Only greys outside the hidden window, so any colour at all came from inside it.
        fill(points, 0.9, 0.9, 0.9)
        for row in stride(from: 0, to: 450, by: 6) { fill(CGRect(x: 0, y: row, width: 800, height: 2), 0.2, 0.2, 0.2) }
        fill(hidden, 1, 0, 1)
        fill(front, 1, 1, 1)
        func window(_ id: UInt32, _ bounds: CGRect) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowBounds as String: bounds.dictionaryRepresentation]
        }

        // No such display, so no panel size: the maximum alone decides.
        let picture = await CGWindowListCapture().storedPicture(of: try XCTUnwrap(context.makeImage()), displayID: 0xFFFF_FFFF,
            displayBounds: points, hiding: [2], windowList: [window(1, front), window(2, hidden)], maximum: size(960, 540))
        let stored = try XCTUnwrap(picture)
        XCTAssertEqual(stored.visibleHiddenWindowIDs, [2])
        XCTAssertEqual(stored.size, size(960, 540))
        let pixels = [UInt8](stored.pixels)
        XCTAssertEqual(pixels.count, 960 * 540 * 4)

        // Scaling blends across an edge, so the black area is checked six dots in from its own edges.
        let black = CGRect(x: hidden.minX * 1.2, y: hidden.minY * 1.2, width: hidden.width * 1.2, height: hidden.height * 1.2).insetBy(dx: 6, dy: 6)
        let covered = CGRect(x: front.minX * 1.2, y: front.minY * 1.2, width: front.width * 1.2, height: front.height * 1.2).insetBy(dx: -6, dy: -6)
        var coloured = 0, notBlack = 0, checkedBlack = 0
        for y in 0..<540 {
            for x in 0..<960 {
                let at = (y * 960 + x) * 4
                let blue = Int(pixels[at]), green = Int(pixels[at + 1]), red = Int(pixels[at + 2])
                if abs(red - green) > 3 || abs(blue - green) > 3 { coloured += 1 }
                let point = CGPoint(x: x, y: y)
                if black.contains(point), !covered.contains(point) {
                    checkedBlack += 1
                    if max(red, green, blue) > 0 { notBlack += 1 }
                }
            }
        }
        XCTAssertEqual(coloured, 0, "no trace of the hidden window's colour")
        XCTAssertGreaterThan(checkedBlack, 50_000)
        XCTAssertEqual(notBlack, 0, "the hidden window's area stays black")
    }

    private final class Lookups: @unchecked Sendable {
        private(set) var displays: [CGDirectDisplayID] = []
        func add(_ display: CGDirectDisplayID) { displays.append(display) }
    }
}
