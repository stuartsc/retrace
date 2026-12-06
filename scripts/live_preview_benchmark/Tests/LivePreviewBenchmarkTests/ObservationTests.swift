import Foundation
import Shared
import SQLCipher
import XCTest
@testable import LivePreviewBenchmark

final class ObservationTests: XCTestCase {
    func testClosingCommitClockTwicePreservesTheNextTraceOwner() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        let writer = try XCTUnwrap(db)
        let clock = try ExcerptCommitClock(writer)
        clock.close()
        var callbacks = 0
        withUnsafeMutablePointer(to: &callbacks) { counter in
            XCTAssertEqual(sqlite3_trace_v2(writer, UInt32(SQLITE_TRACE_STMT), { _, context, _, _ in
                context?.assumingMemoryBound(to: Int.self).pointee += 1
                return 0
            }, counter), SQLITE_OK)
            clock.close()
            XCTAssertEqual(sqlite3_exec(writer, "SELECT 1", nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_trace_v2(writer, 0, nil, nil), SQLITE_OK)
        }
        XCTAssertEqual(callbacks, 1)
        XCTAssertEqual(sqlite3_close(writer), SQLITE_OK)
        clock.close()
    }

    func testDecodedSignalMatchesItsAuthoredChannelAndRejectsSilenceAndSwaps() throws {
        let mic: [Int16] = [1500, -1000, 500, 750, 1000, -800]
        let mac: [Int16] = [-600, 700, 700, -550, 400, 1000]
        let similar: [Int16] = [1480, -1010, 505, 754, 990, -785]
        let original = mic.withUnsafeBytes { Data($0) }, other = mac.withUnsafeBytes { Data($0) }
        let match = try XCTUnwrap(similar.withUnsafeBufferPointer { ExcerptAudioMatch.compare($0, source: original, other: other) })
        XCTAssertGreaterThan(match.sourceCosine, 0.99)
        XCTAssertNil(mac.withUnsafeBufferPointer { ExcerptAudioMatch.compare($0, source: original, other: other) })
        let silence = [Int16](repeating: 0, count: mic.count)
        XCTAssertNil(silence.withUnsafeBufferPointer { ExcerptAudioMatch.compare($0, source: original, other: other) })
    }

    func testCorrectionsKeepTheirActualArrivalAndTheSameAcousticOpening() async throws {
        let label = Oracle.Utterance(source: "microphone", ordinal: 0, text: "approve the payment",
                                     onsetFrame: 8_000, endFrame: 48_000)
        let observations = Observations(source: .microphone, labels: [label], origin: 0)
        let trace = UUID()
        let source = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 48_000, sampleRate: 16_000, approximateOrigin: Date())
        func word(_ text: String, from start: Int64, trace: UUID, final: Bool = false) -> VoiceRecognitionUpdate {
            .init(source: source, startSample: start, endSample: start + 6_000, text: text, tokens: [],
                  isFinal: final, timing: .init(tapContinuousNanos: nil, callbackContinuousNanos: nil,
                    appendContinuousNanos: nil, partialContinuousNanos: 1_000_000_000, uncertaintyNanos: nil),
                  previewTraceID: trace)
        }
        let first = word("prove", from: 8_000, trace: trace)
        let separate = word("approve", from: 22_000, trace: UUID(), final: true)
        func snapshot(_ spans: [VoiceRecognitionUpdate]) -> LiveTranscriptionSourceSnapshot {
            .init(source: .microphone, state: .listening, spans: spans)
        }
        await observations.observe(snapshot([first]), receivedAt: 1_000_000_000)
        await observations.observe(snapshot([first, separate]), receivedAt: 1_500_000_000)
        var row = await observations.report.rows[0]
        XCTAssertEqual(row.firstWord, "prove")
        XCTAssertEqual(row.firstWordsSeconds, 0.5)
        XCTAssertNil(row.firstCorrectOpeningSeconds)
        XCTAssertNil(row.settledFirstWord)

        let corrected = word("approve", from: 8_000, trace: trace, final: true)
        await observations.observe(snapshot([corrected, separate]), receivedAt: 2_500_000_000)
        await observations.observe(snapshot([corrected, separate]), receivedAt: 3_000_000_000)
        let report = await observations.finish("completed", fed: 48_000, attempted: true)
        row = report.rows[0]
        XCTAssertEqual(row.firstCorrectOpeningSeconds, 2)
        XCTAssertEqual(row.settledFirstWord, "approve")
        XCTAssertEqual(report.nonemptyUpdatesObserved, 3)
        XCTAssertEqual(report.missingPreviews, 0)
    }

    func testAttemptWithNoWordsReportsMissingPreview() async {
        let label = Oracle.Utterance(source: "system", ordinal: 0, text: "seven", onsetFrame: 4_000, endFrame: 8_000)
        let observations = Observations(source: .system, labels: [label], origin: 0)
        let report = await observations.finish("windowedPreview", fed: 8_000, attempted: true)
        XCTAssertEqual(report.missingPreviews, 1)
        XCTAssertNil(report.p95FirstPartialSeconds)
    }
}
