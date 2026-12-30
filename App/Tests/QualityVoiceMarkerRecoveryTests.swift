import Database
import Foundation
import Processing
import Shared
import Storage
import XCTest
@testable import App

final class QualityVoiceMarkerRecoveryTests: XCTestCase {
    func testCaptureProofRecoversDisjointMissesReusesLiveOccurrenceAndHonoursUndoAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let native = UUID(), generation = UUID(), continuity = UUID(), playback = RetracePlaybackGate()
        let origin = Date(timeIntervalSince1970: 1_800_000_000)
        let canonical = DatabaseManager(databasePath: "file:private-marker-recovery-\(UUID())?mode=memory&cache=shared")
        try await canonical.initialize()
        let output = AudioPrivacyOutput()
        func open() -> TimelineMarkerService {
            TimelineMarkerService(storageRoot: root, nativeStoreID: { native }, privacyWindows: {
                try await canonical.audioPrivacyIntervals(from: $0, to: $1)
            }, privacyFence: { try output.permit() })
        }
        var markers = open()
        let rule = try await markers.saveKeywordRule(.init(phrase: "purple banana", name: "Remember",
            meaning: "Leave a marker", enabled: true), expectedRevision: nil)
        let controller = VoiceMarkerController(markers: markers, nativeStoreID: { native },
            playback: playback, usesSharedPreview: true, acknowledgementEnabled: { false })
        await controller.start(); await controller.setRecording(true)
        let tap = AudioCaptureClock.nowNanos()
        func identity(_ start: Int64, _ count: Int64) -> LiveAudioSampleIdentity {
            .init(recordingGeneration: generation, continuityID: continuity, startSample: start,
                  sampleCount: count, sampleRate: 16_000, approximateOrigin: origin)
        }
        let pcm = Data(count: 4_000 * 2)
        for i in 0..<40 {
            let start = Int64(i) * 4_000
            let nativeTime = tap + UInt64(i) * 250_000_000
            let point = AudioCaptureClockAnchor(sampleContinuousNanos: i == 0 ? 1 : nativeTime,
                callbackContinuousNanos: nativeTime, uncertaintyNanos: 0, nativePresentationValue: start,
                nativePresentationTimescale: 16_000, nativeSampleRate: 16_000, nativeFrameCount: 4_000)
            controller.input.offer(.init(timestamp: origin.addingTimeInterval(Double(i) / 4), audioData: pcm, duration: 0.25,
                source: i == 26 ? .system : .microphone, sampleIdentity: identity(start, 4_000),
                voiceMarkerPlaybackAdmission: i == 24 ? .init(revision: 0, suppressed: true) : playback.admission,
                clockAnchor: i == 28 ? nil : point, confirmedPlaybackEcho: i == 16))
        }
        let full = identity(0, 160_000)
        let map = [AudioBatchSourceRange(source: full, batchStartSample: 0)]
        let proof = controller.input.admittedRecoverySpans(for: map)
        XCTAssertFalse(proof.isEmpty)
        XCTAssertTrue(proof.flatMap(\.rules).allSatisfy { $0 == VoiceMarkerRuleStamp(rule) })
        let source = AudioSegmentWriter(storageRoot: root)
        let stored = try await source.writeFullBatch(audioData: Data(count: Int(full.sampleCount * 2)), timestamp: origin, source: .microphone)
        let receipt = PersistedAudioBatchReceipt(rawBatchID: 1, relativePath: stored.filePath, fileURL: root.appendingPathComponent(stored.filePath),
            fileSize: stored.fileSize, frameCount: full.sampleCount, sampleRate: 16_000, channels: 1, source: .microphone,
            startTimestamp: origin, endTimestamp: origin.addingTimeInterval(10), sourceRanges: map)
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { native })
        let manifest = try await media.registerAuthoredBatch(receipt, markerCoverage: proof)
        let splitSample: Int64 = 10_000 // Between the two words of the 0.5-second occurrence.
        let tail = identity(splitSample, full.sampleCount - splitSample)
        let tailMap = [AudioBatchSourceRange(source: tail, batchStartSample: 0)]
        let tailTime = origin.addingTimeInterval(Double(splitSample) / 16_000)
        let tailFile = try await source.writeFullBatch(audioData: Data(count: Int(tail.sampleCount * 2)), timestamp: tailTime, source: .microphone)
        let tailReceipt = PersistedAudioBatchReceipt(rawBatchID: 2, relativePath: tailFile.filePath, fileURL: root.appendingPathComponent(tailFile.filePath),
            fileSize: tailFile.fileSize, frameCount: tail.sampleCount, sampleRate: 16_000, channels: 1, source: .microphone,
            startTimestamp: tailTime, endTimestamp: receipt.endTimestamp, sourceRanges: tailMap)
        let tailManifest = try await media.registerAuthoredBatch(tailReceipt, markerCoverage: controller.input.admittedRecoverySpans(for: tailMap))
        func observation(at first: Double, status: SpokenRecognitionStatus) -> SpokenObservationCommand {
            .init(occurrenceID: UUID(), status: status,
                anchor: .init(nativeStoreID: native, recordingGeneration: generation, continuityID: continuity,
                    startSample: Int64(first * 16_000), endSample: Int64((first + 0.375) * 16_000),
                    approximateOrigin: origin, timingPrecision: .phraseAligned),
                ruleSnapshot: rule, matchedPhrase: rule.phrase, explanation: "Live context")
        }
        let provisional = try await markers.applySpokenObservation(observation(at: 5, status: .provisional))
        let deleted = try await markers.applySpokenObservation(observation(at: 8, status: .confirmed))
        _ = try await markers.setMarkerDeleted(id: deleted.marker.id, expectedRevision: deleted.marker.revision, deleted: true)
        // A rule introduced after capture cannot claim this audio, even if its words were recognised.
        _ = try await markers.saveKeywordRule(.init(phrase: "purple", name: "New rule", meaning: "Later", enabled: true), expectedRevision: nil)
        await controller.close()
        try await markers.close(); markers = open()

        func report(clock: LiveAudioSampleIdentity, on track: AudioSource = .microphone, shift: Double = 0, split: Bool = false,
                    stage: CompanionJobRequest.ProcessingStage? = nil, disposition: CompanionRepairDisposition? = nil,
                    attested: Bool = true) throws -> (CompanionJobRequest, CompanionResult) {
            var slices = [CompanionMediaSlice(sha256: manifest.sha256, byteCount: Int(stored.fileSize), mediaID: CompanionController.mediaID(manifest),
                offsetSamples: clock.startSample, countSamples: split ? splitSample - clock.startSample : clock.sampleCount, sourceStartSample: clock.startSample)]
            if split {
                slices.append(.init(sha256: tailManifest.sha256, byteCount: Int(tailFile.fileSize), mediaID: CompanionController.mediaID(tailManifest),
                    offsetSamples: 0, countSamples: tail.sampleCount, sourceStartSample: splitSample))
            }
            var request = CompanionJobRequest(sourceStoreID: native, observedAt: origin, speaker: .init(sourceIdentity: clock,
                firstPassText: "", media: slices,
                firstPassReferences: [.init(nativeStoreID: native, source: track, rowID: 1, snapshotSHA256: String(repeating: "c", count: 64))],
                firstPassSourceIdentity: full, source: track))
            request.processingStage = stage
            if stage == .repair {
                request.repairBaselineSHA256 = String(repeating: "d", count: 64)
                request.repairQualityEvidenceSHA256 = String(repeating: "e", count: 64)
            }
            let start = Double(clock.startSample) / 16_000
            var phrases: [(Double, Double?)] = [(0, 1), (0.5, 0.99), (2, 0.61), (3, nil), (4, 0.99),
                (5, 0.99), (6, 0.99), (6.5, 0.99), (7, 0.99), (8, 0.99), (9, 0.96)]
            if stage == .repair { phrases.insert((1.25, 0.99), at: 2) }
            let words = phrases.filter { $0.0 >= start }.flatMap { time, score -> [CompanionTimedWord] in
                let t = time - start + shift
                return [.init(start: t, end: t + 0.125, text: "purple", asrProbability: score),
                        .init(start: t + 0.125, end: t + 0.375, text: "banana", asrProbability: score)]
            }
            let turn = CompanionSpeakerTurn(start: try XCTUnwrap(words.first).start, end: try XCTUnwrap(words.last).end,
                text: words.map(\.text).joined(separator: " "), speakerID: String(repeating: "a", count: 64) + ":cluster:A",
                speakerLabel: "Speaker A", speakerStatus: .unknown, words: words)
            var enhanced = CompanionSpeakerEnrichment(sourceIdentity: clock, firstPassSHA256: CompanionWire.digest(Data()), enhancedText: turn.text,
                turns: [turn], automaticNamesCalibrated: false, modelFingerprint: String(repeating: "b", count: 64), source: track)
            enhanced.repairDisposition = disposition
            if attested { enhanced.qualityEvidenceSHA256 = request.repairQualityEvidenceSHA256 }
            let wire = QualityFixtureResult(jobID: CompanionWire.digest(try CompanionWire.encode(request)), sourceStoreID: native, speakerEnrichment: enhanced)
            return (request, try CompanionWire.decode(CompanionResult.self, data: CompanionWire.encode(wire), limit: 2 * 1024 * 1024))
        }
        func run(_ pair: (CompanionJobRequest, CompanionResult), owner: TimelineMarkerService) async throws {
            try await QualityVoiceMarkerRecovery.apply(request: pair.0, result: pair.1, jobID: pair.1.jobID, markers: owner)
        }
        try await run(report(clock: full, on: .system), owner: markers)
        try await run(report(clock: full, stage: .repair), owner: markers)
        try await run(report(clock: full, stage: .repair, disposition: .retained), owner: markers)
        try await run(report(clock: full, stage: .repair, disposition: .accepted, attested: false), owner: markers)
        let before = try await markers.listMarkers().markers
        XCTAssertEqual(before.map(\.id), [provisional.marker.id])
        try await run(report(clock: full, split: true), owner: markers)
        let visible = try await markers.listMarkers().markers
        XCTAssertEqual(visible.compactMap { $0.spokenObservation?.anchor.startSample }, [144_000, 80_000, 8_000])
        let settled = try XCTUnwrap(visible.first { $0.spokenObservation?.anchor.startSample == 80_000 })
        let recovered = try XCTUnwrap(visible.first { $0.spokenObservation?.anchor.startSample == 8_000 })
        XCTAssertEqual(settled.id, provisional.marker.id)
        XCTAssertEqual(settled.spokenObservation?.occurrenceID, provisional.observation.occurrenceID)
        XCTAssertTrue(visible.allSatisfy { $0.spokenObservation?.status == .confirmed && $0.spokenObservation?.qualityRecovered == true })
        let latest = try await markers.applySpokenObservation(observation(at: 0.5, status: .provisional))
        XCTAssertEqual(latest.marker.id, recovered.id)
        _ = try await markers.setMarkerDeleted(id: recovered.id, expectedRevision: recovered.revision, deleted: true)
        try await markers.close(); markers = open()
        let overlap = try report(clock: identity(8_000, 152_000), shift: 0.002)
        try await run(report(clock: full, stage: .repair, disposition: .accepted), owner: markers)
        try await run(overlap, owner: markers); try await run(report(clock: full), owner: markers)
        let after = try await markers.listMarkers().markers
        let repairOnly = try XCTUnwrap(after.first { $0.spokenObservation?.anchor.startSample == 20_000 })
        XCTAssertEqual(after.filter { $0.id != repairOnly.id }, Array(visible.prefix(2)))
        let all = try await markers.listMarkers(.init(includeDeleted: true)).markers
        XCTAssertEqual(all.count, 5)
        output.block()
        let tombstone = UUID()
        _ = try await canonical.holdFiveMinutesOfAudio(id: tombstone, clickedAt: origin.addingTimeInterval(20))
        _ = try await canonical.prepareAudioPrivacyMedia(id: tombstone)
        _ = try await canonical.confirmAudioErasure(id: tombstone, peer: nil); output.allowCheckedReads()
        try await run(report(clock: full), owner: markers)
        let held = try await markers.listMarkers().markers
        XCTAssertTrue(held.isEmpty)
        try await markers.close(); try await canonical.close()
    }
}

private struct QualityFixtureResult: Encodable {
    let version = 1
    let kind = "speaker"
    let jobID: String
    let sourceStoreID: UUID
    let speakerEnrichment: CompanionSpeakerEnrichment
}
