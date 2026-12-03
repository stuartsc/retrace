import Foundation
import Shared
import XCTest
@testable import App

final class LiveRecognitionPacketBridgeTests: XCTestCase {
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
