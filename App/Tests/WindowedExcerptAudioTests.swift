import Database
import Foundation
import Processing
import Shared
import Storage
import XCTest
@testable import App

final class WindowedExcerptAudioTests: XCTestCase {
    func testRestartReadsEachNamedOriginalAndRejectsAReplacementOfEqualDuration() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await Store(root)
        let microphone = try await first.write(source: .microphone, frequency: 360)
        let macAudio = try await first.write(source: .system, frequency: 810)
        try await first.media.register(microphone.receipt)
        try await first.media.register(macAudio.receipt)
        let micBytes = try Data(contentsOf: microphone.receipt.fileURL)
        let macBytes = try Data(contentsOf: macAudio.receipt.fileURL)
        XCTAssertNotEqual(micBytes, macBytes)
        try await first.close()

        let reopened = try await Store(root)
        let selected = try await reopened.read(microphone.selection)
        let remote = try await reopened.read(macAudio.selection)
        XCTAssertEqual(selected, micBytes)
        XCTAssertEqual(remote, macBytes)
        try await reopened.queries.updateBatchOutcome(id: macAudio.selection.rowID, text: "Authored excerpt",
            transcriptStatus: "needs_review", detectedLanguage: nil, audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
        await assertUnavailable { try await reopened.read(macAudio.selection) }
        let reviewedRow = try await reopened.queries.getContextEntry(id: macAudio.selection.rowID)
        let reviewed = try XCTUnwrap(reviewedRow.flatMap(WindowedExcerptAudioSelection.init))
        let reviewedBytes = try await reopened.read(reviewed)
        XCTAssertEqual(reviewedBytes, macBytes)
        try macBytes.write(to: microphone.receipt.fileURL, options: .atomic)
        XCTAssertEqual(try ExactAudioDecoder.decode(aac: selected, expectedFrames: 32_000),
                       try ExactAudioDecoder.decode(aac: micBytes, expectedFrames: 32_000))
        let wrong = try ExactAudioDecoder.decode(aac: macBytes, expectedFrames: 32_000)
        XCTAssertNotEqual(try ExactAudioDecoder.decode(aac: selected, expectedFrames: 32_000), wrong)
        await assertUnavailable { try await reopened.read(microphone.selection) }
        try await reopened.close()
    }

    func testMissingNamedManifestWrongSourceAndChangedSelectionFailClosed() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await Store(root)
        // Both batches have identical sample clocks and ranges. Only the second is registered.
        let missing = try await store.write(source: .microphone, frequency: 550)
        let neighbour = try await store.write(source: .microphone, frequency: 750)
        try await store.media.register(neighbour.receipt)
        await assertUnavailable { try await store.read(missing.selection) }

        let wrongTrack = try await store.write(source: .system, rowSource: .microphone, frequency: 640)
        try await store.media.register(wrongTrack.receipt)
        await assertUnavailable { try await store.read(wrongTrack.selection) }
        await assertUnavailable { try await store.read(neighbour.selection, storeID: UUID()) }
        try await store.queries.updateBatchOutcome(id: neighbour.selection.rowID, text: "Full quality revision",
            transcriptStatus: "transcribed", detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil)
        await assertUnavailable { try await store.read(neighbour.selection) }
        try await store.close()
    }

    private func assertUnavailable(_ read: () async throws -> Data, file: StaticString = #filePath,
                                   line: UInt = #line) async {
        do { _ = try await read(); XCTFail("Unverified recording opened", file: file, line: line) }
        catch { XCTAssertNotNil(error as? MarkerAudioMediaError, file: file, line: line) }
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        return root
    }

    private struct Store {
        let root: URL
        let database: DatabaseManager
        let queries: AudioTranscriptionQueries
        let storeID: UUID
        let markers: TimelineMarkerService
        let media: MarkerAudioMediaService
        let generation = UUID(), continuity = UUID()
        let origin = Date(timeIntervalSince1970: 1_800_000_000)

        init(_ root: URL) async throws {
            self.root = root
            database = DatabaseManager(databasePath: root.appendingPathComponent("recordings.db").path)
            try await database.initialize()
            let connection = await database.getConnection()
            queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
            let id = try await database.activityStoreID()
            storeID = id
            markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { id })
            media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { id })
        }

        func write(source: AudioSource, rowSource: AudioSource? = nil, frequency: Double) async throws
            -> (selection: WindowedExcerptAudioSelection, receipt: PersistedAudioBatchReceipt) {
            let samples: [Int16] = (0..<32_000).map { Int16(8_000 * sin(Double($0) * 2 * .pi * frequency / 16_000)) }
            let encoded = try await AudioSegmentWriter(storageRoot: root).writeFullBatch(
                audioData: samples.withUnsafeBytes { Data($0) }, timestamp: origin, source: source)
            let end = origin.addingTimeInterval(2)
            let id = try await queries.insertRawBatch(startTime: origin, endTime: end, source: rowSource ?? source,
                audioPath: encoded.filePath, audioSize: encoded.fileSize)
            try await queries.updateBatchOutcome(id: id, text: "Authored excerpt", transcriptStatus: "pending",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.windowedExcerpt)
            let current = try await queries.getContextEntry(id: id)
            let selected = try XCTUnwrap(current.flatMap(WindowedExcerptAudioSelection.init))
            let receipt = PersistedAudioBatchReceipt(rawBatchID: id, relativePath: encoded.filePath,
                fileURL: root.appendingPathComponent(encoded.filePath), fileSize: encoded.fileSize,
                frameCount: 32_000, sampleRate: 16_000, channels: 1, source: source,
                startTimestamp: origin, endTimestamp: end, sourceRanges: [
                    .init(source: .init(recordingGeneration: generation, continuityID: continuity, startSample: 0,
                        sampleCount: 32_000, sampleRate: 16_000, approximateOrigin: origin), batchStartSample: 0)])
            return (selected, receipt)
        }

        func read(_ selection: WindowedExcerptAudioSelection, storeID: UUID? = nil) async throws -> Data {
            try await WindowedExcerptAudio.read(selection, storeID: storeID ?? self.storeID,
                queries: queries, markers: markers, media: media)
        }

        func close() async throws {
            try await markers.close()
            try await database.close()
        }
    }
}
