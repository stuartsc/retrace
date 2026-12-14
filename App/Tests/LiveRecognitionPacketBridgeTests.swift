import Foundation
import Shared
import XCTest
@testable import App

final class LiveRecognitionPacketBridgeTests: XCTestCase {
    func testDigitalSilenceIsIndependentOfPreviewAndDoesNotCrossRoutesOrGaps() {
        let bridge = LiveRecognitionPacketBridge()
        let monitor = bridge.microphoneSignal
        let generation = UUID(), origin = Date(), start = ContinuousClock.now
        var continuity = UUID()
        func second(_ index: Int, _ source: AudioSource = .microphone, value: UInt8 = 0) {
            var data = Data(count: 32_000)
            data[data.count - 1] = value
            let packet = CapturedAudio(timestamp: origin, audioData: data, duration: 1, source: source,
                sampleIdentity: .init(recordingGeneration: generation, continuityID: continuity,
                    startSample: Int64(index * 16_000), sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: origin))
            monitor.observe(packet, at: start.advanced(by: .seconds(index)))
        }
        func flat(_ index: Int) -> Bool { monitor.isFlat(at: start.advanced(by: .seconds(index))) }
        second(0); second(1)
        XCTAssertFalse(flat(1))
        second(2, .system, value: 1); second(2)
        XCTAssertTrue(flat(2))
        XCTAssertFalse(flat(4), "Stale packets cannot prove an ongoing input condition")
        second(3, value: 1)
        XCTAssertFalse(flat(3))
        second(4); second(5)
        continuity = UUID()
        second(6)
        XCTAssertFalse(flat(6))
        second(8); second(9)
        XCTAssertFalse(flat(9))
        second(10)
        XCTAssertTrue(flat(10))
        bridge.finish()
        XCTAssertFalse(flat(10))
    }

    func testMacBurstCannotEvictMicrophoneAndReportsExactDroppedSamples() {
        let bridge = LiveRecognitionPacketBridge(perSourceLimit: 2)
        let generation = UUID(), continuity = UUID(), origin = Date()
        func packet(_ source: AudioSource, _ start: Int64) -> CapturedAudio {
            .init(timestamp: origin, audioData: Data(count: 640), duration: 0.02, source: source,
                sampleIdentity: .init(recordingGeneration: generation, continuityID: continuity,
                    startSample: start, sampleCount: 320, sampleRate: 16_000, approximateOrigin: origin))
        }
        let mic = packet(.microphone, 0), older = packet(.system, 0)
        let newer = packet(.system, 320), last = packet(.system, 640)
        [older, mic, newer, last].forEach(bridge.offer)
        let loss = bridge.losses
        XCTAssertEqual(loss.counts, [.system: 1])
        XCTAssertEqual(loss.recent.first?.evictedSamples, older.sampleIdentity)
        XCTAssertEqual(loss.recent.first?.stage, .recognitionQueue)
        var ids: [UUID] = []
        while case .audio(let audio) = bridge.next() { ids.append(audio.id) }
        XCTAssertEqual(ids, [mic.id, newer.id, last.id])
        bridge.offer(mic)
        bridge.invalidate()
        bridge.offer(newer)
        guard case .reset = bridge.next(), case .audio(let retained) = bridge.next() else {
            return XCTFail("A privacy reset must precede resumed audio")
        }
        XCTAssertEqual(retained.id, newer.id)
        XCTAssertNil(bridge.next())
        bridge.finish()
    }
}
