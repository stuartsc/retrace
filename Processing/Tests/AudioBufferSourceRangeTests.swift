import Foundation
import Shared
import XCTest
@testable import Processing

final class AudioBufferSourceRangeTests: XCTestCase {
    private let generation = UUID()
    private let continuity = UUID()
    private let origin = Date(timeIntervalSince1970: 1_800_000_000)

    func testRecoveryNeverFillsAnUnclockedPacketAndRecoversAfterItLeavesTheOverlap() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 15)
        let boot = try XCTUnwrap(AudioPrivacyInstant.bootID)
        let start: UInt64 = 9_000_000_000
        func timed(_ second: Int, _ seconds: Int) -> CapturedAudio {
            let count = seconds * 16_000, offset = Int64(second * 16_000)
            let t = start + UInt64(second) * 1_000_000_000
            return .init(timestamp: origin.addingTimeInterval(Double(second)),
                audioData: Data(repeating: 13, count: 2 * count), duration: Double(seconds), source: .microphone,
                sampleIdentity: .init(recordingGeneration: generation, continuityID: continuity,
                    startSample: offset, sampleCount: Int64(count), sampleRate: 16_000, approximateOrigin: origin),
                clockAnchor: .init(sampleContinuousNanos: t, callbackContinuousNanos: t + UInt64(seconds) * 1_000_000_000,
                    uncertaintyNanos: 1, nativePresentationValue: offset, nativePresentationTimescale: 16_000,
                    nativeSampleRate: 16_000, nativeFrameCount: count))
        }
        _ = await buffer.addSample(packet(startSample: 0, count: 16_000))
        let first = await buffer.addSample(timed(1, 14))
        let partial = try XCTUnwrap(first?.recoverySampleMap)
        XCTAssertEqual(partial.packets.first?.frame, 16_000)
        XCTAssertNil(partial.frames(in: 0..<UInt64.max, boot: boot, frameCount: 240_000))
        XCTAssertEqual(first?.audioData.count, 480_000)
        let second = await buffer.addSample(timed(15, 10))
        let complete = try XCTUnwrap(second?.recoverySampleMap)
        XCTAssertEqual(complete.packets.first?.nanos, start + 10_000_000_000)
        XCTAssertEqual(complete.frames(in: 0..<UInt64.max, boot: boot, frameCount: 240_000), 0..<240_000)
        XCTAssertEqual(first?.audioData.suffix(160_000), second?.audioData.prefix(160_000))
    }

    func testCompleteNativeWindowsPublishAtTheExactFrameWithoutWaitingForAnotherPacket() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 15)
        var batches: [AudioSource: [AudioBatch]] = [:]
        // Stop exactly at the end of the second window. Requiring another
        // callback leaves the final draft waiting until capture resumes.
        for tick in 0..<2_500 {
            let mic = packet(startSample: Int64(tick * 160), count: 160)
            if let batch = await buffer.addSample(mic) { batches[.microphone, default: []].append(batch) }
            if tick.isMultiple(of: 2) {
                let system = packet(startSample: Int64(tick * 160), count: 320, source: .system)
                if let batch = await buffer.addSample(system) { batches[.system, default: []].append(batch) }
            }
        }
        for source in [AudioSource.microphone, .system] {
            let windows = try XCTUnwrap(batches[source])
            XCTAssertEqual(windows.map(\.duration), [15, 15])
            XCTAssertEqual(windows.map { $0.audioData.count }, [480_000, 480_000])
            XCTAssertEqual(windows.flatMap(\.sourceRanges).map(\.source.startSample), [0, 160_000])
            XCTAssertEqual(windows.flatMap(\.sourceRanges).map(\.source.sampleCount), [240_000, 240_000])
            XCTAssertEqual(windows.last?.endTimestamp.timeIntervalSince(origin) ?? 0, 25, accuracy: 0.000_001)
        }
        let tail = await buffer.flush()
        XCTAssertTrue(tail.isEmpty, "An overlap alone must not be written again")
    }

    func testCompleteNativeWindowKeepsTheWholePacketThatCrossesTheEnd() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 15)
        let almostFull = await buffer.addSample(packet(startSample: 0, count: 239_999))
        XCTAssertNil(almostFull)
        let first = await buffer.addSample(packet(startSample: 239_999, count: 171))
        XCTAssertEqual(first?.sourceRanges.first?.source.sampleCount, 240_170)
        XCTAssertEqual(first?.duration, 240_170.0 / 16_000)
        let second = await buffer.addSample(packet(startSample: 240_170, count: 160_000))
        XCTAssertEqual(second?.sourceRanges.first?.source.startSample, 160_170)
        XCTAssertEqual(second?.sourceRanges.first?.source.sampleCount, 240_000)
    }

    func testInterleavedMacAndMicRetainSeparateRangesThroughOverlap() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 6)
        let mac = UUID()
        _ = await buffer.addSample(packet(startSample: 0, count: 96_000, continuity: mac, source: .system))
        _ = await buffer.addSample(packet(startSample: 0, count: 8_000))
        let second = await buffer.addSample(packet(startSample: 96_000, count: 16_000, continuity: mac, source: .system))
        let playback = try XCTUnwrap(second)
        XCTAssertEqual(playback.source, .system)
        XCTAssertEqual(playback.sourceRanges.map(\.source.continuityID), [mac])
        XCTAssertEqual(playback.sourceRanges.map(\.source.startSample), [16_000])
        XCTAssertEqual(playback.sourceRanges.map(\.source.sampleCount), [96_000])
        let last = await buffer.flush()
        XCTAssertEqual(last.map(\.source), [.microphone])
        XCTAssertEqual(last.first?.sourceRanges.first?.source.continuityID, continuity)
    }

    func testContiguousPacketsCoalesceAndFiveSecondOverlapClipsSourceOffsetsExactly() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 6)
        _ = await buffer.addSample(packet(startSample: 0, count: 48_000))
        let firstValue = await buffer.addSample(packet(startSample: 48_000, count: 48_000))
        let first = try XCTUnwrap(firstValue)
        XCTAssertEqual(first.sourceRanges.count, 1)
        XCTAssertEqual(first.sourceRanges.first?.source.startSample, 0)
        XCTAssertEqual(first.sourceRanges.first?.source.sampleCount, 96_000)
        XCTAssertEqual(first.sourceRanges.first?.batchStartSample, 0)
        let secondValue = await buffer.addSample(packet(startSample: 96_000, count: 16_000))
        let second = try XCTUnwrap(secondValue)
        XCTAssertEqual(second.sourceRanges.count, 1)
        XCTAssertEqual(second.sourceRanges.first?.source.startSample, 16_000)
        XCTAssertEqual(second.sourceRanges.first?.source.sampleCount, 96_000)
        XCTAssertEqual(second.sourceRanges.first?.batchStartSample, 0)
        let flushed = await buffer.flush()
        XCTAssertTrue(flushed.isEmpty, "Overlap that already belongs to a saved batch is never emitted twice")
    }

    func testLegacyGapAndNewContinuityNeverManufactureSourceContinuity() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 10)
        _ = await buffer.addSample(packet(startSample: 0, count: 16_000))
        _ = await buffer.addSample(CapturedAudio(timestamp: origin.addingTimeInterval(1), audioData: Data(count: 32_000),
            duration: 1, source: .microphone))
        _ = await buffer.addSample(packet(startSample: 32_000, count: 16_000))
        let otherContinuity = UUID()
        _ = await buffer.addSample(packet(startSample: 0, count: 16_000, continuity: otherContinuity))
        let batches = await buffer.flush()
        let ranges = try XCTUnwrap(batches.first).sourceRanges
        XCTAssertEqual(ranges.map(\.batchStartSample), [0, 32_000, 48_000])
        XCTAssertEqual(ranges.map(\.source.sampleCount), [16_000, 16_000, 16_000])
        XCTAssertEqual(ranges.last?.source.continuityID, otherContinuity)
    }

    func testMalformedPacketIdentityIsNotUsedAndGenerationChangeDoesNotCoalesce() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 10)
        _ = await buffer.addSample(packet(startSample: 0, count: 16_000))
        let invalid = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity,
            startSample: 16_000, sampleCount: 99, sampleRate: 16_000, approximateOrigin: origin)
        _ = await buffer.addSample(CapturedAudio(timestamp: origin.addingTimeInterval(1), audioData: Data(count: 32_000),
            duration: 1, source: .microphone, sampleIdentity: invalid))
        _ = await buffer.addSample(packet(startSample: 32_000, count: 16_000, generation: UUID()))
        let batches = await buffer.flush()
        XCTAssertEqual(batches.first?.sourceRanges.map(\.batchStartSample), [0, 32_000])
    }

    func testOverlapAcrossTwoContinuitiesPreservesEachExactSlice() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 6)
        _ = await buffer.addSample(packet(startSample: 0, count: 48_000))
        let secondContinuity = UUID()
        _ = await buffer.addSample(packet(startSample: 0, count: 48_000, continuity: secondContinuity))
        let batchValue = await buffer.addSample(packet(startSample: 48_000, count: 16_000, continuity: secondContinuity))
        let batch = try XCTUnwrap(batchValue)
        XCTAssertEqual(batch.sourceRanges.map(\.batchStartSample), [0, 32_000])
        XCTAssertEqual(batch.sourceRanges.map(\.source.startSample), [16_000, 0])
        XCTAssertEqual(batch.sourceRanges.map(\.source.sampleCount), [32_000, 64_000])
    }

    func testShutdownTailIncludesExactRetainedOverlapAndNewSamplesOnce() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 6)
        _ = await buffer.addSample(packet(startSample: 0, count: 96_000))
        let prematureBatch = await buffer.addSample(packet(startSample: 96_000, count: 8_000))
        XCTAssertNil(prematureBatch)
        let batches = await buffer.flush()
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches.first?.sourceRanges.first?.source.startSample, 16_000)
        XCTAssertEqual(batches.first?.sourceRanges.first?.source.sampleCount, 88_000)
        XCTAssertEqual(batches.first?.sourceRanges.first?.batchStartSample, 0)
        let secondFlush = await buffer.flush()
        XCTAssertTrue(secondFlush.isEmpty)
    }

    func testOverlapClippingDoesNotOverflowLargeValidSourceCoordinates() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 6)
        let start = Int64.max - 112_000
        _ = await buffer.addSample(packet(startSample: start, count: 96_000))
        let batchValue = await buffer.addSample(packet(startSample: start + 96_000, count: 16_000))
        let batch = try XCTUnwrap(batchValue)
        XCTAssertEqual(batch.sourceRanges.first?.source.startSample, start + 16_000)
        XCTAssertEqual(batch.sourceRanges.first?.source.sampleCount, 96_000)
    }

    func testLineageCountIsBoundedAndOmittedPrefixDispositionRecoversAfterOverlap() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 6.25)
        var batch: AudioBatch?
        for _ in 0..<400 {
            batch = await buffer.addSample(packet(startSample: 0, count: 250, continuity: UUID())) ?? batch
        }
        let first = try XCTUnwrap(batch)
        XCTAssertEqual(first.audioData.count, 200_000, "The metadata bound never drops PCM")
        XCTAssertEqual(first.sourceRanges.count, AudioBufferManager.maximumSourceRanges)
        XCTAssertTrue(first.sourceMappingIncomplete)
        // The omitted prefix lasts 2.25 seconds; it leaves after a second overlap step.
        let secondValue = await buffer.addSample(packet(startSample: 0, count: 20_000, continuity: UUID()))
        let second = try XCTUnwrap(secondValue)
        XCTAssertLessThanOrEqual(second.sourceRanges.count, AudioBufferManager.maximumSourceRanges)
        XCTAssertTrue(second.sourceMappingIncomplete)
        let thirdValue = await buffer.addSample(packet(startSample: 0, count: 20_000, continuity: UUID()))
        let third = try XCTUnwrap(thirdValue)
        XCTAssertLessThanOrEqual(third.sourceRanges.count, AudioBufferManager.maximumSourceRanges)
        XCTAssertFalse(third.sourceMappingIncomplete, "Dropped provenance stops poisoning later complete batches")
    }

    func testMalformedPrefixAgesOutWhileExactValidTailSurvives() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 6)
        _ = await buffer.addSample(CapturedAudio(timestamp: origin, audioData: Data([0]), duration: 0,
            source: .microphone))
        let malformedValue = await buffer.addSample(packet(startSample: 0, count: 96_000))
        let malformed = try XCTUnwrap(malformedValue)
        XCTAssertTrue(malformed.sourceMappingIncomplete)
        XCTAssertTrue(malformed.sourceRanges.isEmpty)
        let recoveredValue = await buffer.addSample(packet(startSample: 96_000, count: 16_000))
        let recovered = try XCTUnwrap(recoveredValue)
        XCTAssertFalse(recovered.sourceMappingIncomplete)
        XCTAssertEqual(recovered.sourceRanges.count, 1)
        XCTAssertEqual(recovered.sourceRanges.first?.source.startSample, 16_000)
        XCTAssertEqual(recovered.sourceRanges.first?.source.sampleCount, 96_000)
        XCTAssertEqual(recovered.sourceRanges.first?.batchStartSample, 0)
    }

    func testOnlyFullyObservedContiguousZeroSurvivesRetainedOverlap() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 6)
        let zero = try XCTUnwrap(OriginalZeroPCMFormat(sampleRate: 48_000, channels: 2))
        _ = await buffer.addSample(packet(startSample: 0, count: 16_000, source: .system))
        let mixed = await buffer.addSample(packet(startSample: 16_000, count: 80_000, source: .system, zero: zero))
        XCTAssertNil(mixed?.originalZeroCoverage)
        let blank = await buffer.addSample(packet(startSample: 96_000, count: 16_000, source: .system, zero: zero))
        let proof = try XCTUnwrap(blank?.originalZeroCoverage)
        XCTAssertEqual(proof.track, .system)
        XCTAssertEqual(proof.samples.startSample, 16_000)
        XCTAssertEqual(proof.samples.sampleCount, 96_000)
        XCTAssertEqual(proof.originalFormat.channels, 2)
        let gap = await buffer.addSample(packet(startSample: 112_010, count: 16_000, source: .system, zero: zero))
        XCTAssertNil(gap?.originalZeroCoverage)
        let independent = await buffer.addSample(packet(startSample: 0, count: 96_000))
        XCTAssertNil(independent?.originalZeroCoverage)
    }

    private func packet(startSample: Int64, count: Int64, continuity: UUID? = nil, generation: UUID? = nil,
                        source: AudioSource = .microphone, zero: OriginalZeroPCMFormat? = nil) -> CapturedAudio {
        let identity = LiveAudioSampleIdentity(recordingGeneration: generation ?? self.generation,
            continuityID: continuity ?? self.continuity, startSample: startSample, sampleCount: count,
            sampleRate: 16_000, approximateOrigin: origin)
        return CapturedAudio(timestamp: origin.addingTimeInterval(Double(startSample) / 16_000),
            audioData: Data(count: Int(count) * 2), duration: Double(count) / 16_000,
            source: source, sampleIdentity: identity, originalZeroFormat: zero)
    }
}

