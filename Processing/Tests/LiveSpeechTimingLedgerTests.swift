import Foundation
import XCTest
import Shared
@testable import Processing

final class LiveSpeechTimingLedgerTests: XCTestCase {
    func testNativeAppendAndHardwareSampleAreLocatedIndependently() {
        let ledger = LiveSpeechTimingLedger()
        ledger.captured(packet(starts: 1_000, tap: 9_000_000))
        ledger.captured(packet(starts: 1_080, tap: 14_000_000))
        // The converter released the last frames of the first input packet as
        // part of a later analyzer buffer. Match the actual submitted range.
        ledger.appended(1_000..<1_064, at: 20_000_000)
        ledger.appended(1_064..<1_160, at: 25_000_000)
        let measured = ledger.result(startSample: 1_072, receivedAt: 40_000_000)
        XCTAssertEqual(measured.tapContinuousNanos, 13_500_000)
        XCTAssertEqual(measured.callbackContinuousNanos, 18_000_000)
        XCTAssertEqual(measured.appendContinuousNanos, 25_000_000)
        XCTAssertEqual(measured.partialContinuousNanos, 40_000_000)
        XCTAssertEqual(measured.uncertaintyNanos, 250)
    }

    func testMissingInputTimeStaysUnknownDespiteKnownCallbackAndPartial() {
        let ledger = LiveSpeechTimingLedger()
        ledger.captured(packet(starts: 200, tap: nil))
        let measured = ledger.result(startSample: 220, receivedAt: 80_000_000)
        XCTAssertNil(measured.tapContinuousNanos)
        XCTAssertNil(measured.appendContinuousNanos)
        XCTAssertEqual(measured.callbackContinuousNanos, 18_000_000)
        XCTAssertNil(ledger.result(startSample: 280, receivedAt: 80_000_000).callbackContinuousNanos)
    }

    private func packet(starts: Int64, tap: UInt64?) -> CapturedAudio {
        let id = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: starts,
            sampleCount: 80, sampleRate: 16_000, approximateOrigin: .now)
        return .init(timestamp: .now, audioData: Data(repeating: 0, count: 160), duration: 0.005,
            source: .system, sampleIdentity: id, clockAnchor: .init(sampleContinuousNanos: tap, callbackContinuousNanos: 18_000_000,
                uncertaintyNanos: tap == nil ? nil : 250, nativePresentationValue: starts,
                nativePresentationTimescale: 16_000, nativeSampleRate: 16_000, nativeFrameCount: 80))
    }
}
