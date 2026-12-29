import CoreGraphics
import Shared

/// How large a picture of a screen is kept: never more dots than the screen can really show.
///
/// macOS can draw a screen larger than its panel and shrink the result to fit. A 3840x2160
/// panel set to "3200x1800" is drawn at 6400x3600, and a capture is that size. The limit is
/// the configured maximum or the panel's own size, whichever keeps more, so a real 5K panel
/// is not made softer.
struct StoredPictureSize {
    private let panelSize: @Sendable (CGDirectDisplayID) -> Resolution?
    private var last: (displayID: CGDirectDisplayID, picture: Resolution, panel: Resolution?)?

    /// `panelSize` is replaceable only so tests can name a panel.
    init(panelSize: @escaping @Sendable (CGDirectDisplayID) -> Resolution? = { Self.nativeSize(ofDisplay: $0) }) {
        self.panelSize = panelSize
    }

    /// Forget the last screen, so the next one is looked up again.
    mutating func reset() { last = nil }

    /// The panel is looked up only when the display or the size of its picture changes.
    mutating func size(for picture: Resolution, displayID: CGDirectDisplayID, maximum: Resolution) -> Resolution {
        if last?.displayID != displayID || last?.picture != picture {
            last = (displayID, picture, panelSize(displayID))
        }
        return Self.fitting(picture, panel: last?.panel, maximum: maximum)
    }

    /// Keeps the shape, never enlarges, and gives the even sides the video encoder needs.
    static func fitting(_ picture: Resolution, panel: Resolution?, maximum: Resolution) -> Resolution {
        // Long side against long side, so a screen turned on its side has the same limit.
        func scale(within limit: Resolution) -> Double {
            min(Double(max(limit.width, limit.height)) / Double(max(picture.width, picture.height)),
                Double(min(limit.width, limit.height)) / Double(min(picture.width, picture.height)))
        }
        let scale = min(1, max(scale(within: maximum), panel.map(scale(within:)) ?? 0))
        // The small addition keeps an exact fit from rounding down a pair of dots.
        func side(_ length: Int) -> Int { max(2, Int(Double(length) * scale + 0.001) / 2 * 2) }
        return Resolution(width: side(picture.width), height: side(picture.height))
    }

    static func nativeSize(ofDisplay displayID: CGDirectDisplayID) -> Resolution? {
        // Without this option macOS leaves out some of the scaled modes.
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] ?? []
        return nativeSize(among: modes.map { (Resolution(width: $0.pixelWidth, height: $0.pixelHeight), $0.ioFlags) })
    }

    /// Nil when no mode is marked as the panel's own, as on virtual and remote screens.
    static func nativeSize(among modes: [(size: Resolution, ioFlags: UInt32)]) -> Resolution? {
        let nativeFlag: UInt32 = 0x0200_0000 // kDisplayModeNativeFlag in IOKit
        return modes.filter { $0.ioFlags & nativeFlag != 0 }.map(\.size)
            .max { $0.width * $0.height < $1.width * $1.height }
    }
}
